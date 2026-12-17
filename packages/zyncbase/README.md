<h1><img src="https://raw.githubusercontent.com/mstdokumaci/zyncbase/main/assets/brand/lockup-card.svg" alt="ZyncBase - zyncbase" height="72"></h1>

Launcher for the [ZyncBase](https://github.com/mstdokumaci/zyncbase) server.

Full documentation: [docs.zyncbase.dev](https://docs.zyncbase.dev/) ([CLI Reference](https://docs.zyncbase.dev/reference/cli/) · [Local Development](https://docs.zyncbase.dev/getting-started/local-development/) · [Deployment](https://docs.zyncbase.dev/operations/deployment/)).

Downloads the native binary matching this package's version on first run, verifies
its checksum, caches it, and executes it with the arguments you pass. There is no
`postinstall` script and no build step.

Install `zyncbase` (and `@zyncbase/testing`) in `devDependencies`, together with `@zyncbase/client` and `@zyncbase/backend` in `dependencies` — all four packages release at the exact same version. `zyncbase` also bundles the matching version of the developer documentation under `node_modules/zyncbase/docs/`.

```sh
bun add --exact @zyncbase/client @zyncbase/backend
bun add -D --exact zyncbase @zyncbase/testing
bunx zyncbase --config zyncbase-config.json
```

To scaffold a new project directory with `zyncbase-config.json`, bare `schema.json` and `authorization.json`, lockstep dependencies, `.env.example`, `.gitignore`, and a version-locked `AGENTS.md`:

```sh
bunx zyncbase init my-app
```

To try the CLI without a project:

```sh
bunx zyncbase@latest --help
```

## Project scaffolding (`zyncbase init`)

```sh
zyncbase init [dir] [--react | --solid] [--force]
```

- `[dir]` defaults to `.` and fails if the target directory already exists and is non-empty unless `--force` is passed.
- `--react` adds `--react src/zyncbase-bindings.ts` to the generated `types` and `types:check` scripts.
- `--solid` adds `--solid src/zyncbase-bindings.ts` to the generated `types` and `types:check` scripts.
- Generates `package.json` with `zyncbase` + `@zyncbase/testing` in `devDependencies` and `@zyncbase/client` + `@zyncbase/backend` in `dependencies`, pinned to the exact package version.
- Generates `.env.example` and `.gitignore` (note: `zyncbase dev` auto-generates unset `${ZYNCBASE_*}` secrets without needing a `.env` file, while the server binary itself reads only the process environment).
- Generates `AGENTS.md` pointing primarily to `node_modules/zyncbase/docs/` so AI coding agents always read docs matching the installed version.

## Development command

`zyncbase dev` runs your `zyncbase-config.json`, the same file production runs
with `zyncbase --config`, waits for readiness, starts your commands, and stops
everything on exit:

```sh
zyncbase dev --config zyncbase-config.json --run "bun run server.ts" --run "bun run worker.ts"
```

| Flag | Purpose |
| --- | --- |
| `--config <file>` | Config to run. Relative paths inside it resolve against its directory. |
| `--reset` | Delete the config's data directory first. |
| `--ephemeral` | Use a temporary data directory, deleted on exit. |
| `--db-port <port>` | Override `server.port`; `0` picks a free port. |
| `--host <host>` | Bind address for ZyncBase and the app. `0.0.0.0` adds LAN origins and prints the LAN URL. |
| `--run <command>` | Shell command started once ZyncBase is ready. Repeat it for an app, a worker, a static server. The first command to exit stops the rest. |
| `--watch` | Restart ZyncBase when its config, schema, authorization, migrations, or TLS files change. `--run` commands stay up across restarts, and the database port is pinned. |

With `--watch`, the config file, schema file, authorization file, migrations
directory, and TLS files are watched; the data directory deliberately is not.
If a restart fails because the stored schema no longer matches, the launcher
prints both ways out: `zyncbase dev --reset ...` for a playground, or
`zyncbase migrate new` to keep the data. `--reset` and `--ephemeral` apply once
per session, not on every restart.

The launcher changes only these things in the config, and prints each one at
startup: the data directory (`--ephemeral`, `--reset`), the port and host,
`security.allowLocalhost: true`, the app origins added to
`security.allowedOrigins`, and a random value for every unset
`${ZYNCBASE_*}` placeholder in a secret field. Placeholders stay in the file
for the server to resolve; the generated values reach the server and every
`--run` command through the environment:

```json
{
  "schema": "./schema.json",
  "authentication": {
    "jwt": { "secret": "${ZYNCBASE_JWT_SECRET}" },
    "service": { "secret": "${ZYNCBASE_SERVICE_SECRET}" }
  }
}
```

In production, set those variables and run `zyncbase --config
zyncbase-config.json`. The server resolves relative paths against the
config's directory too, so the file means the same from anywhere.

An app can also start ZyncBase itself through `zyncbase/dev`. When
`ZYNCBASE_URL` is set, as it is for `--run` commands, `startZyncBase`
connects to that server instead of spawning another one, and reads the same
secrets from the config's placeholders.

```ts
import { startZyncBase } from "zyncbase/dev";

const runtime = await startZyncBase({ config: "./zyncbase-config.json" });

// Stopped newest first, then the database. Return a promise when the
// resource closes asynchronously; shutdown awaits it.
runtime.onStop(() => workers.stop());
runtime.onStop(
  () =>
    new Promise((resolve) => {
      httpServer.close(() => resolve());
    }),
);
// Ctrl+C runs the same stop() and exits 0, or 1 if stopping failed.
runtime.stopOnSignals();
```

Every `runtime.stop()` call returns the same shutdown, so a second signal or a
second caller waits for the first instead of exiting while the database is
still stopping.

For tests, ask for a throwaway runtime and connect as any user you need:

```ts
import { afterAll } from "bun:test";
import { mintToken } from "@zyncbase/backend";
import { createClient } from "@zyncbase/client";
import { startZyncBase } from "zyncbase/dev";

// A free port, a temporary data dir deleted on stop(), no PORT, HOST,
// ORIGINS or ZYNCBASE_* from your shell, and no log unless startup fails.
const db = await startZyncBase({ config: "./zyncbase-config.json", test: true });
afterAll(() => db.stop());

function clientAs(sub: string, claims?: Record<string, unknown>) {
  const client = createClient({
    url: db.databaseUrl,
    auth: { token: mintToken({ secret: db.jwtSecret, sub, claims }) },
  });
  db.onStop(() => client.disconnect()); // before the database stops
  return client;
}
```

`test: true` only fills in options you leave unset. The server binary comes
from `ZYNCBASE_SERVER_BIN` or `ZYNCBASE_BINARY` when set, otherwise the release
binary for this package version, so a plain `bun test` needs nothing on
`PATH`. [Quorum's `authorization.test.ts`](https://github.com/mstdokumaci/zyncbase/blob/main/examples/quorum/authorization.test.ts)
tests a full set of authorization rules this way.

`startZyncBase` returns `host`, `port`, `origins`, `dataDir`, `databaseHost`,
`databasePort`, `databaseUrl`, `jwtSecret`, `serviceSecret`, `tls`, `quiet`,
`config`, `external`, `exited`, `onStop`, `stop`, and `stopOnSignals`. `jwtSecret` and
`serviceSecret` are strings: the config's secrets with placeholders resolved.
Reading one throws when the config has no such secret or its placeholder is
unset in this process, so an app that mints no tokens needs neither.
`jwtSecret` signs development user tokens with `mintToken`, and
`serviceSecret` signs tokens for your own backend processes with
`serviceAuth` from `@zyncbase/backend`. `tls` is the config's
`server.tls`, for an app listener that reuses the certificate.

### Development environment

| Variable | Default | Purpose |
| --- | --- | --- |
| `PORT` | `8080` | App HTTP listener, passed to `--run` commands. |
| `HOST` | config `server.host` | Bind address override for ZyncBase and the app (app default `127.0.0.1`). |
| `ORIGINS` | `http://localhost:$PORT` | The app's browser origins, comma-separated; added to the config's `allowedOrigins`. |
| `ZYNCBASE_PORT` | config `server.port` | ZyncBase port override. `0` picks a free port. |
| `ZYNCBASE_DATA_DIR` | config `dataDir` | Data directory override. |
| `ZYNCBASE_SERVER_BIN` | `ZYNCBASE_BINARY`, `zig-out/bin/zyncbase`, then the release binary | ZyncBase executable. Read even with `env: false`. |
| `ZYNCBASE_URL` | unset | Connect to an external ZyncBase instead of spawning one. |
| `ZYNCBASE_QUIET` | unset | `1` silences the server and the override report. |
| `ZYNCBASE_*` secrets | random per start | Values for the config's `${ZYNCBASE_*}` secret placeholders; set them for stable secrets. |

For LAN access, bind to every interface. The LAN origins join the app's
origins, and with them the config's `allowedOrigins`:

```sh
zyncbase dev --config zyncbase-config.json --host 0.0.0.0 --run "bun run server.ts"
```

See the [CLI Reference](https://docs.zyncbase.dev/reference/cli/) and [Local Development Guide](https://docs.zyncbase.dev/getting-started/local-development/)
for the full contract.

## Environment

| Variable | Purpose |
| --- | --- |
| `ZYNCBASE_BINARY` | Run this binary instead of downloading one (CI, Docker, air-gapped). |
| `ZYNCBASE_CACHE_DIR` | Cache root; defaults to `~/Library/Caches/zyncbase` on macOS and `$XDG_CACHE_HOME/zyncbase` (or `~/.cache/zyncbase`) on Linux. |
| `ZYNCBASE_RELEASE_BASE_URL` | Override the release asset directory, for testing or mirrors. |

Supported: macOS (arm64, x64) and Linux (arm64, x64 — glibc 2.28+; Alpine/musl is not supported). On Windows, run inside **WSL 2** (keeping your project and `dataDir` on the Linux filesystem rather than `/mnt/c`) or run the Docker image (`ghcr.io/mstdokumaci/zyncbase`) and point `ZYNCBASE_URL` at it; the TypeScript SDKs work natively on Windows. The release archives are
unpacked with the system `unzip` (macOS) or `tar` (Linux).

Runs on Bun 1.3.13+ or Node 22+. The `zyncbase` command uses Bun when it is on
`PATH`, otherwise Node. `zyncbase/dev` loads the TypeScript source under Bun and
the compiled build under Node.

## License

This launcher and the ZyncBase server binary it downloads are licensed under the
[Functional Source License, Version 1.1, ALv2 Future License](https://fsl.software/)
(FSL-1.1-ALv2). See [LICENSE](LICENSE).
