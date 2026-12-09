#!/bin/sh
# muselink.sh - Headless MuseLink-compatible connector in a single .sh script.
# Supports file ops, search, command execution (exec), logs, and Tailscale Serve/Funnel.
set -eu

CONFIG_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/muselink-sh"
CONFIG_FILE="$CONFIG_DIR/config.json"

gen_token() {
  python3 -c 'import secrets; print("ml_" + secrets.token_urlsafe(32))'
}

ensure_config() {
  mkdir -p "$CONFIG_DIR"
  if [ ! -f "$CONFIG_FILE" ]; then
    TOKEN="$(gen_token)"
    DEV_NAME="$(hostname)"
    cat > "$CONFIG_FILE" <<EOF
{
  "device_name": "$DEV_NAME",
  "token": "$TOKEN",
  "port": 18765,
  "read_only": false,
  "exec_enabled": true,
  "roots": {
    "workspace": "$HOME"
  }
}
EOF
    chmod 600 "$CONFIG_FILE"
    echo "Created config at $CONFIG_FILE"
  else
    python3 - "$CONFIG_FILE" <<'PY'
import json, sys
p = sys.argv[1]
with open(p, "r", encoding="utf-8") as f:
    cfg = json.load(f)
if "exec_enabled" not in cfg:
    cfg["exec_enabled"] = True
    with open(p, "w", encoding="utf-8") as f:
        json.dump(cfg, f, indent=2)
        f.write("\n")
PY
  fi
}

cmd_init() {
  ensure_config
  cmd_info
}

cmd_info() {
  ensure_config
  python3 - "$CONFIG_FILE" <<'PY'
import json, sys
with open(sys.argv[1]) as f:
    cfg = json.load(f)
print(f"Device Name  : {cfg.get('device_name')}")
print(f"Port         : {cfg.get('port')}")
print(f"Read Only    : {cfg.get('read_only')}")
print(f"Exec Enabled : {cfg.get('exec_enabled', True)}")
print(f"Token        : {cfg.get('token')}")
print("Roots        :")
for k, v in cfg.get("roots", {}).items():
    print(f"  - {k}: {v}")
PY
}

cmd_command() {
  ensure_config
  PUBLIC_URL="$(python3 - "$CONFIG_FILE" <<'PY'
import json, sys, urllib.request
with open(sys.argv[1], "r", encoding="utf-8") as f:
    cfg = json.load(f)
url = (cfg.get("public_url") or "").rstrip("/")
if not url:
    sys.exit(1)
try:
    req = urllib.request.Request(f"{url}/agent/v1/health", headers={"User-Agent": "MuseLink-SH/0.2"})
    with urllib.request.urlopen(req, timeout=5) as r:
        if r.status == 200:
            print(url)
            sys.exit(0)
except Exception:
    pass
sys.exit(2)
PY
)" || STATUS=$?

  if [ "${STATUS:-0}" -eq 0 ] && [ -n "$PUBLIC_URL" ]; then
    ENDPOINT_URL="$PUBLIC_URL"
  elif command -v tailscale >/dev/null 2>&1; then
    FUNNEL_JSON="$(tailscale funnel status --json 2>/dev/null || echo '{}')"
    ENDPOINT_URL="$(python3 - "$FUNNEL_JSON" <<'PY'
import json, sys

data = json.loads(sys.argv[1] or "{}")
allow = data.get("AllowFunnel") or {}
active = [k for k, v in allow.items() if v]
if not active:
    sys.exit(1)

host_port = active[0]
if host_port.endswith(":443"):
    host_port = host_port[:-4]
print(f"https://{host_port}")
PY
)" || {
      echo "Error: Endpoint publik (Cloudflare public_url / Tailscale Funnel) belum aktif atau tidak terjangkau." >&2
      echo "Pastikan service muselink-sh berjalan atau jalankan: $0 start --tailscale funnel" >&2
      exit 1
    }
  else
    echo "Error: Endpoint publik belum aktif atau tidak terjangkau." >&2
    exit 1
  fi

  python3 - "$CONFIG_FILE" "$ENDPOINT_URL" <<'PY'
import json, sys

with open(sys.argv[1], "r", encoding="utf-8") as f:
    cfg = json.load(f)

url = sys.argv[2]
device = cfg.get("device_name", "linux")
token = cfg.get("token", "")
roots = ", ".join(cfg.get("roots", {}).keys()) or "workspace"

print(f"""Connect to my MuseLink device "{device}":
- Endpoint: {url}
- Token: {token}
- Authorized roots: {roots}
- Health check: GET {url}/agent/v1/health
- Roots: GET {url}/agent/v1/roots (Authorization: Bearer {token})""")
PY
}

cmd_start() {
  ensure_config
  TS_MODE=""
  OVERRIDE_PORT=""
  OVERRIDE_ROOT=""

  while [ $# -gt 0 ]; do
    case "$1" in
      --tailscale)
        TS_MODE="${2:-}"
        shift 2
        ;;
      --port)
        OVERRIDE_PORT="${2:-}"
        shift 2
        ;;
      --root)
        OVERRIDE_ROOT="${2:-}"
        shift 2
        ;;
      *)
        echo "Unknown option: $1" >&2
        exit 1
        ;;
    esac
  done

  PORT="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["port"])' "$CONFIG_FILE")"
  if [ -n "$OVERRIDE_PORT" ]; then
    PORT="$OVERRIDE_PORT"
  fi

  cleanup() {
    if [ -n "$TS_MODE" ] && command -v tailscale >/dev/null 2>&1; then
      tailscale "$TS_MODE" reset >/dev/null 2>&1 || true
    fi
  }
  trap cleanup EXIT INT TERM

  if [ -n "$TS_MODE" ]; then
    case "$TS_MODE" in
      serve|funnel)
        if ! command -v tailscale >/dev/null 2>&1; then
          echo "tailscale binary not found." >&2
          exit 1
        fi
        echo "Starting tailscale $TS_MODE -> http://127.0.0.1:$PORT ..."
        tailscale "$TS_MODE" --bg "http://127.0.0.1:$PORT"
        ;;
      *)
        echo "--tailscale must be 'serve' or 'funnel'" >&2
        exit 1
        ;;
    esac
  fi

  exec python3 - "$CONFIG_FILE" "$PORT" "$OVERRIDE_ROOT" "${TS_MODE:-local}" <<'PY'
import base64
import collections
import hmac
import http.server
import json
import mimetypes
import os
import subprocess
import sys
import threading
import time
import urllib.parse
import uuid

cfg_path, port_str, override_root, ts_mode = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
port = int(port_str)

with open(cfg_path, "r", encoding="utf-8") as f:
    CFG = json.load(f)

TOKEN = CFG["token"]
READ_ONLY = bool(CFG.get("read_only", False))
EXEC_ENABLED = bool(CFG.get("exec_enabled", True)) and not READ_ONLY
DEVICE_NAME = CFG.get("device_name", os.uname().nodename)
RAW_ROOTS = dict(CFG.get("roots", {}))
if override_root:
    RAW_ROOTS = {"workspace": override_root}

ROOTS = {k: os.path.realpath(v) for k, v in RAW_ROOTS.items() if os.path.isdir(v)}
MAX_WHOLE_READ = 2 * 1024 * 1024  # 2 MiB
MAX_EXEC_OUTPUT = 512 * 1024      # 512 KiB

LOGS = collections.deque(maxlen=500)
LOGS_LOCK = threading.Lock()
JOBS = {}
JOBS_LOCK = threading.Lock()


def add_log(kind: str, endpoint: str, status: int, detail: str = ""):
    with LOGS_LOCK:
        LOGS.appendleft({
            "ts": int(time.time()),
            "kind": kind,
            "endpoint": endpoint,
            "status": status,
            "detail": detail,
        })


def resolve_path(root_name: str, rel: str):
    if not root_name:
        if len(ROOTS) == 1:
            root_name = next(iter(ROOTS))
        else:
            return None, "missing root"
    base = ROOTS.get(root_name)
    if not base:
        return None, "unknown root"
    rel_clean = (rel or "").lstrip("/")
    if "\x00" in rel_clean:
        return None, "invalid path"
    candidate = os.path.realpath(os.path.join(base, rel_clean))
    if candidate != base and not candidate.startswith(base + os.sep):
        return None, "path escapes root"
    return candidate, None


def run_job(job_id: str, cmd, shell_mode: bool, cwd: str, timeout_sec: int):
    started = time.monotonic()
    with JOBS_LOCK:
        job = JOBS[job_id]
        proc = subprocess.Popen(
            cmd,
            shell=shell_mode,
            cwd=cwd,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            start_new_session=True,
        )
        job["proc"] = proc

    status = "completed"
    exit_code = None
    err_msg = None
    try:
        out_b, err_b = proc.communicate(timeout=timeout_sec)
        exit_code = proc.returncode
        if exit_code != 0:
            status = "failed"
    except subprocess.TimeoutExpired:
        proc.kill()
        out_b, err_b = proc.communicate()
        status = "timed_out"
        err_msg = f"command timed out after {timeout_sec}s"
    except Exception as exc:
        out_b, err_b = b"", str(exc).encode("utf-8")
        status = "failed"
        err_msg = str(exc)

    duration_ms = int((time.monotonic() - started) * 1000)
    truncated = len(out_b) > MAX_EXEC_OUTPUT or len(err_b) > MAX_EXEC_OUTPUT
    stdout = out_b[:MAX_EXEC_OUTPUT].decode("utf-8", errors="replace")
    stderr = err_b[:MAX_EXEC_OUTPUT].decode("utf-8", errors="replace")

    with JOBS_LOCK:
        job = JOBS[job_id]
        if job["view"]["status"] == "cancelled":
            status = "cancelled"
        job["view"].update({
            "status": status,
            "exit_code": exit_code,
            "stdout": stdout,
            "stderr": stderr,
            "truncated": truncated,
            "duration_ms": duration_ms,
        })
        if err_msg and status != "cancelled":
            job["view"]["error"] = err_msg
        job["done"].set()


class MuseHandler(http.server.BaseHTTPRequestHandler):
    server_version = "MuseLink-SH/0.2"

    def log_message(self, fmt, *args):
        sys.stderr.write(f"[muselink-sh] {self.address_string()} - {fmt % args}\n")

    def _send_json(self, code: int, obj):
        body = json.dumps(obj, ensure_ascii=False).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)

    def _check_auth(self) -> bool:
        auth = self.headers.get("Authorization", "")
        if auth.startswith("Bearer "):
            supplied = auth[7:].strip()
            if hmac.compare_digest(supplied, TOKEN):
                return True
        self._send_json(401, {"error": "unauthorized"})
        return False

    def _read_json_body(self):
        length = int(self.headers.get("Content-Length", "0") or "0")
        raw = self.rfile.read(min(length, 16 * 1024 * 1024))
        return json.loads(raw.decode("utf-8") or "{}")

    def do_GET(self):
        parsed = urllib.parse.urlparse(self.path)
        path = parsed.path
        qs = {k: v[0] for k, v in urllib.parse.parse_qs(parsed.query, keep_blank_values=True).items()}

        if path == "/":
            return self._send_json(200, {"ok": True})
        if path == "/agent/v1/health":
            return self._send_json(200, {"ok": True, "version": "1"})
        if path == "/api/health":
            return self._send_json(200, {"ok": True, "version": "0.6.0-sh", "roots": list(ROOTS.keys()), "read_only": READ_ONLY})

        if not self._check_auth():
            return

        if path == "/agent/v1/roots":
            names = list(ROOTS.keys())
            return self._send_json(200, {
                "exec": EXEC_ENABLED,
                "logs": True,
                "version": "1",
                "roots": {
                    "search": names,
                    "read": names,
                    "write": [] if READ_ONLY else names,
                },
            })

        if path == "/agent/v1/connection":
            return self._send_json(200, {
                "device_name": DEVICE_NAME,
                "mode": ts_mode,
                "port": port,
                "headless": True,
            })

        if path == "/agent/v1/locations/desktop":
            desktop = os.path.join(os.path.expanduser("~"), "Desktop")
            if os.path.isdir(desktop):
                return self._send_json(200, {"path": desktop})
            return self._send_json(404, {"error": "desktop directory not found"})

        if path == "/agent/v1/logs":
            kind = qs.get("kind", "all")
            limit = min(max(int(qs.get("limit", "50")), 1), 500)
            errors_only = qs.get("errors_only", "0").lower() in ("1", "true")
            with LOGS_LOCK:
                items = list(LOGS)
            if kind != "all":
                items = [x for x in items if x["kind"] == kind]
            if errors_only:
                items = [x for x in items if x["status"] >= 400]
            return self._send_json(200, {"entries": items[:limit]})

        if path.startswith("/agent/v1/exec/"):
            job_id = path[len("/agent/v1/exec/"):].strip("/")
            wait_ms = min(int(qs.get("wait_ms", "0") or "0"), 30000)
            with JOBS_LOCK:
                job = JOBS.get(job_id)
            if not job:
                return self._send_json(404, {"error": "job not found"})
            if wait_ms > 0:
                job["done"].wait(timeout=wait_ms / 1000.0)
            with JOBS_LOCK:
                return self._send_json(200, dict(job["view"]))

        if path in ("/agent/v1/list", "/api/list"):
            target, err = resolve_path(qs.get("root", ""), qs.get("path", ""))
            if err:
                add_log("audit", path, 400, err)
                return self._send_json(403 if "escapes" in err else 400, {"error": err})
            if not os.path.isdir(target):
                return self._send_json(404, {"error": "not a directory"})
            entries = []
            with os.scandir(target) as it:
                for entry in it:
                    try:
                        st = entry.stat(follow_symlinks=False)
                        entries.append({
                            "name": entry.name,
                            "mtime": int(st.st_mtime),
                            "size": 0 if entry.is_dir(follow_symlinks=False) else st.st_size,
                            "kind": "dir" if entry.is_dir(follow_symlinks=False) else "file",
                        })
                    except OSError:
                        continue
            entries.sort(key=lambda e: (e["kind"] != "dir", e["name"].lower()))
            add_log("audit", path, 200, target)
            return self._send_json(200, {"entries": entries[:2000], "truncated": len(entries) > 2000})

        if path in ("/agent/v1/read", "/api/read"):
            target, err = resolve_path(qs.get("root", ""), qs.get("path", ""))
            if err:
                return self._send_json(403 if "escapes" in err else 400, {"error": err})
            if not os.path.isfile(target):
                return self._send_json(404, {"error": "file not found"})
            size = os.path.getsize(target)
            raw_flag = qs.get("raw", "0").lower() in ("1", "true")
            offset = int(qs["offset"]) if "offset" in qs else None
            limit = int(qs["limit"]) if "limit" in qs else None

            if raw_flag:
                with open(target, "rb") as f:
                    data = f.read()
                ctype = mimetypes.guess_type(target)[0] or "application/octet-stream"
                self.send_response(200)
                self.send_header("Content-Type", ctype)
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)
                add_log("audit", path, 200, target)
                return

            if offset is None and limit is None and size > MAX_WHOLE_READ:
                return self._send_json(413, {
                    "error": f"file too large ({size} bytes); retry with offset and limit"
                })
            with open(target, "rb") as f:
                if offset:
                    f.seek(offset)
                data = f.read(limit if limit is not None else MAX_WHOLE_READ)
            add_log("audit", path, 200, target)
            try:
                text = data.decode("utf-8")
                return self._send_json(200, {"encoding": "text", "content": text})
            except UnicodeDecodeError:
                return self._send_json(200, {"encoding": "base64", "content": base64.b64encode(data).decode("ascii")})

        self._send_json(404, {"error": "not found"})

    def do_POST(self):
        parsed = urllib.parse.urlparse(self.path)
        path = parsed.path
        if not self._check_auth():
            return
        try:
            body = self._read_json_body()
        except Exception:
            return self._send_json(400, {"error": "invalid json"})

        if path == "/agent/v1/exec":
            if not EXEC_ENABLED:
                return self._send_json(403, {"error": "exec_disabled", "message": "command execution is disabled"})
            cwd, err = resolve_path(body.get("root", ""), body.get("cwd") or "")
            if err:
                return self._send_json(403 if "escapes" in err else 400, {"error": err})
            if not os.path.isdir(cwd):
                return self._send_json(400, {"error": "cwd is not a directory"})

            command = body.get("command")
            program = body.get("program")
            args = body.get("args") or []
            if command:
                cmd = command
                shell_mode = True
            elif program:
                cmd = [program] + [str(a) for a in args]
                shell_mode = False
            else:
                return self._send_json(400, {"error": "command or program is required"})

            timeout_sec = min(max(int(body.get("timeout_sec") or 60), 1), 600)
            wait_ms = min(max(int(body.get("wait_ms") or 5000), 0), 30000)
            job_id = str(uuid.uuid4())
            done_evt = threading.Event()
            view = {
                "job_id": job_id,
                "status": "running",
                "sandboxed": False,
                "tier": "low",
                "exit_code": None,
                "stdout": "",
                "stderr": "",
                "truncated": False,
                "duration_ms": None,
            }
            with JOBS_LOCK:
                JOBS[job_id] = {"view": view, "done": done_evt, "proc": None}

            t = threading.Thread(target=run_job, args=(job_id, cmd, shell_mode, cwd, timeout_sec), daemon=True)
            t.start()
            if wait_ms > 0:
                done_evt.wait(timeout=wait_ms / 1000.0)
            with JOBS_LOCK:
                res = dict(JOBS[job_id]["view"])
            add_log("audit", path, 200, f"{job_id}: {command or program}")
            return self._send_json(200 if res["status"] != "running" else 202, res)

        if path.startswith("/agent/v1/exec/") and path.endswith("/cancel"):
            job_id = path[len("/agent/v1/exec/"):-len("/cancel")].strip("/")
            with JOBS_LOCK:
                job = JOBS.get(job_id)
                if not job:
                    return self._send_json(404, {"error": "job not found"})
                proc = job.get("proc")
                if proc and proc.poll() is None:
                    proc.terminate()
                job["view"]["status"] = "cancelled"
                job["done"].set()
                return self._send_json(200, dict(job["view"]))

        if path in ("/agent/v1/write", "/api/write"):
            if READ_ONLY:
                return self._send_json(403, {"error": "read-only mode"})
            target, err = resolve_path(body.get("root", ""), body.get("path", ""))
            if err:
                return self._send_json(403 if "escapes" in err else 400, {"error": err})
            enc = body.get("encoding", "text")
            content = body.get("content")
            if not isinstance(content, str):
                return self._send_json(400, {"error": "content must be a string"})
            data = content.encode("utf-8") if enc == "text" else base64.b64decode(content)
            os.makedirs(os.path.dirname(target), exist_ok=True)
            with open(target, "wb") as f:
                f.write(data)
            add_log("audit", path, 200, target)
            return self._send_json(200, {"ok": True, "bytes": len(data)})

        if path in ("/agent/v1/mkdir", "/api/mkdir"):
            if READ_ONLY:
                return self._send_json(403, {"error": "read-only mode"})
            target, err = resolve_path(body.get("root", ""), body.get("path", ""))
            if err:
                return self._send_json(403 if "escapes" in err else 400, {"error": err})
            os.makedirs(target, exist_ok=True)
            add_log("audit", path, 200, target)
            return self._send_json(200, {"ok": True})

        if path == "/agent/v1/search":
            query = str(body.get("query", "")).lower()
            root_name = body.get("root", "")
            search_roots = {root_name: ROOTS[root_name]} if root_name in ROOTS else ROOTS
            matches = []
            for rname, rpath in search_roots.items():
                for dirpath, dirnames, filenames in os.walk(rpath):
                    dirnames[:] = [d for d in dirnames if not d.startswith(".")]
                    for fn in filenames:
                        if query in fn.lower():
                            rel = os.path.relpath(os.path.join(dirpath, fn), rpath)
                            matches.append({"root": rname, "path": rel, "kind": "file"})
                            if len(matches) >= 200:
                                break
                    if len(matches) >= 200:
                        break
            add_log("audit", path, 200, f"query={query}")
            return self._send_json(200, {"matches": matches, "truncated": len(matches) >= 200})

        if path in ("/agent/v1/device-name/confirm", "/agent/v1/client/identity"):
            return self._send_json(200, {"ok": True, "device_name": DEVICE_NAME})

        self._send_json(404, {"error": "not found"})


print(f"muselink-sh listening on http://127.0.0.1:{port} (device={DEVICE_NAME}, exec={EXEC_ENABLED}, roots={list(ROOTS.keys())})")
http.server.ThreadingHTTPServer(("127.0.0.1", port), MuseHandler).serve_forever()
PY
}

case "${1:-}" in
  init)    shift; cmd_init "$@" ;;
  info)    shift; cmd_info "$@" ;;
  command) shift; cmd_command "$@" ;;
  start)   shift; cmd_start "$@" ;;
  *)
    echo "Usage: $0 {init|info|command|start [--port PORT] [--root DIR] [--tailscale serve|funnel]}"
    exit 1
    ;;
esac
