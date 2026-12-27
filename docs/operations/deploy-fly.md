---
title: Deploy to Fly.io
description: Single-container Fly.io deployment with nginx-light, ZyncBase, an optional Bun action worker, optional Litestream replication, and CDN offloading.
---

# Deploy to Fly.io

`zyncbase deploy init --fly` scaffolds a self-contained single-container deployment for Fly.io with **one image, one volume, one port, and zero browser CORS setup** on Day 1. Everything is declared in git and operated via `flyctl`, so developers and AI coding agents can deploy, verify, and manage backups without clicking through a dashboard.

## Architecture (Single Container with `nginx-light`)

```text
Fly Proxy (:443, TLS termination)
  └── Container :8080 (tini PID 1, non-root `bun` user)
        ├── nginx-light (:8080, IPv4 + IPv6)
        │     ├── /auth/*, /ws*       ──► 127.0.0.1:3000 (ZyncBase, per-IP limit_req)
        │     ├── /health             ──► 127.0.0.1:3000 (HTTP/1.1 liveness probe)
        │     ├── /stats, /metrics    ──► 404 (public listener blocked)
        │     └── /*                  ──► /app/dist (Day-1 static SPA; move to a CDN later)
        │
        ├── nginx-light (:8081, private 6PN only; Fly [metrics] scraper)
        │     └── GET /metrics        ──► 127.0.0.1:3000/metrics (Bearer header from /tmp)
        │
        ├── ZyncBase (127.0.0.1:3000, volume mounted at /app/data)
        ├── Bun action worker (optional; outbound ws://127.0.0.1:3000/ws)
        └── Litestream (optional; replicates /app/data/zyncbase.db → S3/R2)
```

- **Why `nginx-light`?** It is small, uses negligible memory per idle WebSocket, has zero GC pauses, and adds per-IP rate limiting (keyed on `Fly-Client-IP`, `CF-Connecting-IP`, or `X-Forwarded-For`) so one client cannot exhaust `POST /auth/google`, `POST /auth/ticket`, or WebSocket handshakes.
- **No custom HTTP server required:** Most ZyncBase apps do not need a Bun HTTP server. Use ZyncBase actions plus an external JWKS provider or anonymous auth. `deploy/nginx.conf` leaves a **commented-out template block** you can uncomment only if you need webhooks, OAuth callbacks, or custom HTTP routes on `127.0.0.1:4000`.
- **Day-1 static hosting:** Serving `/app/dist` from `nginx-light` keeps the initial deploy to one service and one origin. Once traffic grows, **strongly prefer moving static assets to a CDN** (see [Move Static Assets to a CDN](#move-static-assets-to-a-cdn-strongly-recommended)).

## Scaffold with `zyncbase deploy init --fly`

Run inside your existing ZyncBase project directory:

```sh
bunx zyncbase deploy init --fly
```

Pass optional flags as needed:

```sh
bunx zyncbase deploy init --fly \
  --app my-app \
  --region fra \
  --worker src/worker.ts \
  --litestream
```

| Flag | Default | Purpose |
| --- | --- | --- |
| `--fly` | required | Generate Fly.io configuration (`fly.toml`). |
| `--app <name>` | `package.json` `name` or dir name | Fly.io app name (sanitized to lowercase `[a-z0-9-]`). |
| `--region <code>` | `iad` | Primary 3-letter Fly.io region code. |
| `--worker <path>` | unset | Relative path to your Bun action worker entrypoint (`ZYNCBASE_WORKER`). |
| `--litestream` | off | Bundle the Litestream binary and generate `deploy/litestream.yml`. |
| `--force` | off | Overwrite existing deployment files. |

### Files Created

| File | Role |
| --- | --- |
| `Dockerfile` | Multi-stage image based on `oven/bun:1-debian` with `tini`, `nginx-light`, and the exact matching `ghcr.io/mstdokumaci/zyncbase:<version>` binary (plus optional `litestream`). Runs `bun run build` only when `package.json` defines a `build` script. |
| `.dockerignore` | Excludes `.git`, `.env*`, `node_modules`, `data`, `dist`, tests, and local SQLite files. |
| `deploy/nginx.conf` | Hardened non-root `nginx-light` config listening dual-stack on `:8080` (proxying `/auth/*`, `/ws*`, and HTTP/1.1 `/health` to `127.0.0.1:3000`, blocking public `/stats` and `/metrics`, serving `/app/dist`, and leaving a commented template for optional HTTP routes) and dual-stack on internal `:8081` (proxying `GET /metrics` with the bearer header included from `/tmp/nginx-metrics-auth.conf`). All temp paths live under `/tmp`, errors log to `stderr`, and `access_log` is `off`. |
| `deploy/start.ts` | Zero-dependency supervisor: generates a per-boot `ZYNCBASE_STATS_TOKEN` if unset, starts ZyncBase with a dedicated stderr pipe that it forwards continuously while other services inherit stdio, waits for `/health` `200` (covering startup migrations), starts optional Litestream / Bun worker, writes the `0600` `/tmp/nginx-metrics-auth.conf` header snippet, starts Nginx (`-e stderr`), fails fast if critical processes (`zyncbase`, `nginx`) exit unexpectedly, restarts non-critical processes (`worker`, `litestream`) with exponential backoff and loud `stderr` logging, and on shutdown cancels pending restart timers and shuts down in order (`nginx` → `worker` → `zyncbase` → `litestream`) before removing the snippet. |
| `fly.toml` | Pre-hardened Fly.io config with `kill_signal = "SIGTERM"`, `kill_timeout = "35s"`, `cpus = 2`, `strategy = "immediate"`, `[[restart]]` (`policy = "always"`), `auto_stop_machines = "off"`, `auto_start_machines = false`, `min_machines_running = 1`, `/app/data` mount (`snapshot_retention = 7`), `/health` check, and `[metrics]` scraping on internal port `8081`. |
| `deploy/litestream.yml` | Created only with `--litestream`; replicates `/app/data/zyncbase.db` to `${LITESTREAM_REPLICA_URL}`. |

## Prepare `zyncbase-config.json`

Update `zyncbase-config.json` before your first production deploy:

1. Bind ZyncBase to loopback so clients cannot bypass `nginx-light` rate limits:
   ```json
   {
     "server": { "host": "127.0.0.1", "port": 3000 },
     "dataDir": "./data"
   }
   ```
2. Restrict browser origins, disable localhost origins, and wire the Prometheus metrics token:
   ```json
   {
     "security": {
       "allowedOrigins": ["https://my-app.fly.dev"],
       "allowLocalhost": false,
       "statsToken": "${ZYNCBASE_STATS_TOKEN}"
     }
   }
   ```
3. Set `authentication.ticket.secret` to a `${ZYNCBASE_TICKET_SECRET}` placeholder if you want in-flight tickets to survive restarts. Keep `authentication.jwt.secret` and `authentication.service.secret` distinct (32+ bytes each).
4. Run the verification checks before deploying:
   ```sh
   bun run types:check
   bun run migrate:check
   bun test
   ```

See [Going to Production](../getting-started/going-to-production.md) for the full production checklist.

## First Deploy (CLI / Agent Workflow)

Every step works non-interactively with `flyctl`:

```sh
# 1. Create the Fly.io app
fly apps create my-app

# 2. Create a single persistent volume in fly.toml's primary_region (size >= 2x expected DB; default iad, or fra if passed via --region fra)
fly volumes create zyncbase_data --app my-app --region fra --size 3 --count 1 --snapshot-retention 7 -y

# 3. Set production secrets (add ZYNCBASE_TICKET_SECRET if configured)
fly secrets set --app my-app \
  ZYNCBASE_JWT_SECRET="$(openssl rand -hex 32)" \
  ZYNCBASE_SERVICE_SECRET="$(openssl rand -hex 32)"

# 4. Deploy exactly one machine (never --ha=true for SQLite)
fly deploy --ha=false
```

> [!IMPORTANT]
> Keep `--ha=false` and `strategy = "immediate"`. ZyncBase uses single-node SQLite WAL and runs schema migrations on startup; two machines must never share or concurrently mount the same volume. Keep `cpus = 2` or higher (`ThreadBudget` rejects 1-vCPU machines on startup), `[[restart]]` with `policy = "always"` so unintended exits recover without a retry cap, `auto_stop_machines = "off"` so WebSocket connections and background workers stay live, and `auto_start_machines = false` so Fly Proxy cannot wake an explicitly stopped Machine (`fly machine stop`) during maintenance or recovery.

On container boot, if started as root (Fly/Docker default), the image ensures `/app/data` is owned by `bun:bun` and drops privileges via `setpriv` before starting `deploy/start.ts`.

## Verify & Operate

```sh
# Confirm the Machine is started and passing health checks
fly status --app my-app

# Public liveness check (proxied through nginx-light to ZyncBase)
curl -i https://my-app.fly.dev/health

# Live container logs (nginx + worker + ZyncBase + start.ts)
fly logs --app my-app

# Inspect schema migration status inside the running container
fly ssh console --app my-app -C "/usr/local/bin/zyncbase migrate status --config /app/zyncbase-config.json"
```

> [!NOTE]
> Deploying to a previously `stopped` Machine can promote the new release while leaving the Machine `stopped`. Because `fly.toml` sets `auto_start_machines = false`, incoming HTTP traffic will not wake it (requests fail until it is started). Confirm `fly status --app my-app` shows the Machine `started` with passing health checks; if it is `stopped`, run:
> ```sh
> fly machine start <machine_id> --app my-app
> ```

### Prometheus Metrics on Fly.io

`/stats` and `/metrics` remain `404` on the public `:8080` listener. The generated `fly.toml` configures Fly's scraper on internal port `8081` (`[metrics]`), which is never mapped in `[http_service]` and is reachable only over Fly's private 6PN network:

```toml
[metrics]
  port = 8081
  path = "/metrics"
```

`deploy/start.ts` generates a random 32-byte hex `ZYNCBASE_STATS_TOKEN` on every boot when the env var is unset (no extra Fly secret or hardcoded token in git), passes it to ZyncBase, and writes a `0600` `/tmp/nginx-metrics-auth.conf` snippet containing `proxy_set_header Authorization "Bearer <token>";` before launching Nginx. `nginx-light` includes that snippet in the internal `:8081` `GET /metrics` location and returns `404` for all other paths (`405` for non-`GET`). Set `ZYNCBASE_STATS_TOKEN` explicitly only if you want a fixed token across restarts (for example, to query `127.0.0.1:3000/stats` over SSH).

Because `zyncbase dev` and `createTestRuntime` also auto-generate unset `${ZYNCBASE_STATS_TOKEN}` placeholders, the same `zyncbase-config.json` works locally, in tests, and on Fly.

Verify the internal listener over SSH:

```sh
fly ssh console --app my-app -C "sh -c 'curl -s http://127.0.0.1:8081/metrics | head'"
```

Alert starting points: watch `zyncbase_checkpoint_failures_total`, a growing `zyncbase_wal_size_bytes`, `zyncbase_write_queue_pending` near `16,384`, `zyncbase_read_queue_pending` near `65,536`, and rising `zyncbase_subscription_rejections_total`. See [Monitoring and Upgrades](./monitoring-and-upgrades.md) for full metric details and migration rollbacks.

To graph all ZyncBase metrics in Fly's hosted Grafana (`fly dashboard metrics` or `fly-metrics.net`), open **Dashboards → New → Import** and upload [grafana-dashboard.json](./grafana-dashboard.json) (also bundled at `node_modules/zyncbase/docs/operations/grafana-dashboard.json`).

## Backups on Fly.io

Use at least two layers: Fly volume snapshots for quick host recovery, plus either periodic `zyncbase backup` snapshots or continuous Litestream replication offsite.

### 1. Fly Volume Snapshots (Automatic Daily)

The generated `fly.toml` sets `snapshot_retention = 7` under `[mounts]`, which applies to volumes created by `fly deploy` (configurable from 1 to 60 days). Manually created volumes use `--snapshot-retention 7` on `fly volumes create` as shown above. For an existing volume, update retention directly:

```sh
fly volumes update <vol_id> --snapshot-retention 7
```

```sh
# List existing snapshots
fly volumes list --app my-app
fly volumes snapshots list <vol_id>

# Create an on-demand snapshot before risky changes
fly volumes snapshots create <vol_id>
```

Creating a volume from a snapshot produces a new **unattached** volume; it does not attach to the existing Machine. To recover while keeping the old volume until verified:

1. Create a new volume in `fly.toml`'s `primary_region` (`fra` in this example; pass `--size 3`, or the source volume's current size if it has been expanded) and note the returned `<restored_vol_id>`:
   ```sh
   fly volumes create zyncbase_data --app my-app --region fra --size 3 --snapshot-retention 7 --snapshot-id <snapshot_id> -y
   ```
2. Stop the existing Machine so it releases the live database lock (it stays stopped because `fly.toml` sets `auto_start_machines = false`):
   ```sh
   fly machine list --app my-app
   fly machine stop <old_machine_id> --app my-app
   ```
3. Attach the restored volume to a replacement Machine:
   ```sh
   fly machine clone <old_machine_id> --app my-app --attach-volume <restored_vol_id>:/app/data
   ```
4. Verify `/health` and the restored data, then destroy the old stopped Machine (`fly machine destroy <old_machine_id> --app my-app`) and old volume once confirmed.

### 2. Online `zyncbase backup` Snapshots

Take a consistent online SQLite snapshot without stopping ZyncBase, copy it off the machine, and verify it locally:

```sh
fly ssh console --app my-app \
  -C "/usr/local/bin/zyncbase backup /tmp/zyncbase-backup.db --config /app/zyncbase-config.json"

fly ssh sftp get /tmp/zyncbase-backup.db ./zyncbase-backup.db --app my-app
zyncbase verify ./zyncbase-backup.db
```

Remove `/tmp/zyncbase-backup.db` from the machine afterward (`fly ssh console --app my-app -C "rm -f /tmp/zyncbase-backup.db"`). See [Backups and Restore](./backups-and-restore.md) for retention schedules, disk-space guidance, and restore drills.

### 3. Optional Continuous Replication with Litestream (`--litestream`)

If you scaffolded with `--litestream`, `Dockerfile` bundles the Litestream binary and `deploy/litestream.yml` points at `/app/data/zyncbase.db`. Replication activates automatically only when `LITESTREAM_REPLICA_URL` is set (for example, S3 or Cloudflare R2):

```sh
fly secrets set --app my-app \
  LITESTREAM_REPLICA_URL="s3://my-bucket/zyncbase" \
  LITESTREAM_ACCESS_KEY_ID="<access-key>" \
  LITESTREAM_SECRET_ACCESS_KEY="<secret-key>"
```

`deploy/start.ts` shuts down Litestream **last** (after Nginx, the Bun worker, and ZyncBase have exited) so final WAL frames flush to object storage on every deploy.

To restore from Litestream offline on Fly.io without hitting the live database lock:

1. Stop the app machine to release `/app/data/zyncbase.lock`:
   ```sh
   fly machine list --app my-app
   fly machine stop <machine_id> --app my-app
   ```
2. Temporarily override the machine command so it boots with `/app/data` mounted without launching `deploy/start.ts` (`fly machine update` starts the Machine automatically, and `--skip-health-checks` prevents it from waiting for `/health` while running `sleep infinity`):
   ```sh
   fly machine update <machine_id> --app my-app --command "sleep infinity" --skip-health-checks --yes
   ```
3. Shell into the machine, restore from Litestream into a temporary file, install it via `zyncbase restore`, ensure `/app/data` ownership for the `bun` user, and remove the temporary file:
   ```sh
   fly ssh console --app my-app
   litestream restore -config /app/deploy/litestream.yml -o /tmp/restore.db /app/data/zyncbase.db
   /usr/local/bin/zyncbase restore /tmp/restore.db --config /app/zyncbase-config.json
   chown -R bun:bun /app/data
   rm -f /tmp/restore.db
   exit
   ```
4. Redeploy to restore the default `Dockerfile` command (`deploy/start.ts`), confirm the Machine is `started` (start it manually if it remained `stopped` because `auto_start_machines = false`), then verify `/health` and application data:
   ```sh
   fly deploy --ha=false
   fly status --app my-app
   # If the Machine is still stopped:
   # fly machine start <machine_id> --app my-app
   curl -i https://my-app.fly.dev/health
   ```

See [Backups and Restore](./backups-and-restore.md#continuous-replication-with-litestream) for `zyncbase restore` semantics (safety copies, `--no-safety-copy`, and `RestoreCommitIndeterminate` recovery).

## Move Static Assets to a CDN (Strongly Recommended)

Serving `/app/dist` from `nginx-light` is intentionally a Day-1 shortcut so you start with a single self-contained container. As soon as your app grows, move static HTML/JS/CSS/assets onto a CDN such as **Cloudflare Workers Static Assets** or **Vercel** so browser asset requests never consume database VM CPU, memory, or egress.

You have two clean options with zero server rewrite:

1. **Separate frontend origin (simplest):** Deploy `dist/` to Cloudflare Workers Static Assets or Vercel, set your client build env (e.g. `VITE_ZYNCBASE_URL=wss://my-app.fly.dev/ws`), and add the frontend origin to `security.allowedOrigins` in `zyncbase-config.json`.
2. **Same origin via Cloudflare Worker Routes:** Put Cloudflare in front of your custom domain, serve static assets from Cloudflare Workers Static Assets, and configure route bypasses so `/auth/*`, `/ws*`, and `/health` pass straight through to Fly.io.

Once assets live on a CDN, you can keep `deploy/nginx.conf` for rate limiting and WebSocket proxying (and drop the `bun run build` step from `Dockerfile` when you no longer need `/app/dist` inside the image).

## Related Documentation

- [Deployment](./deployment.md): Official Docker image, Compose + Litestream, TLS, and security notes.
- [Backups and Restore](./backups-and-restore.md): Snapshot commands, Litestream recovery, and quarterly restore drills.
- [Monitoring and Upgrades](./monitoring-and-upgrades.md): Prometheus metrics, alerts, and startup schema migrations.
- [CLI Reference](../reference/cli.md#deployment-scaffolding-zyncbase-deploy-init): All `zyncbase deploy init` flags and generated files.
