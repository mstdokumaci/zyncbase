---
title: Local Development
description: Run your app, workers, schema codegen, and ZyncBase together using zyncbase dev or programmatic zyncbase/dev.
---

# Local Development

`zyncbase dev` lets you run the exact same `zyncbase-config.json` in development as in production, without maintaining a separate local config file.

## One-Command Stack Supervision

Pass `--watch` and one or more `--run` commands to start ZyncBase, wait until it is ready, run your backend/worker/frontend processes, and stop everything cleanly when any command exits or you press `Ctrl+C`:

```sh
bunx zyncbase dev \
  --config zyncbase-config.json \
  --watch \
  --run "bun --watch server.ts" \
  --run "bunx zyncbase-generate --schema schema.json --out src/zyncbase-schema.ts --react src/zyncbase-bindings.ts --watch" \
  --run "bunx vite"
```

### What `zyncbase dev` Does (and Does Not) Change

The launcher prints every temporary override it applies at startup:

- Sets `security.allowLocalhost: true` and adds app origins (`ORIGINS` or `http://localhost:$PORT`, plus LAN origins if `--host 0.0.0.0` is passed) to `security.allowedOrigins`.
- Generates random 32-byte development values for any unset `${ZYNCBASE_*}` placeholders in secret fields (such as `${ZYNCBASE_JWT_SECRET}` or `${ZYNCBASE_SERVICE_SECRET}`), and passes those values plus `ZYNCBASE_URL` to every `--run` child process.
- Optionally overrides `dataDir` (`--ephemeral` for a throwaway temp dir deleted on exit, or `--reset` to wipe once before first start) and `server.port` (`--db-port 0` picks a free port).

With `--watch`, ZyncBase watches `zyncbase-config.json`, `schema.json`, `authorization.json`, `migrations`, and `server.tls` files (never `dataDir`). `--run` processes stay running across server restarts and the database port stays pinned. If a schema edit requires a migration while watching, the launcher tells you how to either reset throwaway dev data (`--reset`) or generate a migration (`zyncbase migrate new`).

See [CLI Reference → Dev Launcher](../reference/cli.md#dev-launcher-zyncbase-dev) for every flag and environment variable.

## Secrets Without `.env` Drift

Declare secret placeholders with the `ZYNCBASE_` prefix in `zyncbase-config.json`:

```json
{
  "schema": "./schema.json",
  "authorization": "./authorization.json",
  "authentication": {
    "jwt": { "secret": "${ZYNCBASE_JWT_SECRET}" },
    "service": { "secret": "${ZYNCBASE_SERVICE_SECRET}" }
  }
}
```

In development, `zyncbase dev` generates fresh values automatically whenever those variables are unset (or honors fixed values you export in your shell). In production, `zyncbase --config zyncbase-config.json` reads the real environment variables directly from your host or secret manager.

## Embedding ZyncBase in Your App Entrypoint (`zyncbase/dev`)

If your Node/Bun app server prefers starting ZyncBase programmatically in development, import `startZyncBase` from `zyncbase/dev`:

```ts
import { startZyncBase } from "zyncbase/dev";

const runtime = await startZyncBase({ config: "./zyncbase-config.json" });

runtime.onStop(() => workers.stop());
runtime.onStop(
  () =>
    new Promise<void>((resolve) => {
      httpServer.close(() => resolve());
    }),
);
runtime.stopOnSignals();
```

When `ZYNCBASE_URL` is already set in the environment (for example when launched via `zyncbase dev --run`), `startZyncBase` attaches to the running instance instead of spawning a second server and resolves the same secrets from your config placeholders.

See [Backend & Dev API → `zyncbase/dev`](../reference/backend.md#zyncbasedev) for all `startZyncBase` options and runtime properties.

## Testing on LAN Devices

Pass `--host 0.0.0.0` to bind both ZyncBase and `--run` processes to all interfaces and automatically allow LAN origins:

```sh
bunx zyncbase dev --config zyncbase-config.json --host 0.0.0.0 --run "bun run server.ts"
```

## Windows Development

The TypeScript SDKs work natively on Windows, while the ZyncBase server binary targets macOS and Linux. On Windows, run `zyncbase dev` inside **WSL 2** (keeping your project and `dataDir` on the Linux filesystem rather than `/mnt/c`) or run the Docker image and pass `ZYNCBASE_URL=ws://127.0.0.1:3000` to your Windows processes.
