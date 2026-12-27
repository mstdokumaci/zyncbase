---
title: CLI Reference
description: Server CLI commands, zyncbase dev launcher flags and environment variables, and zyncbase-generate codegen options.
---

# CLI Reference

ZyncBase ships two CLI binaries across its packages: `zyncbase` (project scaffolding, dev launcher, and native server subcommands) and `zyncbase-generate` (TypeScript schema and React bindings generator from `@zyncbase/client`).

## Server CLI (`zyncbase`)

Running `zyncbase` through `bunx zyncbase` or the `zyncbase` binary handles `init` and `dev` directly in JavaScript and otherwise downloads and caches the matching native executable on first use (unless `ZYNCBASE_BINARY` is set), forwarding all server flags and subcommands.

```sh
zyncbase [--config <path>]
```

Starts the ZyncBase server. When `--config` is omitted, the server loads `./zyncbase-config.json` if present or falls back to defaults. See [Server Configuration](./configuration.md) for settings.

### Subcommands

| Command | Behavior |
|---|---|
| `zyncbase [--config <path>]` | Start the ZyncBase server and listen until shutdown. |
| `zyncbase backup <out.db> [--config <path>] [--data-dir <dir>]` | Write a consistent online SQLite snapshot to `<out.db>`. Refuses to overwrite an existing file. |
| `zyncbase restore <in.db> [--config <path>] [--data-dir <dir>] [--no-safety-copy]` | Offline restore of `<in.db>` into the data directory. Keeps `zyncbase.db.pre-restore-<timestamp>` unless `--no-safety-copy` is passed. |
| `zyncbase verify <in.db>` | Verify snapshot integrity without touching the live database. |
| `zyncbase healthcheck [--config <path>] [--url <url>]` | Probe `/health` and exit non-zero if unhealthy. Loopback binds skip TLS SAN verification; remote hosts verify TLS. |
| `zyncbase migrate status [--config <path>] [--data-dir <dir>] [--db <file>]` | Print applied and target schemas, pending migrations, planned steps, and blockers without modifying the database. |
| `zyncbase migrate new <name> [--from <file.db\|schema.json>] [--amend] [--config <path>] [--data-dir <dir>]` | Create a timestamped migration directory and `migration.sql` scaffold. `--amend` regenerates the newest unshared migration. |
| `zyncbase migrate check [--config <path>]` | Validate migration folders, schema versions, chain continuity, and SQL allowlist without a database. |
| `zyncbase migrate apply [--dry-run] [--config <path>] [--data-dir <dir>] [--db <file>]` | Apply pending migrations without starting the server. `--dry-run` rolls back changes and skips the pre-migration snapshot. |
| `zyncbase reset --yes [--config <path>] [--data-dir <dir>] [--no-safety-copy]` | Move the database and WAL sidecars aside (or delete with `--no-safety-copy`) before starting fresh. Dry-runs without `--yes`. |
| `zyncbase namespace delete <name> [--yes] [--config <path>] [--data-dir <dir>] [--db <file>]` | Offline delete of one namespace and every row owned by it. Previews row counts without `--yes`. Refuses `$global` and cross-namespace foreign-key references. |
| `zyncbase help` / `zyncbase --help` | Print CLI usage. |

Offline CLI subcommands (`migrate`, `backup`, `restore`, `reset`, `namespace delete`, and `healthcheck --config`) skip server-only runtime secret, origin, and authorization-file checks and do not create `dataDir` eagerly when validating config. Configs containing unresolved `${...}` placeholders work in CI and local scripts without exporting dummy secrets.

See [Schema Migrations](./migrations.md) and [Backups and Restore](../operations/backups-and-restore.md) for workflows and locking rules.

### Namespace Delete

`zyncbase namespace delete <name>` removes the namespace's rows from every table with a `namespace_id` column, including `users`, then deletes its `_zync_namespaces` row. Global rows in namespace 0 are untouched. It acquires the exclusive data-directory lock, so stop the server first. Without `--yes` it prints the namespace id and per-table row counts and fails with a confirmation error; run it again with `--yes` to delete.

`$global` cannot be deleted. The command refuses if a row in another namespace has a foreign key to a row being deleted, because `CASCADE` or `SET NULL` would otherwise modify another tenant. For the configured database, it completes any interrupted restore or reset recovery before continuing, including in preview mode without `--yes`. For a different `--db` file, it refuses while a restore or reset recovery is pending. Use `--` before a namespace name that starts with `-`.

`--db <file>` targets a separate database file; the lock applies to that file's directory. The database file itself must not be a symlink (symlink its containing directory instead). Only point it at a copy made with `zyncbase backup`, not a `cp` of a live WAL database. Deletion does not vacuum: SQLite reuses freed space, and `zyncbase backup` followed by restore (or a manual `VACUUM`) shrinks the file.

## Project Scaffolding (`zyncbase init`)

`zyncbase init` scaffolds a new project directory in JavaScript without downloading the native binary:

```sh
bunx zyncbase init my-app [--react | --solid] [--force]
```

| Argument / Flag | Purpose |
|---|---|
| `[dir]` | Target directory (defaults to `.`). Fails if the directory already exists and is non-empty unless `--force` is passed. |
| `--react` | Add `--react src/zyncbase-bindings.ts` to the generated `types` and `types:check` scripts, and set `"jsx": "react-jsx"` in `tsconfig.json`. |
| `--solid` | Add `--solid src/zyncbase-bindings.ts` to the generated `types` and `types:check` scripts, and set `"jsxImportSource": "@solidjs/web"` (with `"jsx": "preserve"`) in `tsconfig.json`. Mutually exclusive with `--react`. |
| `--force` | Replace generated files in an existing non-empty directory. `package.json` and `.gitignore` are overwritten entirely, so their existing dependencies, scripts, and ignore rules are lost; commit or back up existing files first. |

### Files Created

- `zyncbase-config.json`: server config pointing to `./data`, `./schema.json`, `./authorization.json`, and `${ZYNCBASE_JWT_SECRET}` / `${ZYNCBASE_SERVICE_SECRET}` placeholders.
- `schema.json`: bare schema (`{ "version": "0.1.0", "store": {} }`).
- `authorization.json`: fail-closed rule file (`namespaces: []`, `store: []`, `actions: []`).
- `package.json`: pins `@zyncbase/client` and `@zyncbase/backend` in `dependencies`, plus `zyncbase` and `@zyncbase/testing` in `devDependencies` at the exact same version (alongside `typescript`, `@types/bun`, and `@types/node`), with `dev`, `types`, `types:check`, `typecheck`, `test`, and `migrate:check` scripts.
- `tsconfig.json`: strict TypeScript configuration covering `src/` and `test/`.
- `.gitignore`: ignores `data/`, `node_modules/`, `.env`, and `.env.*` while keeping `.env.example`.
- `.env.example`: documents optional `ZYNCBASE_JWT_SECRET` and `ZYNCBASE_SERVICE_SECRET` overrides.
- `AGENTS.md`: concise project invariants and a version-locked documentation map pointing to `node_modules/zyncbase/docs/`.

## Deployment Scaffolding (`zyncbase deploy init`)

`zyncbase deploy init` scaffolds a single-container production deployment (`nginx-light` + ZyncBase + optional Bun action worker + optional Litestream replication) without downloading the native binary:

```sh
bunx zyncbase deploy init --fly [dir] [--app <name>] [--region <code>] [--worker <path>] [--litestream] [--force]
```

| Argument / Flag | Purpose |
|---|---|
| `--fly` | Required deployment target. Generates `fly.toml` pinned for single-writer SQLite (`kill_signal = "SIGTERM"`, `kill_timeout = "35s"`, `cpus = 2`, `strategy = "immediate"`, `[[restart]]` `policy = "always"`, `auto_stop_machines = "off"`, `auto_start_machines = false`, `min_machines_running = 1`, `/app/data` mount with `snapshot_retention = 7`). |
| `[dir]` | Existing project directory (defaults to `.`). Fails if missing or not a directory. |
| `--app <name>` | Target app name (`1-63` lowercase letters, digits, or hyphens). Defaults to the sanitized `package.json` `name` or directory name. |
| `--region <code>` | Primary 3-letter lowercase Fly.io region code (defaults to `iad`). |
| `--worker <path>` | Optional relative path (must stay inside the project root) written to `ENV ZYNCBASE_WORKER=<path>` in `Dockerfile`. |
| `--litestream` | Bundle the Litestream binary in `Dockerfile` and write `deploy/litestream.yml` (activated only when `LITESTREAM_REPLICA_URL` is set at runtime). |
| `--force` | Overwrite existing deployment files. Without `--force`, any conflicting file aborts before anything is written. |

### Files Created

- `Dockerfile`: Multi-stage image (`oven/bun:1-debian`) with `tini`, `nginx-light`, and `ghcr.io/mstdokumaci/zyncbase:<version>` (plus optional `litestream`).
- `.dockerignore`: Excludes `.git`, `.env*`, `node_modules`, `data`, `dist`, tests, and local SQLite files.
- `deploy/nginx.conf`: Non-root `nginx-light` config listening dual-stack on `:8080` (proxying `/auth/*`, `/ws*`, and HTTP/1.1 `/health` to `127.0.0.1:3000` with per-IP rate limiting, blocking public `/stats` and `/metrics`, serving `/app/dist` for Day-1 static hosting with a CDN recommendation, and leaving a commented template for optional custom HTTP routes) and dual-stack on internal `:8081` (proxying `GET /metrics` using `/tmp/nginx-metrics-auth.conf*`). Temp paths live under `/tmp`, errors log to `stderr`, and `access_log` is `off`.
- `deploy/start.ts`: Zero-dependency supervisor that generates a per-boot `ZYNCBASE_STATS_TOKEN` if unset, waits for ZyncBase `/health`, pipes and continuously forwards ZyncBase stderr while other services inherit stdio, launches optional Litestream and the optional Bun worker, writes the `0600` `/tmp/nginx-metrics-auth.conf` header snippet, launches Nginx (`-e stderr`), fails fast if critical processes (`zyncbase`, `nginx`) crash, restarts non-critical processes (`worker`, `litestream`) with exponential backoff and loud `stderr` logging, and on shutdown cancels pending restart timers and stops cleanly in reverse order (`nginx` → `worker` → `zyncbase` → `litestream`) before removing the snippet.
- `fly.toml`: Pre-hardened Fly.io configuration with `[metrics]` scraping on internal port `8081`.
- `deploy/litestream.yml`: Created only when `--litestream` is passed.

See [Deploy to Fly.io](../operations/deploy-fly.md) for the full deployment, backup, and CDN offloading runbook.

## Dev Launcher (`zyncbase dev`)

`zyncbase dev` runs the same `zyncbase-config.json` that production uses, waits for readiness, launches your app or worker processes, and tears everything down cleanly on exit.

```sh
bunx zyncbase dev --config zyncbase-config.json --run "bun run server.ts" --run "bun run worker.ts"
```

### Flags

| Flag | Purpose |
|---|---|
| `--config <file>` | Config file to run. Relative paths inside it resolve against its directory. |
| `--reset` | Delete the config's data directory once before the initial start. |
| `--ephemeral` | Create a temporary data directory for the session and delete it on exit. |
| `--db-port <port>` | Override `server.port`; pass `0` to pick a free port. |
| `--host <host>` | Bind address for ZyncBase and `--run` processes. `0.0.0.0` adds LAN origins and prints the LAN URL. |
| `--run <command>` | Shell command started once ZyncBase is ready. Repeat for an app server, worker, or frontend dev server. The first command to exit stops the rest. |
| `--watch` | Restart ZyncBase when the config, schema, authorization, migrations, or TLS files change. `--run` commands stay up across restarts and the database port stays pinned. |

During `zyncbase dev`, the launcher prints every override it applies: data directory (`--ephemeral` or `--reset`), host/port, `security.allowLocalhost: true`, app origins added to `security.allowedOrigins`, and random development secrets generated for any unset `${ZYNCBASE_*}` placeholder in a secret field.

If `--watch` restarts ZyncBase and a schema change requires a migration, the launcher prints both options: `zyncbase dev --reset ...` for throwaway dev data or `zyncbase migrate new` to keep existing data.

### Development Environment Variables

| Variable | Default | Purpose |
|---|---|---|
| `PORT` | `8080` | App HTTP listener port passed to `--run` commands. |
| `HOST` | config `server.host` | Bind address override for ZyncBase and the app (app default `127.0.0.1`). |
| `ORIGINS` | `http://localhost:$PORT` | Comma-separated browser origins added to `security.allowedOrigins`. |
| `ZYNCBASE_PORT` | config `server.port` | ZyncBase port override (`0` picks a free port). |
| `ZYNCBASE_DATA_DIR` | config `dataDir` | Data directory override. |
| `ZYNCBASE_SERVER_BIN` | `ZYNCBASE_BINARY`, `zig-out/bin/zyncbase`, then release binary | Server executable path. Read even when `env: false` in `startZyncBase`. |
| `ZYNCBASE_URL` | unset | Connect to an external ZyncBase instance instead of spawning one. |
| `ZYNCBASE_QUIET` | unset | Set to `1` to silence server logs and the override report. |
| `ZYNCBASE_*` secrets | random per start | Stable values for `${ZYNCBASE_*}` placeholders in secret fields. |

### Binary & Cache Environment Variables

| Variable | Purpose |
|---|---|
| `ZYNCBASE_BINARY` | Use this native binary directly instead of downloading or looking up the cached release binary (CI, Docker, air-gapped environments). |
| `ZYNCBASE_CACHE_DIR` | Cache root for downloaded native binaries. Defaults to `~/Library/Caches/zyncbase` on macOS and `$XDG_CACHE_HOME/zyncbase` (or `~/.cache/zyncbase`) on Linux. |
| `ZYNCBASE_RELEASE_BASE_URL` | Override the release asset base URL for mirrors or testing. |

> [!NOTE]
> The launcher runs on Bun 1.3.13+ or Node 22+ and supports macOS (`arm64`, `x64`) and Linux (`arm64`, `x64`, glibc 2.28+; Alpine/musl is not supported). On Windows, run the server in WSL 2 (keeping `dataDir` on the Linux filesystem) or Docker and point `ZYNCBASE_URL` at it.

## Type Generator (`zyncbase-generate`)

`zyncbase-generate` reads `schema.json` and generates TypeScript types (`ZyncBaseSchema`, `ZyncBaseActions`, `ZyncBasePresence`, `AppClient`, `createAppClient`, `AppRowOf`, `<Collection>Row`, `enums`, `limits`, `schemaVersion`), optional React hook bindings, optional Solid bindings, and validated Yjs metadata exports.

```sh
bunx -p @zyncbase/client zyncbase-generate --schema schema.json --out src/zyncbase-schema.ts
```

### Flags

| Flag | Required | Purpose |
|---|---|---|
| `--schema <path>` | Yes | Path to `schema.json`. |
| `--out <path>` | Yes | Output path for the generated TypeScript module (must differ from `--schema`). |
| `--react <path>` | No | Output path for a `"use client"` typed React hooks module bound via `createZyncBaseReact`. |
| `--solid <path>` | No | Output path for a typed Solid bindings module bound via `createZyncBaseSolid`. See [Solid API](./solid.md). |
| `--watch` | No | Watch `schema.json` and regenerate on save. |
| `--check` | No | Exit non-zero if the checked-in generated file(s) are out of date (for CI). |

See [Type Generation Guide](../guides/type-generation.md) for generated exports and usage patterns.
