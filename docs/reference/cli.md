---
title: CLI Reference
description: Server CLI commands, zyncbase dev launcher flags and environment variables, and zyncbase-generate codegen options.
---

# CLI Reference

ZyncBase ships two CLI binaries across its packages: `zyncbase` (the server launcher and native server subcommands) and `zyncbase-generate` (TypeScript schema and React bindings generator from `@zyncbase/client`).

## Server CLI (`zyncbase`)

Running `zyncbase` through `bunx zyncbase` or the `zyncbase` binary downloads and caches the matching native executable on first use (unless `ZYNCBASE_BINARY` is set) and forwards all flags except the `dev` launcher subcommand.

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
| `zyncbase help` / `zyncbase --help` | Print CLI usage. |

See [Schema Migrations](./migrations.md) and [Backups and Restore](../operations/backups-and-restore.md) for workflows and locking rules.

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
> The launcher runs on Bun 1.3.13+ or Node 22+ and supports macOS (`arm64`, `x64`) and Linux (`arm64`, `x64` — glibc 2.28+; Alpine/musl is not supported). On Windows, run the server in WSL 2 (keeping `dataDir` on the Linux filesystem) or Docker and point `ZYNCBASE_URL` at it.

## Type Generator (`zyncbase-generate`)

`zyncbase-generate` reads `schema.json` and generates TypeScript types (`ZyncBaseSchema`, `ZyncBaseActions`, `ZyncBasePresence`, `AppClient`, `createAppClient`, `AppRowOf`, `<Collection>Row`, `enums`, `limits`, `schemaVersion`), optional React hook bindings, and validated Yjs metadata exports.

```sh
bunx -p @zyncbase/client zyncbase-generate --schema schema.json --out src/zyncbase-schema.ts
```

### Flags

| Flag | Required | Purpose |
|---|---|---|
| `--schema <path>` | Yes | Path to `schema.json`. |
| `--out <path>` | Yes | Output path for the generated TypeScript module (must differ from `--schema`). |
| `--react <path>` | No | Output path for a `"use client"` typed React hooks module bound via `createZyncBaseReact`. |
| `--watch` | No | Watch `schema.json` and regenerate on save. |
| `--check` | No | Exit non-zero if the checked-in generated file(s) are out of date (for CI). |

See [Type Generation Guide](../guides/type-generation.md) for generated exports and usage patterns.
