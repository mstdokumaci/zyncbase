---
title: Going to Production
description: Checklist for moving zyncbase-config.json, secrets, authorization, migrations, and backups from local dev to production.
---

# Going to Production

Unlike `zyncbase dev`, running the server directly (`zyncbase --config zyncbase-config.json` or via Docker) executes your configuration verbatim with zero automatic overrides. Walk through this checklist before exposing an instance to real users.

## 1. Lock Down Authentication & Secrets

- **Disable anonymous access** unless your app intentionally allows unauthenticated sessions (`"authentication": { "anonymous": { "enabled": false } }`).
- **Set real 32+ byte secrets** for every `${...}` placeholder in `zyncbase-config.json`:
  - `authentication.jwt.secret` (or configure `authentication.jwt.jwksUrl` for asymmetric OIDC verification with explicit `algorithm`, `issuer`, and `audience`). At least 32 bytes for `HS256`, 48 for `HS384`, 64 for `HS512`.
  - `authentication.ticket.secret` (at least 32 bytes; if omitted, restarts invalidate in-flight WebSocket tickets).
  - `authentication.service.secret` (at least 32 bytes, **must differ** from `authentication.jwt.secret`).
- Generate secrets with `openssl rand -hex 32`. Never commit production secrets to source control.

## 2. Configure `authorization.json`

Omitting `"authorization"` falls back to permissive playground defaults. Always supply an explicit `"authorization": "./authorization.json"` file with fail-closed wildcard rules (`{ "collection": "*", "read": false, "write": false }`, `{ "action": "*", "invoke": false }`). Only service sessions can register action workers, so keep `authentication.service.secret` on your backend.

See [Authorization](../reference/authorization.md) and [Authentication & Multi-Tenancy](../guides/auth-and-multitenancy.md).

## 3. Restrict Browser Origins & Edge Rate Limits

- Set `security.allowedOrigins` to your HTTPS origins (e.g., `["https://app.example.com"]`, or `["https://*.example.com"]` when every subdomain is trusted).
- Set `"security": { "allowLocalhost": false }` unless you explicitly want localhost browser origins admitted.
- Terminate TLS directly (`server.tls`) or behind a reverse proxy forwarding `/ws` (WebSocket upgrade) and `POST /auth/ticket`, and enforce per-IP rate limits at the proxy/CDN edge.

## 4. Gate Releases in CI

Add both static checks to your CI pipeline before building releases:

```sh
# Fail if generated TypeScript types drifted from schema.json
bunx -p @zyncbase/client zyncbase-generate --schema schema.json --out src/zyncbase-schema.ts --check

# Fail if schema changes require a migration or migration SQL is invalid
# (works with unresolved ${...} secret placeholders; no dummy secrets needed)
zyncbase migrate check --config zyncbase-config.json
```

Before deploying a schema change, rehearse the migration against a production backup copy with `zyncbase migrate apply --dry-run` (see [Monitoring and Upgrades](../operations/monitoring-and-upgrades.md)).

## 5. Enable Monitoring, Health Checks & Backups

- Set `"security": { "statsToken": "${ZYNCBASE_STATS_TOKEN}" }` and scrape `/metrics` (Prometheus) or `/stats` (JSON), and wire `/health` to your process supervisor or container healthcheck.
- Allocate at least **2 vCPUs** (`ThreadBudget` refuses 1-vCPU hosts/containers).
- Schedule `zyncbase backup` snapshots (every 15 minutes via cron/systemd) plus offsite copies or Litestream WAL replication, and run a quarterly restore drill.

## Continue to Operations

- [Deploy to Fly.io](../operations/deploy-fly.md): Scaffold a single-container deployment (`zyncbase deploy init --fly`) with `nginx-light`, optional Bun worker, and optional Litestream.
- [Deployment](../operations/deployment.md): Docker, Compose + Litestream, TLS, and proxy setup.
- [Backups and Restore](../operations/backups-and-restore.md): Snapshot scheduling, Litestream, and restore runbook.
- [Monitoring and Upgrades](../operations/monitoring-and-upgrades.md): Metrics alerts and schema migration upgrades.
