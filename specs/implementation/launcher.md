# Launcher

The `zyncbase` npm package installs and runs the server binary, and runs a local server from the app's config file for development and tests.

| File | Role |
| --- | --- |
| `packages/zyncbase/bin/zyncbase.js` | Command shim: picks the runtime (below) and loads `cli`. |
| `packages/zyncbase/src/cli.ts` | Command entry: runs the binary with signal forwarding, `zyncbase init`, `zyncbase deploy`, and `zyncbase dev` dispatch. |
| `packages/zyncbase/src/init.ts` | `zyncbase init` (`initProject`, `runInitCli`): project scaffolding and version-locked `AGENTS.md`. |
| `packages/zyncbase/src/deploy.ts` | `zyncbase deploy init` (`deployInit`, `runDeployCli`): single-container `nginx-light` deployment scaffolding (`--fly`). |
| `packages/zyncbase/src/template.ts` | Zero-dependency template loader/renderer (`readTemplate`, `renderTemplate`, `renderTemplateString`). |
| `packages/zyncbase/templates/` | Static and `{{VAR}}` template files copied/rendered by `init` and `deploy init` (dotfiles stored without leading dots). |
| `packages/zyncbase/src/binary.ts` | The release binary: cache lookup, download, and checksum check. |
| `packages/zyncbase/src/resolve.ts` | Platform to release-asset mapping and the cache directory. |
| `packages/zyncbase/src/dev.ts` | `zyncbase dev` (`runDevCli`), `startZyncBase`, and the public types of `zyncbase/dev`. |
| `packages/zyncbase/scripts/copy-docs.ts` | Copies root `docs/` into `packages/zyncbase/docs/` during build for offline version-locked agent docs. |

## Runtimes

Bun is the primary runtime; Node 22+ is supported for apps that prefer it.

- Bun runs the TypeScript in `src/`: `zyncbase/dev` resolves through the `bun` export condition, and the command shim imports `src/cli.ts`.
- Node runs `dist/`, built by `bun run --filter zyncbase build` (`bun build --target node` plus `tsc` declarations). Node refuses to strip types under `node_modules`, so it never loads `src/`.
- `bin/zyncbase.js` is a shell and JavaScript file at once. The shell line runs it again with `bun` when that is on `PATH`, otherwise `node`; the JavaScript then imports the matching entry. `bunx` and `npx` both start it through the shell.
- `src/` uses only Node APIs (the package type-checks against `@types/node`, not Bun's types), so the same source runs on both. The launcher tests run under Bun only.
- `types` points at the built `dist/dev.d.ts`, so a consumer's compiler never type-checks the source under its own settings.

## Binary Resolution

- `zyncbase <args>` runs `ZYNCBASE_BINARY` if set, otherwise the cached release for the package version, downloading and verifying it against `checksums.json` on first run. SIGINT and SIGTERM are forwarded; SIGHUP becomes SIGTERM.
- `zyncbase dev` and `startZyncBase` use the `serverBin` option, then `ZYNCBASE_SERVER_BIN` or `ZYNCBASE_BINARY`, then `zig-out/bin/zyncbase` in the working directory, then the release binary. They resolve it in-process before spawning, so a test run started without `node_modules/.bin` on `PATH` still finds it, and a first-run download happens before the 30-second readiness wait. An external runtime resolves nothing.

## The Config File

`zyncbase dev --config <file>` and `startZyncBase({ config })` run the same `zyncbase-config.json` that production runs with `zyncbase --config`. No launcher option builds config in code.

- The launcher parses the file as JSON, applies the dev overrides below, writes the result to a private temporary file (mode `0600`), and starts the server with `--config <temp file>`. The temporary file is removed on stop.
- The server resolves relative paths against its config file's directory ([configuration](../../docs/reference/configuration.md#relative-paths)). The written copy lives in a temporary directory, so the launcher writes every path as an absolute path against the original file: `dataDir`, `schema`, `authorization`, `migrations.dir`, and `server.tls`. It also pins the defaults the server would find next to the original: `dataDir`, `schema.json` when that file exists (otherwise the server keeps its implicit schema), and `migrations` for an inline schema.
- `${NAME}` placeholders outside those path fields stay unresolved in the written file. The server substitutes them from its environment ([configuration](../../docs/reference/configuration.md#environment-variables)). Path fields resolve their placeholders in the launcher, from the same environment the server gets. The launcher also mirrors the substitution to report the bind host and the JWT and service secrets.

## Dev Overrides

These are the only changes the launcher makes. Each applied override is printed to stderr at startup unless `quiet`; generated secrets are printed by name, never by value.

| Override | Source | Effect |
| --- | --- | --- |
| Data directory | `--ephemeral` / `ephemeral` | A new temporary directory, written to `dataDir` and deleted on stop. |
| | `dataDir`, then `ZYNCBASE_DATA_DIR` | Resolved against the caller's working directory and written to `dataDir`. |
| | `--reset` / `reset` | Deletes the data directory before start. The config is unchanged. |
| Database port | `--db-port`, `databasePort`, then `ZYNCBASE_PORT` | Written to `server.port`. `0` lets the OS pick; the launcher reads the bound port from the server's info-level `Listening on` log, so a `logging.level` of `warn` or `error` is raised to `info` for that run. |
| Bind host | `--host`, `host`, then `HOST` | Written to `server.host`; also the app host. Adds LAN origins (below). |
| Localhost origins | Always | `security.allowLocalhost: true`. |
| App origins | Always | The app origins (`origins`, then `ORIGINS`, then `http(s)://localhost:$PORT`, plus LAN origins) are appended to `security.allowedOrigins`. The app's pages open the WebSocket, so every origin the app serves must reach the server. |
| Generated secrets | Always | An unset or empty `${ZYNCBASE_*}` placeholder in `authentication.jwt.secret`, `authentication.ticket.secret`, `authentication.service.secret`, `authentication.google.secret`, or `security.statsToken` gets 32 random bytes, hex-encoded. Placeholders in other fields are never generated. |

Generated secrets reach the server and every `--run` command through the environment, so each process resolves the same placeholders to the same values. They change on every start; set the variables for stable secrets.

## Environment

| Variable | Read by `startZyncBase` as | Default |
| --- | --- | --- |
| `PORT` | App listener port | `8080` |
| `HOST` | Bind host override | Config `server.host` for ZyncBase, `127.0.0.1` for the app |
| `ORIGINS` | App origins, comma-separated | `http(s)://localhost:$PORT` |
| `ZYNCBASE_PORT` | Database port override | Config `server.port` |
| `ZYNCBASE_DATA_DIR` | Data directory override | Config `dataDir` |
| `ZYNCBASE_URL` | External server; nothing is spawned | Unset |
| `ZYNCBASE_SERVER_BIN` | Server executable | See binary resolution |
| `ZYNCBASE_QUIET` | `1` silences the server and the override report | Unset |

`env: false` ignores every variable above except `ZYNCBASE_SERVER_BIN`, and removes `ZYNCBASE_*` variables from the environment placeholders resolve from, so a test does not inherit the developer's `ZYNCBASE_*` secrets. Other variables stay: a `${JWT_SECRET}` or `${HOST}` placeholder in the config still resolves from the shell. The binary variables (`ZYNCBASE_SERVER_BIN`, `ZYNCBASE_BINARY`, `ZYNCBASE_RELEASE_BASE_URL`, `ZYNCBASE_CACHE_DIR`) always apply: ignoring the shell skips its runtime settings, not the choice of binary.

## Test Runtime

`test: true` fills in a throwaway runtime for tests: `env: false`, `quiet: true`, `overrides.databasePort: 0`, and `overrides.ephemeral: true` unless `overrides.dataDir` is set. Options the caller sets win. It rejects `databaseUrl`, and with `env: false` it ignores `ZYNCBASE_URL`, so a test under `zyncbase dev --run` starts its own server. App servers that pass runtime options through to `startZyncBase` accept it unchanged.

## Commands

- Each `--run <command>` is a shell command, started once ZyncBase accepts connections, in its own process group. `--run` repeats; there is no `--` form.
- A command's environment is the launcher's, plus generated secrets, plus `PORT`, `HOST`, `ORIGINS` (with LAN origins), `ZYNCBASE_PORT`, `ZYNCBASE_DATA_DIR`, and `ZYNCBASE_URL`.
- A command that calls `startZyncBase` with the same config sees `ZYNCBASE_URL`, connects to the running server, and resolves the same secrets from the config's placeholders.
- Stopping a command signals its whole process group, even after the shell has exited, so background processes it started stop too. A group that is found gone is never signalled again, because its id may be reused.
- The first command to exit on its own stops the others with SIGINT, then ZyncBase; its exit code becomes the launcher's (1 if a signal killed it). How the others exit does not change it.
- SIGINT or SIGTERM is forwarded to every command group. A command that then exits with a non-zero code sets the launcher's code.
- If ZyncBase exits unexpectedly, the commands are stopped and the code is 1.
- Once the commands are stopping, another SIGINT or SIGTERM sends SIGKILL to every command group, for commands that ignore the first signal.
- The launcher handles SIGINT and SIGTERM until ZyncBase has stopped, so a repeated signal never skips its shutdown or cleanup.
- Without `--run`, the launcher waits for a signal; an unexpected server exit ends it with code 1.

## LAN Testing

- A wildcard host (`0.0.0.0`, `::`) adds `<scheme>://<address>:$PORT` for every non-internal IPv4 interface. A specific non-loopback host adds itself. A loopback host adds nothing. The scheme is `https` when the config has `server.tls`.
- LAN origins join the app origins (`runtime.origins` and `ORIGINS` for commands), so they reach `security.allowedOrigins` with them. `zyncbase dev` prints each as a `LAN:` URL.

## Runtime

- For a spawned server, `startZyncBase` resolves once it accepts TCP connections, within 30 seconds. An external server (`databaseUrl` or `ZYNCBASE_URL`) is not checked.
- A quiet server's stderr is still piped and read for its whole life, so the pipe never fills. When it fails to start, the thrown error carries its last 20 log lines. A binary that fails to spawn fails at once.
- The runtime reports the app `host`, `port`, `origins`; `dataDir`; `databaseHost`, `databasePort`, `databaseUrl`; `jwtSecret`, `serviceSecret`, and `statsToken`; `tls` (the config's `server.tls`, resolved, for an app listener to reuse); `quiet`, for an app that follows it in its own logs; and `config` (the written config).
- `jwtSecret`, `serviceSecret`, and `statsToken` are getters typed `string`. Reading one throws, naming the config file and field, when the config has no such secret or its placeholder is unset in this process. An app that never uses a secret never reads it.
- With `databaseUrl` or `ZYNCBASE_URL`, nothing is spawned and no override applies. Secrets resolve from the process environment; `ephemeral` is rejected.
- `stop()` runs `onStop` callbacks newest first, then sends SIGINT to the server, SIGKILL after 5 seconds, and removes the temporary config and an ephemeral data directory. Every call returns the same shutdown. `stopOnSignals()` stops on SIGINT or SIGTERM and exits 0, or 1 if stopping failed.

## Project Init

Public flags and scaffolded files are defined in [CLI Reference](../../docs/reference/cli.md#project-scaffolding-zyncbase-init). Implementation details:

- Dispatched directly in `src/cli.ts` → `src/init.ts` without resolving or downloading the native server binary.
- Reads the exact lockstep package version from `package.json`, and loads `docs/nav.json` from bundled `docs/` with fallback to the repository root `docs/nav.json` for unbuilt workspace runs.
- During `bun run --filter zyncbase build`, `scripts/copy-docs.ts` copies root `docs/` into `packages/zyncbase/docs/` (gitignored, included in `"files"`).

## Deployment Init

Public flags and scaffolded files are defined in [CLI Reference](../../docs/reference/cli.md#deployment-scaffolding-zyncbase-deploy-init) and the Fly.io runbook lives in [Deploy to Fly.io](../../docs/operations/deploy-fly.md). Implementation details:

- Dispatched directly in `src/cli.ts` → `src/deploy.ts` without resolving or downloading the native server binary.
- Uses Node-only APIs so `dist/cli.js` runs under Node 22+ as well as Bun.
- `DeployTarget` is structured as a narrow union (currently `"fly"`) so additional targets (such as `"railway"`) extend the flag parser and target config builder without changing the single-container `Dockerfile` / `nginx.conf` / `start.ts` core.
- Pins `ghcr.io/mstdokumaci/zyncbase:<version>` (no leading `v`) to match `.github/workflows/release.yml` tags.
- Preflights all output paths before writing so missing `--force` never leaves partial scaffolding.

## Limits

- TLS cannot be optional inside one config: an unset placeholder stays literal, so a `server.tls` block always loads its files. A deployment that toggles TLS keeps a second config; Annex selects `zyncbase-config.tls.json` when `TLS_CERT` is set.
