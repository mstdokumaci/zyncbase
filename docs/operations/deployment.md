---
title: Deployment
description: Native binaries, distroless Docker deployment, CPU/mount requirements, TLS, reverse proxying, and production security notes.
---

# Deployment

ZyncBase is designed for single-node operation with zero external infrastructure dependencies. All server state lives in one SQLite WAL database directory.

> [!NOTE]
> Backups and restores are built into the server CLI, while automatic multi-node failover and replication are not. Plan for scheduled snapshots or continuous WAL replication via [Backups and Restore](./backups-and-restore.md).

## Supported Platforms & Binaries

Self-contained native server binaries are published for:

- **Linux (`x86_64`, `arm64`)**: Minimal glibc 2.28+ dynamic dependencies, with LibreSSL and SQLite compiled in. Alpine/musl is not supported.
- **macOS (`arm64`, `x64`)**: Links against Apple system libraries only.
- **Windows**: Run the server inside **WSL 2** (keeping your project and `dataDir` on the Linux filesystem rather than `/mnt/c`) or via **Docker**. The TypeScript SDKs (`@zyncbase/client`, `@zyncbase/backend`, `@zyncbase/testing`) run natively on Windows.

You can run the binary directly (`zyncbase --config zyncbase-config.json`), launch it through the `zyncbase` npm package (`bunx zyncbase --config zyncbase-config.json`), or use the official Docker image.

> [!TIP]
> For a self-contained single-container production setup (`nginx-light` + ZyncBase + optional Bun action worker + optional Litestream + Day-1 static hosting), run `bunx zyncbase deploy init --fly` and follow [Deploy to Fly.io](./deploy-fly.md).

## Docker Deployment

The official multi-arch image `ghcr.io/mstdokumaci/zyncbase` packages the Linux glibc 2.28+ binary on `gcr.io/distroless/base-debian12:nonroot` (including `/etc/ssl/certs/ca-certificates.crt` for HTTPS `jwksUrl` fetches), runs as non-root `65532:65532`, stores data in `/data`, and defines a built-in `HEALTHCHECK` using `zyncbase healthcheck`.

> [!IMPORTANT]
> ZyncBase requires at least **2 CPU cores / 2 vCPUs** (`ThreadBudget` rejects 1-vCPU containers on startup). Ensure container CPU limits (`--cpus` / `cpus`) allocate at least `2`.

```bash
docker run -d --name zyncbase \
  --cpus 2 \
  -p 3000:3000 \
  -v zyncbase-data:/data \
  -v "$PWD/zyncbase-config.json:/etc/zyncbase/zyncbase-config.json:ro" \
  -v "$PWD/schema.json:/etc/zyncbase/schema.json:ro" \
  -v "$PWD/authorization.json:/etc/zyncbase/authorization.json:ro" \
  ghcr.io/mstdokumaci/zyncbase:latest
```

> [!NOTE]
> Mounting `/etc/zyncbase/zyncbase-config.json` **replaces** the image's default configuration rather than merging settings, so your mounted config must explicitly include `"dataDir": "/data"` (and bind `"server.host"` / `"server.port"`, e.g. `0.0.0.0:3000`). The `authorization.json` mount is optional if your config does not reference `./authorization.json`.

### Docker Compose with Litestream

```yaml
services:
  zyncbase:
    image: ghcr.io/mstdokumaci/zyncbase:latest
    ports:
      - "3000:3000"
    volumes:
      - zyncbase_data:/data
      - ./zyncbase-config.json:/etc/zyncbase/zyncbase-config.json:ro
      - ./schema.json:/etc/zyncbase/schema.json:ro
      - ./authorization.json:/etc/zyncbase/authorization.json:ro
    deploy:
      resources:
        limits:
          cpus: "2.0"

  litestream:
    image: litestream/litestream:0.3
    command: ["replicate", "-config", "/etc/litestream.yml"]
    user: "65532:65532"
    volumes:
      - zyncbase_data:/data
      - ./litestream.yml:/etc/litestream.yml:ro
    depends_on:
      zyncbase:
        condition: service_healthy

volumes:
  zyncbase_data:
```

Create `./litestream.yml` next to `compose.yaml` pointing at the `/data` volume path:

```yaml
dbs:
  - path: /data/zyncbase.db
    replicas:
      - url: s3://my-bucket/zyncbase
```

Provide S3 credentials to the `litestream` container via secret-backed environment variables (such as `LITESTREAM_ACCESS_KEY_ID` and `LITESTREAM_SECRET_ACCESS_KEY` or standard `AWS_*` variables from an untracked env file or Docker secret), a read-only credentials file mounted into the container and readable by UID `65532`, or an instance/task IAM role reachable from inside the container.

## Typical Production Topology (Static CDN + ZyncBase + Workers)

Most ZyncBase apps keep static assets off the database node entirely:

```text
Browser
  ├── Static SPA / assets ──► CDN (e.g. Cloudflare Workers Static Assets)
  └── /auth/ticket & /ws  ──► Reverse Proxy (TLS + per-IP rate limit) ──► ZyncBase
                                                                            ▲
Backend Workers (optional: actions, Yjs compactor, simulation) ─────────────┘
  (outbound serviceAuth WebSocket — no public HTTP port required)
```

For apps using anonymous auth or an external JWKS provider, you often do not need a custom HTTP API server at all — see [Quorum: Live Decision Room](../examples/quorum.md) for a complete zero-HTTP-server deployment. For sizing memory, CPU, and fanout on a single node, see [Benchmarks & Sizing](./benchmarks.md).

## TLS & Reverse Proxying

- **Direct TLS**: Set `server.tls.certFile` and `server.tls.keyFile` in [Server Configuration](../reference/configuration.md#server). The same listener serves `wss://` WebSockets and HTTPS `POST /auth/ticket` exchanges. Certificate loading errors stop startup rather than falling back to plaintext; restart the server after rotating certificates.
- **Reverse Proxy**: When terminating TLS at Caddy, Nginx, Cloudflare, or a load balancer, forward both WebSocket upgrades (`/` or `/ws`) and HTTP `POST /auth/ticket` requests to ZyncBase. Keep ZyncBase itself bound privately behind a firewall or private network so clients cannot bypass proxy controls.

## Security Notes

- **Origin policy**: Set `security.allowedOrigins` to your app's browser origins (exact, or a leftmost `*.` wildcard such as `https://*.example.com` for dynamic subdomains). Browsers on any other origin are refused tickets and WebSocket upgrades; non-browser clients without an `Origin` header (backend workers, scripts) are unaffected. `security.allowLocalhost` is `true` by default and admits `localhost`, `127.0.0.1`, and `[::1]` on any port — set `"allowLocalhost": false` in production unless local origins are explicitly needed.
- **Per-IP rate limiting**: ZyncBase does not inspect client IPs; per-IP policy lives at the edge. Rate-limit `POST /auth/ticket` and WebSocket upgrades per client IP at your proxy, CDN, or load balancer. `security.violationThreshold` closes only the offending connection.
- **Protect backup artifacts**: Backups contain every namespace, user, and row and bypass `authorization.json` entirely. Use `umask 077`, disk encryption, and bucket-side encryption, and never commit snapshots to source control.
