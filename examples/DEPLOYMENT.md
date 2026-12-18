# Deploying All Three Demos on FreeBSD + Cloudflare CDN

Host **Annex**, **Quorum**, and **Verso** together on one FreeBSD VM while keeping every static asset on **Cloudflare Workers Static Assets** and exposing only port `443` on the VM.

## Architecture

| App | Public URL | Cloudflare Worker | VM Bun Process (`127.0.0.1`) | VM ZyncBase (`127.0.0.1`) | Lifetime / Reset |
|---|---|---|---|---|---|
| **Annex** | `https://annex.zyncbase.dev` | `annex` | `:8101` | `:3101` | Hourly round reset + static `dist/history/` publish |
| **Quorum** | `https://quorum.zyncbase.dev` | `quorum` | Action dispatcher (no HTTP listener) | `:3102` | Rooms auto-delete 7 days after creation |
| **Verso** | `https://verso.zyncbase.dev` | `verso` | `:8103` | `:3103` | Shared sandbox reset daily at `04:00 UTC` |

```text
Browser
  └── https://<app>.zyncbase.dev
        ├── Cloudflare Worker (CDN) ──► static HTML/JS/CSS/assets (zero VM hits)
        └── Bypassed routes (/session* and /health* for Annex/Verso;
                          /auth/ticket* and /ws* for all three apps)
              └── Proxied AAAA ──► FreeBSD VM :443 (Nginx + wildcard *.zyncbase.dev Origin Cert)
                    ├── /session*, /health*      ──► 127.0.0.1:8101 / 8103 (Annex / Verso)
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

Create a Cloudflare API token scoped to that single account with **only** **Workers Scripts: Edit** permission (optionally restrict **Client IP Address Filtering** to the VM's outbound IP address(es)) and note your **Account ID** (`CLOUDFLARE_ACCOUNT_ID`). Annex and Verso publish their own `dist/` directories on boot; deploy Quorum's static bundle with `bunx wrangler deploy` after `bun run demo:quorum:build`.

### Worker Routes

First deploy Quorum with Wrangler and run Annex and Verso once (Step 4) so the `annex`, `quorum`, and `verso` Workers are created on your account. Then add these routes under **Workers Routes** (matching the host exactly, so static requests hit the CDN Worker while API and WebSocket paths pass straight through to Nginx on `:443`):

| Route | Worker |
|---|---|
| `annex.zyncbase.dev/*` | `annex` |
| `annex.zyncbase.dev/session*` | None |
| `annex.zyncbase.dev/health*` | None |
| `annex.zyncbase.dev/auth/ticket*` | None |
| `annex.zyncbase.dev/ws*` | None |
| `quorum.zyncbase.dev/*` | `quorum` |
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

    # Quorum starts a room worker for any room code a caller names; cap new
    # sessions per client IP so one client cannot churn through the worker pool.
    limit_req_zone $http_cf_connecting_ip zone=quorum_sessions:10m rate=30r/m;
    limit_req_status 429;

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

        location ~ ^/(auth/ticket|ws) {
            limit_req zone=quorum_sessions burst=20 nodelay;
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

All three production bundles are built with `Bun.build`, not `vite build`.
Vite 8 builds on Rolldown, and there is no `@rolldown/binding-freebsd-arm64`
package (nor a FreeBSD arm64 LightningCSS/OXC binding); the loader's WASM
fallback binding is not installed by a normal `bun install` either, so
`bun x vite build` dies on this VM with `Cannot find native binding` /
`Cannot find module '@rolldown/binding-freebsd-arm64'`. `Bun.build` needs no
native bindings, and Verso's Solid JSX transform (Babel) is pure JS, so the
same commands work unchanged. Vite is used only for local development on
macOS/Linux. Quorum assets are published separately after
`bun run demo:quorum:build`, which writes `examples/quorum/dist/`, the directory
`examples/quorum/wrangler.jsonc` deploys. Run Wrangler from that directory:
`(cd examples/quorum && bunx wrangler deploy)`. Set `VITE_ZYNCBASE_URL` while building when
the browser-facing database URL differs from the static site's origin.

Create persistent runtime directories outside the git checkout so updates never touch live data:

```sh
mkdir -p /home/freebsd/data/annex /home/freebsd/data/quorum /home/freebsd/data/verso
mkdir -p /home/freebsd/run /home/freebsd/logs /home/freebsd/env
chmod 700 /home/freebsd/env
ln -sfn /home/freebsd/data/quorum /home/freebsd/zyncbase/examples/quorum/data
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

Create `/home/freebsd/env/quorum.env` (`chmod 600`) with the service secret
used by both the database config and the action dispatcher:

```sh
export ZYNCBASE_SERVICE_SECRET="<long-random-secret>"
```

Start all three services under FreeBSD's `daemon -r` (which auto-restarts them on crash and after Annex's hourly round exit):

```sh
cd /home/freebsd/zyncbase

# 1. Annex (Bun :8101, ZyncBase :3101)
daemon -f -r -R 2 -P /home/freebsd/run/annex-sup.pid -p /home/freebsd/run/annex.pid \
  -o /home/freebsd/logs/annex.log \
  /bin/sh -c '. /home/freebsd/env/cloudflare.env && ORIGINS=https://annex.zyncbase.dev PORT=8101 ZYNCBASE_PORT=3101 ZYNCBASE_DATA_DIR=/home/freebsd/data/annex exec bun examples/annex/server.ts'

# 2. Quorum ZyncBase (:3102)
daemon -f -r -R 2 -P /home/freebsd/run/quorum-db-sup.pid -p /home/freebsd/run/quorum-db.pid \
  -o /home/freebsd/logs/quorum.log \
  /bin/sh -c '. /home/freebsd/env/quorum.env && exec zig-out/bin/zyncbase --config examples/quorum/zyncbase-config.json'

# Quorum action dispatcher (no HTTP listener; exits 1 if its connection ends for good)
daemon -f -r -R 2 -P /home/freebsd/run/quorum-worker-sup.pid -p /home/freebsd/run/quorum-worker.pid \
  -o /home/freebsd/logs/quorum-worker.log \
  /bin/sh -c '. /home/freebsd/env/quorum.env && ZYNCBASE_URL=ws://127.0.0.1:3102/ws exec bun examples/quorum/worker-main.ts'

# 3. Verso (Bun :8103, ZyncBase :3103, daily reset at 04:00 UTC)
daemon -f -r -R 2 -P /home/freebsd/run/verso-sup.pid -p /home/freebsd/run/verso.pid \
  -o /home/freebsd/logs/verso.log \
  /bin/sh -c '. /home/freebsd/env/cloudflare.env && ORIGINS=https://verso.zyncbase.dev VERSO_SAME_ORIGIN_WS=1 VERSO_DAILY_RESET_UTC_HOUR=4 PORT=8103 ZYNCBASE_PORT=3103 ZYNCBASE_DATA_DIR=/home/freebsd/data/verso exec bun examples/verso/server.ts'
```

Annex and Verso hash and publish their assets on boot. Quorum's `dist/` is
published by Wrangler during the build/deploy step; its action dispatcher only
serves room actions and does not serve or publish browser assets.

Verso's `VERSO_DAILY_RESET_UTC_HOUR=4` handles the `04:00 UTC` daily sandbox reset in-process (clearing pages and re-seeding Welcome with zero downtime and no cron job required).

---

## 5. Verification Checklist

Run from outside the VM once DNS and Worker Routes are active:

```sh
# 1. Static CDN pages & headers (all should return HTTP 200 + Cache-Control / X-Content-Type-Options)
curl -I https://annex.zyncbase.dev/
curl -I https://quorum.zyncbase.dev/
curl -I https://quorum.zyncbase.dev/r/testroom   # Quorum SPA fallback -> 200 index.html
curl -I https://verso.zyncbase.dev/

# 2. Backend /health endpoints bypassed cleanly to Nginx -> Bun
curl -s https://annex.zyncbase.dev/health
curl -s https://verso.zyncbase.dev/health
```

In browser DevTools across two windows for each app, verify:
- Quorum uses anonymous tickets at `POST /auth/ticket`; there is no app `/session` endpoint.
- Verso's `POST /session` returns HTTP `200` with its database URL.
- `wss://<app>.zyncbase.dev/ws?ticket=...` upgrades with status `101 Switching Protocols`.
- **Annex:** territory claims sync, countdown shows UTC hour boundary, lobby credits link to ZyncBase.
- **Quorum:** direct link `/r/<code>` loads cleanly, room header shows `Expires in 7 days`, Reveal updates all clients.
- **Verso:** live Yjs collaboration & carets sync across windows, daily reset note appears in sidebar, and revisiting `#/<stale-id>` after reset falls back to `Welcome`.
