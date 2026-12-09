# SimpleMuseLink

Headless, single-file `.sh` connector compatible with [MuseLink](https://github.com/Aenvo/MuseLink) (`/agent/v1/*` and `/api/*`).
Designed for Linux servers and containers without GUI, GTK, X11, or FUSE.

## Requirements

- POSIX `sh`
- `python3` (stdlib only, no external packages required)
- `tailscale` (optional, for `--tailscale serve` or `--tailscale funnel`)

## Quick Start

```sh
curl -fsSL https://raw.githubusercontent.com/Yuu5758/SimpleMuseLink/main/muselink.sh -o muselink.sh
chmod +x muselink.sh

# Initialize config (~/.config/muselink-sh/config.json) and show token
./muselink.sh init

# Start locally on port 18765
./muselink.sh start

# Or expose via Tailscale Serve (Tailnet-only) / Funnel (public HTTPS)
./muselink.sh start --tailscale serve
./muselink.sh start --tailscale funnel
```

## Supported Endpoints

- `GET /`, `GET /agent/v1/health`, `GET /api/health`
- `GET /agent/v1/roots`, `GET /agent/v1/connection`, `GET /agent/v1/locations/desktop`
- `GET /agent/v1/list`, `GET /agent/v1/read` (`raw=1`, `offset`, `limit`)
- `POST /agent/v1/write`, `POST /agent/v1/mkdir`, `POST /agent/v1/search`
- `POST /agent/v1/exec`, `GET /agent/v1/exec/{job_id}`, `POST /agent/v1/exec/{job_id}/cancel`
- `GET /agent/v1/logs`
- `POST /agent/v1/device-name/confirm`, `POST /agent/v1/client/identity`
