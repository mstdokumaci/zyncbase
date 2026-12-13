# Deploying All Three Demos on FreeBSD + Cloudflare CDN

Host **Annex**, **Quorum**, and **Verso** together on one FreeBSD VM while keeping every static asset on **Cloudflare Workers Static Assets** and exposing only port `443` on the VM.

## Architecture

| App | Public URL | Cloudflare Worker | VM Bun App (`127.0.0.1`) | VM ZyncBase (`127.0.0.1`) | Lifetime / Reset |
|---|---|---|---|---|---|
| **Annex** | `https://annex.zyncbase.dev` | `annex` | `:8101` | `:3101` | Hourly round reset + static `dist/history/` publish |
| **Quorum** | `https://quorum.zyncbase.dev` | `quorum` | `:8102` | `:3102` | Rooms auto-delete 7 days after creation |
| **Verso** | `https://verso.zyncbase.dev` | `verso` | `:8103` | `:3103` | Shared sandbox reset daily at `04:00 UTC` |

```text
Browser
  └── https://<app>.zyncbase.dev
        ├── Cloudflare Worker (CDN) ──► static HTML/JS/CSS/assets (zero VM hits)
        └── Bypassed routes (/session*, /health*, /auth/ticket*, /ws*)
              └── Proxied AAAA ──► FreeBSD VM :443 (Nginx + wildcard *.zyncbase.dev Origin Cert)
                    ├── /session*, /health*      ──► 127.0.0.1:8101..8103 (Bun)
                    └── /auth/ticket*, /ws*      ──► 127.0.0.1:3101..3103 (ZyncBase)
```

Because Nginx terminates TLS once on `:443`, internal traffic runs over loopback (`127.0.0.1`). You do not need Cloudflare Origin Rules, custom ports on the firewall, `/etc/hosts` loopback overrides, or `TLS_CERT` inside Bun/ZyncBase.

---

## 1. Cloudflare DNS, Certificate, and Worker Routes

### DNS Records

Add three proxied **AAAA** records in the `zyncbase.dev` zone pointing to your FreeBSD VM's public IPv6 address (keep the orange cloud **Proxied** enabled on all three):

| Type | Name | Target | Proxy Status |
|---|---|---|---|
| `AAAA` | `annex` | `<VM_IPV6>` | Proxied |
| `AAAA` | `quorum` | `<VM_IPV6>` | Proxied |
| `AAAA` | `verso` | `<VM_IPV6>` | Proxied |

### Wildcard Origin Certificate

1. In Cloudflare, go to **SSL/TLS → Overview** and set encryption mode to **Full (strict)**.
2. Go to **SSL/TLS → Origin Server → Create Certificate**.
3. Choose **RSA (2048)** and keep hostnames covering `*.zyncbase.dev` (and `zyncbase.dev`).
4. Save the certificate and private key on the VM (accessible only to root/Nginx):

```sh
sudo mkdir -p /usr/local/etc/ssl/zyncbase
sudo chmod 700 /usr/local/etc/ssl/zyncbase
# Write origin.pem and origin-key.pem, then:
sudo chmod 600 /usr/local/etc/ssl/zyncbase/origin-key.pem
```

### API Token for Static Asset Deploys

Create a Cloudflare API token with **Edit Cloudflare Workers** permissions for your account and note your **Account ID** (`CLOUDFLARE_ACCOUNT_ID`). All three demo servers publish their own `dist/` directory on boot (and Annex re-publishes whenever `dist/history/` updates) directly via the Cloudflare API when its content hash changes — Wrangler and Node do not need to run on the VM.

### Worker Routes

First run each app server once (Step 4) so the `annex`, `quorum`, and `verso` Workers are created on your account. Then add these routes under **Workers Routes** (matching the host exactly, so static requests hit the CDN Worker while API and WebSocket paths pass straight through to Nginx on `:443`):

| Route | Worker |
|---|---|
| `annex.zyncbase.dev/*` | `annex` |
| `annex.zyncbase.dev/session*` | None |
| `annex.zyncbase.dev/health*` | None |
| `annex.zyncbase.dev/auth/ticket*` | None |
| `annex.zyncbase.dev/ws*` | None |
| `quorum.zyncbase.dev/*` | `quorum` |
| `quorum.zyncbase.dev/session*` | None |
| `quorum.zyncbase.dev/health*` | None |
| `quorum.zyncbase.dev/auth/ticket*` | None |
| `quorum.zyncbase.dev/ws*` | None |
| `verso.zyncbase.dev/*` | `verso` |
| `verso.zyncbase.dev/session*` | None |
| `verso.zyncbase.dev/health*` | None |
| `verso.zyncbase.dev/auth/ticket*` | None |
| `verso.zyncbase.dev/ws*` | None |

---

## 2. Firewall and FreeBSD Nginx

Ensure Oracle Cloud's security list / NSG and the VM firewall allow inbound **TCP 443** (IPv6) and nothing is required on `3101..3103` or `8101..8103`.

Install and enable Nginx on FreeBSD:

```sh
sudo pkg install nginx
sudo sysrc nginx_enable=YES
```

Create `/usr/local/etc/nginx/nginx.conf`:

```nginx
worker_processes auto;

events {
    worker_connections 4096;
}

http {
    map $http_upgrade $connection_upgrade {
        default upgrade;
        ''      close;
    }

    ssl_certificate     /usr/local/etc/ssl/zyncbase/origin.pem;
    ssl_certificate_key /usr/local/etc/ssl/zyncbase/origin-key.pem;
    ssl_protocols       TLSv1.2 TLSv1.3;

    # Shared low-latency proxy defaults for API and WebSocket connections.
    proxy_http_version 1.1;
    proxy_buffering off;
    tcp_nodelay on;
    proxy_read_timeout 3600s;
    proxy_send_timeout 3600s;

    server {
        listen [::]:443 ssl;
        http2 on;
        server_name annex.zyncbase.dev;

        location ~ ^/(session|health) {
            proxy_set_header Host $host;
            proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
            proxy_set_header CF-Connecting-IP $http_cf_connecting_ip;
            proxy_pass http://127.0.0.1:8101;
        }

        location ~ ^/(auth/ticket|ws) {
            proxy_set_header Upgrade $http_upgrade;
            proxy_set_header Connection $connection_upgrade;
            proxy_set_header Host $host;
            proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
            proxy_set_header CF-Connecting-IP $http_cf_connecting_ip;
            proxy_pass http://127.0.0.1:3101;
        }
    }

    server {
        listen [::]:443 ssl;
        http2 on;
        server_name quorum.zyncbase.dev;

        location ~ ^/(session|health) {
            proxy_set_header Host $host;
            proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
            proxy_set_header CF-Connecting-IP $http_cf_connecting_ip;
            proxy_pass http://127.0.0.1:8102;
        }

        location ~ ^/(auth/ticket|ws) {
            proxy_set_header Upgrade $http_upgrade;
            proxy_set_header Connection $connection_upgrade;
            proxy_set_header Host $host;
            proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
            proxy_set_header CF-Connecting-IP $http_cf_connecting_ip;
            proxy_pass http://127.0.0.1:3102;
        }
    }

    server {
        listen [::]:443 ssl;
        http2 on;
        server_name verso.zyncbase.dev;

        location ~ ^/(session|health) {
            proxy_set_header Host $host;
            proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
            proxy_set_header CF-Connecting-IP $http_cf_connecting_ip;
            proxy_pass http://127.0.0.1:8103;
        }

        location ~ ^/(auth/ticket|ws) {
            proxy_set_header Upgrade $http_upgrade;
            proxy_set_header Connection $connection_upgrade;
            proxy_set_header Host $host;
            proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
            proxy_set_header CF-Connecting-IP $http_cf_connecting_ip;
            proxy_pass http://127.0.0.1:3103;
        }
    }
}
```

Test and start Nginx:

```sh
sudo nginx -t
sudo service nginx start
```

---

## 3. Build ZyncBase and the Three Static Bundles

On the VM inside the repository checkout (`/home/freebsd/zyncbase`):

```sh
bun install --frozen-lockfile
zig build -Doptimize=ReleaseFast
bun run demo:annex:build
bun run demo:quorum:build
bun run demo:verso:build
```

Create persistent runtime directories outside the git checkout so updates never touch live data:

```sh
mkdir -p /home/freebsd/data/annex /home/freebsd/data/quorum /home/freebsd/data/verso
mkdir -p /home/freebsd/run /home/freebsd/logs /home/freebsd/env
chmod 700 /home/freebsd/env
```

Note that `examples/annex/server.ts` writes finished rounds into `$ANNEX_ASSETS_DIR/history` before deploying. Keep `/home/freebsd/zyncbase/examples/annex/dist` writable by the service user (or copy `dist` to `/home/freebsd/assets/annex` and point `ANNEX_ASSETS_DIR` there).

---

## 4. Environment Files and FreeBSD Supervision

Create `/home/freebsd/env/cloudflare.env` (`chmod 600`):

```sh
export CLOUDFLARE_ACCOUNT_ID="<your_account_id>"
export CLOUDFLARE_API_TOKEN="<your_workers_api_token>"
export ZYNCBASE_SERVER_BIN="/home/freebsd/zyncbase/zig-out/bin/zyncbase"
export HOST="127.0.0.1"
```

Start all three services under FreeBSD's `daemon -r` (which auto-restarts them on crash and after Annex's hourly round exit):

```sh
cd /home/freebsd/zyncbase

# 1. Annex (Bun :8101, ZyncBase :3101)
daemon -f -r -R 2 -P /home/freebsd/run/annex-sup.pid -p /home/freebsd/run/annex.pid \
  -o /home/freebsd/logs/annex.log \
  /bin/sh -c '. /home/freebsd/env/cloudflare.env && ORIGINS=https://annex.zyncbase.dev PORT=8101 ZYNCBASE_PORT=3101 ZYNCBASE_DATA_DIR=/home/freebsd/data/annex exec bun examples/annex/server.ts'

# 2. Quorum (Bun :8102, ZyncBase :3102)
daemon -f -r -R 2 -P /home/freebsd/run/quorum-sup.pid -p /home/freebsd/run/quorum.pid \
  -o /home/freebsd/logs/quorum.log \
  /bin/sh -c '. /home/freebsd/env/cloudflare.env && ORIGINS=https://quorum.zyncbase.dev QUORUM_SAME_ORIGIN_WS=1 PORT=8102 ZYNCBASE_PORT=3102 ZYNCBASE_DATA_DIR=/home/freebsd/data/quorum exec bun examples/quorum/server.ts'

# 3. Verso (Bun :8103, ZyncBase :3103)
daemon -f -r -R 2 -P /home/freebsd/run/verso-sup.pid -p /home/freebsd/run/verso.pid \
  -o /home/freebsd/logs/verso.log \
  /bin/sh -c '. /home/freebsd/env/cloudflare.env && ORIGINS=https://verso.zyncbase.dev VERSO_SAME_ORIGIN_WS=1 PORT=8103 ZYNCBASE_PORT=3103 ZYNCBASE_DATA_DIR=/home/freebsd/data/verso exec bun examples/verso/server.ts'
```

On first start, each server hashes its `dist/` directory, uploads its static assets (including `_headers` and Quorum's `not_found_handling: "single-page-application"`) to Cloudflare, and writes `deploy-hash` into `ZYNCBASE_DATA_DIR`. Subsequent restarts skip re-uploading unless the built assets (or Annex round history) changed.

---

## 5. Verso Scheduled Daily Reset (`04:00 UTC`)

FreeBSD `cron(8)` schedules jobs using the host's system timezone (it does not honor `CRON_TZ=UTC`). Configure the VM timezone to UTC and restart `cron` first (`sudo tzsetup UTC && sudo service cron restart`, confirmed with `date +%Z`), or translate `04:00 UTC` to your host timezone in the crontab entry.

Add `/home/freebsd/bin/reset-verso.sh` (`chmod +x`):

```sh
#!/bin/sh
set -eu

export PATH="/home/freebsd/.bun/bin:/usr/local/bin:/usr/bin:/bin"

SUP_PID_FILE="/home/freebsd/run/verso-sup.pid"
CHILD_PID_FILE="/home/freebsd/run/verso.pid"
DATA_DIR="/home/freebsd/data/verso"

status=0
if [ -f "$SUP_PID_FILE" ] && pgrep -F "$SUP_PID_FILE" -L >/dev/null 2>&1; then
  pkill -TERM -F "$SUP_PID_FILE" -L 2>/dev/null || true
  for _ in $(seq 1 120); do
    pgrep -F "$SUP_PID_FILE" -L >/dev/null 2>&1 || break
    sleep 0.25
  done
  if pgrep -F "$SUP_PID_FILE" -L >/dev/null 2>&1; then
    echo "Warning: Verso supervisor did not exit within 30s; sending SIGKILL." >&2
    status=1
    pkill -KILL -F "$CHILD_PID_FILE" -L 2>/dev/null || true
    pkill -KILL -F "$SUP_PID_FILE" -L 2>/dev/null || true
    for _ in $(seq 1 20); do
      pgrep -F "$SUP_PID_FILE" -L >/dev/null 2>&1 || break
      sleep 0.25
    done
    if pgrep -F "$SUP_PID_FILE" -L >/dev/null 2>&1; then
      echo "Error: Verso supervisor still holds $SUP_PID_FILE after SIGKILL; aborting reset." >&2
      exit 1
    fi
  fi
fi

if /home/freebsd/zyncbase/zig-out/bin/zyncbase reset --yes --no-safety-copy --data-dir "$DATA_DIR"; then
  :
else
  reset_status=$?
  status=$reset_status
  echo "Warning: zyncbase reset failed with status $reset_status; restarting Verso anyway." >&2
fi

cd /home/freebsd/zyncbase
daemon -f -r -R 2 -P "$SUP_PID_FILE" -p "$CHILD_PID_FILE" \
  -o /home/freebsd/logs/verso.log \
  /bin/sh -c '. /home/freebsd/env/cloudflare.env && ORIGINS=https://verso.zyncbase.dev VERSO_SAME_ORIGIN_WS=1 PORT=8103 ZYNCBASE_PORT=3103 ZYNCBASE_DATA_DIR=/home/freebsd/data/verso exec /home/freebsd/.bun/bin/bun examples/verso/server.ts'

exit "$status"
```

Passing `--no-safety-copy` deletes the SQLite database and WAL/SHM sidecar files in place instead of keeping daily rollback copies in `$DATA_DIR`, while leaving `$DATA_DIR/deploy-hash` untouched so rebooting Verso re-seeds the Welcome workspace without re-uploading unchanged static assets to Cloudflare every morning. Note that if `zyncbase reset` fails, the script still restarts Verso before exiting non-zero so cron logs the reset failure without leaving the demo down.

Schedule it in `crontab -e`:

```cron
0 4 * * * /home/freebsd/bin/reset-verso.sh >> /home/freebsd/logs/verso-reset.log 2>&1
```

---

## 6. Verification Checklist

Run from outside the VM once DNS and Worker Routes are active:

```sh
# 1. Static CDN pages & headers (all should return HTTP 200 + Cache-Control / X-Content-Type-Options)
curl -I https://annex.zyncbase.dev/
curl -I https://quorum.zyncbase.dev/
curl -I https://quorum.zyncbase.dev/r/testroom   # Quorum SPA fallback -> 200 index.html
curl -I https://verso.zyncbase.dev/

# 2. Backend /health endpoints bypassed cleanly to Nginx -> Bun
curl -s https://annex.zyncbase.dev/health
curl -s https://quorum.zyncbase.dev/health
curl -s https://verso.zyncbase.dev/health
```

In browser DevTools across two windows for each app, verify:
- `POST /session` returns HTTP `200` (with `"database_url": "wss://quorum.zyncbase.dev/ws"` / `"wss://verso.zyncbase.dev/ws"`).
- `wss://<app>.zyncbase.dev/ws?ticket=...` upgrades with status `101 Switching Protocols`.
- **Annex:** territory claims sync, countdown shows UTC hour boundary, lobby credits link to ZyncBase.
- **Quorum:** direct link `/r/<code>` loads cleanly, room header shows `Expires in 7 days`, Reveal updates all clients.
- **Verso:** live Yjs collaboration & carets sync across windows, daily reset note appears in sidebar, and revisiting `#/<stale-id>` after reset falls back to `Welcome`.
