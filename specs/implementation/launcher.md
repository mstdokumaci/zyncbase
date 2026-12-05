# Launcher

The `zyncbase` npm package installs and runs the server binary, and runs a local server from the app's config file for development and tests.

| File | Role |
| --- | --- |
| `packages/zyncbase/bin/zyncbase.js` | Command entry: binary resolution, download and checksum check, `zyncbase dev` dispatch. |
| `packages/zyncbase/lib/resolve.js` | Platform to release-asset mapping and the cache directory. |
| `packages/zyncbase/lib/dev.js` | `zyncbase dev` (`runDevCli`) and `startZyncBase`. |
| `packages/zyncbase/lib/dev.d.ts` | Public types for `zyncbase/dev`. |

## Binary Resolution

- `zyncbase <args>` runs `ZYNCBASE_BINARY` if set, otherwise the cached release for the package version, downloading and verifying it against `checksums.json` on first run. SIGINT and SIGTERM are forwarded; SIGHUP becomes SIGTERM.
- `zyncbase dev` uses `ZYNCBASE_SERVER_BIN` or `ZYNCBASE_BINARY`, then `zig-out/bin/zyncbase` in the working directory, then the release binary.

## The Config File

`zyncbase dev --config <file>` and `startZyncBase({ config })` run the same `zyncbase-config.json` that production runs with `zyncbase --config`. No launcher option builds config in code.

- The launcher parses the file as JSON, applies the dev overrides below, writes the result to a private temporary file (mode `0600`), and starts the server with `--config <temp file>`. The temporary file is removed on stop.
- The server runs with its working directory set to the config file's directory. Relative paths (`schema`, `authorization`, `dataDir`, `migrations.dir`, `server.tls`) therefore resolve against that directory, including paths a placeholder produces. Production gets the same result by running the server from the config's directory.
- `${NAME}` placeholders stay unresolved in the written file. The server substitutes them from its environment ([configuration](../api-design/configuration.md#environment-variables)). The launcher mirrors the substitution only to report values: `dataDir`, `tls`, the bind host, and the JWT and service secrets.

## Dev Overrides

These are the only changes the launcher makes. Each applied override is printed to stderr at startup unless `quiet`; generated secrets are printed by name, never by value.

| Override | Source | Effect |
| --- | --- | --- |
| Data directory | `--ephemeral` / `ephemeral` | A new temporary directory, written to `dataDir` and deleted on stop. |
| | `dataDir`, then `ZYNCBASE_DATA_DIR` | Resolved against the caller's working directory and written to `dataDir`. |
| | `--reset` / `reset` | Deletes the data directory before start. The config is unchanged. |
| Database port | `--db-port`, `databasePort`, then `ZYNCBASE_PORT` | Written to `server.port`. `0` lets the OS pick; the launcher reads the bound port from the server's `Listening on` log. |
| Bind host | `--host`, `host`, then `HOST` | Written to `server.host`; also the app host. Adds LAN origins (below). |
| Localhost origins | Always | `security.allowLocalhost: true`. |
| App origins | Always | The app origins (`origins`, then `ORIGINS`, then `http(s)://localhost:$PORT`, plus LAN origins) are appended to `security.allowedOrigins`. The app's pages open the WebSocket, so every origin the app serves must reach the server. |
| Generated secrets | Always | An unset or empty `${ZYNCBASE_*}` placeholder in `authentication.jwt.secret`, `authentication.ticket.secret`, or `authentication.service.secret` gets 32 random bytes, hex-encoded. Placeholders in other fields are never generated. |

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

`env: false` ignores every variable above and removes `ZYNCBASE_*` from the server's environment, so a test does not inherit the developer's secrets.

## Commands

- Each `--run <command>` is a shell command, started once ZyncBase accepts connections, in its own process group. `--run` repeats; there is no `--` form.
- A command's environment is the launcher's, plus generated secrets, plus `PORT`, `HOST`, `ORIGINS` (with LAN origins), `ZYNCBASE_PORT`, `ZYNCBASE_DATA_DIR`, and `ZYNCBASE_URL`.
- A command that calls `startZyncBase` with the same config sees `ZYNCBASE_URL`, connects to the running server, and resolves the same secrets from the config's placeholders.
- The first command to exit on its own stops the others and ZyncBase; its exit code becomes the launcher's (1 if a signal killed it).
- SIGINT or SIGTERM is forwarded once to every command group. A command that then exits with a non-zero code sets the launcher's code.
- If ZyncBase exits unexpectedly, the commands are stopped and the code is 1.
- Without `--run`, the launcher waits for a signal; an unexpected server exit ends it with code 1.

## LAN Testing

- A wildcard host (`0.0.0.0`, `::`) adds `<scheme>://<address>:$PORT` for every non-internal IPv4 interface. A specific non-loopback host adds itself. A loopback host adds nothing. The scheme is `https` when the config has `server.tls`.
- LAN origins join the app origins (`runtime.origins` and `ORIGINS` for commands), so they reach `security.allowedOrigins` with them. `zyncbase dev` prints each as a `LAN:` URL.

## Runtime

- `startZyncBase` resolves once the server accepts TCP connections, within 30 seconds.
- The runtime reports the app `host`, `port`, `origins`; `dataDir`; `databaseHost`, `databasePort`, `databaseUrl`; `jwtSecret` and `serviceSecret` (undefined when the config has none or a placeholder is unresolved); `tls` (the config's `server.tls`, resolved, for an app listener to reuse); and `config` (the written config, placeholders unresolved).
- With `databaseUrl` or `ZYNCBASE_URL`, nothing is spawned and no override applies. Secrets resolve from the process environment; `ephemeral` is rejected.
- `stop()` runs `onStop` callbacks newest first, then sends SIGINT to the server, SIGKILL after 5 seconds, and removes the temporary config and an ephemeral data directory. Every call returns the same shutdown. `stopOnSignals()` stops on SIGINT or SIGTERM and exits 0, or 1 if stopping failed.

## Limits

- TLS cannot be optional inside one config: an unset placeholder stays literal, so a `server.tls` block always loads its files. A deployment that toggles TLS keeps a second config; Cordon Off selects `zyncbase-config.tls.json` when `TLS_CERT` is set.
- Server subcommands (`migrate`, `backup`, `restore`, `reset`) resolve relative paths from their own working directory. Run them from the config's directory to match the launcher.
