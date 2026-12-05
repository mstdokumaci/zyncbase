<h1><img src="https://raw.githubusercontent.com/mstdokumaci/zyncbase/main/assets/brand/lockup-card.svg" alt="ZyncBase - zyncbase" height="72"></h1>

Launcher for the [ZyncBase](https://github.com/mstdokumaci/zyncbase) server.

Downloads the native binary matching this package's version on first run, verifies
its checksum, caches it, and executes it with the arguments you pass. There is no
`postinstall` script and no build step.

Install it in the project that runs the server, together with `@zyncbase/client`;
both are released at the same version:

```sh
bun add --exact zyncbase @zyncbase/client
bun add --exact @zyncbase/backend   # workers/backends only
bunx zyncbase --config zyncbase-config.json
```

To try it without a project:

```sh
bunx zyncbase@latest --help
```

## Development command

`zyncbase dev` starts a local ZyncBase, waits for readiness, injects the
environment below into an app command, and stops both on exit:

```sh
zyncbase dev --schema ./schema.json --authorization ./authorization.json -- bun run server.ts
```

The app command can also start ZyncBase itself through `zyncbase/dev`; if
`ZYNCBASE_URL` is set, `startZyncBase` connects to that server instead of
spawning another one.

```ts
import { startZyncBase } from "zyncbase/dev";

const runtime = await startZyncBase({
	name: "my-app",
	schema: "./schema.json",
	authorization: "./authorization.json",
});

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

For tests, ask for a throwaway runtime:

```ts
const runtime = await startZyncBase({
	schema: "./schema.json",
	databasePort: 0,  // the server picks a free port; read runtime.databasePort
	ephemeral: true,  // temporary data dir, deleted on stop()
	env: false,       // ignore PORT, ZYNCBASE_*, TLS_* from the shell
});
```

`startZyncBase` returns `host`, `port`, `origins`, `dataDir`, `databaseHost`,
`databasePort`, `databaseUrl`, `jwtSecret`, `serviceSecret`, `tls`, `config`,
`external`, `exited`, `onStop`, `stop`, and `stopOnSignals`. `jwtSecret` signs development user tokens with
`mintToken`; `serviceSecret` signs tokens for your own backend processes with
`serviceAuth` from `@zyncbase/backend`.

The generated secrets are only valid for a server that `startZyncBase` spawns.
When `ZYNCBASE_URL` is set, pass the external server's secrets through
`ZYNCBASE_JWT_SECRET` and `ZYNCBASE_SERVICE_SECRET` (or the matching options)
before minting tokens; otherwise the returned random values will not be
accepted.

### Development environment

| Variable | Default | Purpose |
| --- | --- | --- |
| `PORT` | `8080` | App HTTP listener injected into the app command. |
| `HOST` | `127.0.0.1` | Bind address for the app and ZyncBase. |
| `ORIGINS` | `http://localhost:$PORT` | Exact browser origins, comma-separated. |
| `ZYNCBASE_PORT` | `3001` | ZyncBase listener. `0` picks a free port. |
| `ZYNCBASE_HOST` | `$HOST` | ZyncBase bind address. |
| `ZYNCBASE_DATA_DIR` | `data/<name>` | Persistent ZyncBase data. |
| `ZYNCBASE_SERVER_BIN` | `zig-out/bin/zyncbase` or `zyncbase` in `PATH` | ZyncBase executable. |
| `ZYNCBASE_JWT_SECRET` | random per start | Stable JWT signing secret when set. At least 32 bytes. |
| `ZYNCBASE_SERVICE_SECRET` | random per start | Stable service token secret when set. At least 32 bytes. |
| `ZYNCBASE_URL` | unset | Connect to an external ZyncBase instead of spawning one. |
| `ZYNCBASE_QUIET` | unset | `1` silences the child process. |
| `TLS_CERT`, `TLS_KEY` | unset | Enable TLS for both listeners. Set both. |

For LAN access, bind both listeners:

```sh
HOST=0.0.0.0 ORIGINS="http://localhost:8080,http://192.168.1.20:8080" zyncbase dev --schema ./schema.json -- bun run server.ts
```

## Environment

| Variable | Purpose |
| --- | --- |
| `ZYNCBASE_BINARY` | Run this binary instead of downloading one (CI, Docker, air-gapped). |
| `ZYNCBASE_CACHE_DIR` | Cache root; defaults to `~/Library/Caches/zyncbase` on macOS and `$XDG_CACHE_HOME/zyncbase` (or `~/.cache/zyncbase`) on Linux. |
| `ZYNCBASE_RELEASE_BASE_URL` | Override the release asset directory, for testing or mirrors. |

Supported: macOS (arm64, x64) and Linux (arm64, x64). The release archives are
unpacked with the system `unzip` (macOS) or `tar` (Linux).

## License

This launcher and the ZyncBase server binary it downloads are licensed under the
[Functional Source License, Version 1.1, ALv2 Future License](https://fsl.software/)
(FSL-1.1-ALv2). See [LICENSE](LICENSE).
