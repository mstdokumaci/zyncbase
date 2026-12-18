---
title: Backend & Dev API
description: API reference for @zyncbase/backend (tokens, action workers, conflict helpers, HTTP helpers), @zyncbase/backend/yjs, and zyncbase/dev.
---

# Backend & Dev API

This reference covers server-side application helpers in `@zyncbase/backend` and `@zyncbase/backend/yjs`, plus the programmatic launcher in `zyncbase/dev`.

> [!IMPORTANT]
> `@zyncbase/backend` and `zyncbase/dev` are Node 22+ / Bun-only packages. They have no browser entry point and use signing secrets or process control that must never ship in client bundles.

## `@zyncbase/backend`

### Token Helpers

| Export | Signature / Behavior |
|---|---|
| `mintToken(options)` | Signs an HS256 user JWT with `authentication.jwt.secret`. Options: `{ secret, sub, claims?, ttlSeconds?, issuer?, audience? }`. `secret` must be at least 32 bytes; `ttlSeconds` defaults to `3600`. Rejects `sub` starting with `service:` or `anon:`. |
| `mintServiceToken(options)` | Signs a service JWT with `kid: "zyncbase-service"` against `authentication.service.secret`. Options: `{ secret, sub, claims?, ttlSeconds? }`. `sub` must start with `service:`. Claims use `$session` names directly and are projected only if listed in `authentication.session.claims`. |
| `serviceAuth(options)` | Returns an `AuthConfig` (`{ tokenProvider }`) that mints a fresh service token via `mintServiceToken` on every connection and refresh. |

### Action Workers

Only service sessions may register handlers, so every worker connects with `serviceAuth`.

| Export | Behavior |
|---|---|
| `createActionWorker(options)` | Creates and connects a single-namespace client (`ClientOptions`), keeping reconnect retries active until connected unless `maxReconnectAttempts` is bounded. Returns `ActionWorker` (`{ client, register(handlers), stop() }`). `register` sends one `ActionRegister` for the whole map and disconnects if the server rejects it. `stop()` drains (stops new forwards and waits up to 10 s for in-flight handlers), then disconnects; handlers still running after the timeout are not cancelled, but can no longer reply. |
| `registerActionHandlers(client, handlers, options?)` | Registers an `ActionWorkerHandlers` map onto an existing connected client with one `client.actions.handleAll(handlers, options)` call, without taking over its connection lifecycle. `options.pattern` registers for a namespace pattern. |
| `createActionDispatcher(options)` | Serves every namespace that matches a pattern from one service connection. Registers `actions` for `pattern`, calls `start(namespace)` the first time a namespace is called, and routes each call to that entry's handler. Options and handle are listed below. |
| `createActionWorkerPool(options)` | Lazy per-key worker pool (`{ acquire(key), sweep(), stop(), size }`). Options: `{ start, maxWorkers?, idleMs?, sweepIntervalMs?, canEvict?, onError? }`. Defaults: `maxWorkers = Infinity`, `idleMs = 600_000` (10 min), `sweepIntervalMs = 60_000` (set `0` to sweep manually). A worker that exposes a `closed` promise is dropped and stopped when it settles; the next `acquire` starts a new one. |
| `ActionError` | Re-exported from `@zyncbase/client`; throw `new ActionError(code, message)` inside a handler to surface a typed `ActionExecutionError` to the caller. |

#### `createActionDispatcher(options)`

| Option | Default | Purpose |
|---|---|---|
| `client` | required | Connected service-session client. `storeNamespace: null` is enough; the dispatcher never disconnects it. |
| `pattern` | required | Namespace pattern to serve, such as `room:*` or `tenant:{id}`. |
| `actions` | required | Action names registered for the pattern. |
| `start(namespace)` | required | Returns `{ client, handlers, stop? }` for one namespace. The namespace comes from the caller, so validate it first. A throw fails the call with `NO_ACTION_WORKER` and is passed to `onError`. |
| `maxWorkers` | `Infinity` | Maximum namespaces served at once. A call beyond it fails with `NO_ACTION_WORKER`. |
| `idleMs` | `600_000` | Time without calls before an entry may be stopped. |
| `sweepIntervalMs` | `60_000` | Sweep interval; `0` sweeps only through `sweep()`. |
| `canEvict(namespace, entry)` | `true` | Checked for an idle entry with no call in flight. |
| `onError(error, namespace)` | unset | Receives errors from starting, evicting, and stopping entries, and calls rejected at `maxWorkers`. |

The handle is `{ readonly size, sweep(), stop() }`. `stop()` drains the dispatcher's client, waits up to 10 seconds for in-flight calls, then stops every entry (its `stop`, then `client.disconnect()`). The timeout does not cancel handlers: one still running keeps going, but its entry client is already disconnected, so its store and presence calls fail. An entry whose client stops reconnecting is dropped and started again on the next call. A call whose entry has no handler for the action fails with `NO_ACTION_WORKER`.

### Environment Helpers

| Export | Behavior |
|---|---|
| `databaseUrlFromEnv()` | Returns `ZYNCBASE_URL`; throws when it is unset. |
| `serviceAuthFromEnv(sub, claims?)` | `serviceAuth` with the secret from `ZYNCBASE_SERVICE_SECRET`; throws when it is unset. |

See [Action Workers Guide](../guides/action-workers.md) and [Actions API](./actions.md) for handler semantics and registration lifecycle.

### Conflict & Idempotency Helpers

| Export | Behavior |
|---|---|
| `retryOnConflict(attempt, options?)` | Retries an async read-decide-write step when a guarded write fails with `PRECONDITION_FAILED`. Options: `{ attempts = 4, retryIf = isConflict }`. |
| `isConflict(error)` | Returns `true` when `error` is a `ZyncBaseError` with code `PRECONDITION_FAILED` (also exported from `@zyncbase/client`). |
| `isUniqueViolation(error)` | Returns `true` when `error` is a `ZyncBaseError` with code `UNIQUE_CONSTRAINT_VIOLATED` (also exported from `@zyncbase/client`). |

### App Server URL & Origin Helpers

These helpers accept plain runtime values or Fetch API `Request` objects (for `Bun.serve` and Fetch handlers; convert `node:http` `IncomingMessage` to a `Request` first):

| Export | Behavior |
|---|---|
| `appUrl(host, port, secure, origins?)` | Returns the browser-facing HTTP(S) origin, preferring a matching entry in `origins` and normalizing wildcard/loopback binds (`0.0.0.0`, `::`, `127.0.0.1`, `::1`) to `localhost`. |
| `databaseUrlFor(req, databasePort, options?)` | Derives the browser-facing `ws(s)://.../ws` URL from `X-Forwarded-Host` / `Host`. Options: `{ secure?, path? }`. |
| `isAllowedOrigin(req, origins)` | Case-insensitively checks the `Origin` header against `origins`. Allows requests with no `Origin` header (non-browser clients). |

## `@zyncbase/backend/yjs`

Requires `yjs` as an optional peer dependency (`^13.6.0`). The package root does not require `yjs`.

### `startYjsCompactor(client, options?)`

Starts a background worker that folds `yjs_updates` rows into `yjs_snapshots` using `compaction_version` compare-and-swap on `yjs_documents`.

Give the compactor a dedicated service client when `namespaces` is supplied, because it switches `client`'s store namespace between passes.

| Option | Default | Purpose |
|---|---|---|
| `collections` | `{ documents: "yjs_documents", snapshots: "yjs_snapshots", updates: "yjs_updates" }` | Override collection names when mapped in `schema.json`. |
| `namespaces` | current client store namespace | Static `string[]` or async callback returning active namespaces to compact. |
| `intervalMs` | `30_000` | Delay between completed compaction passes. |
| `updateRetentionMs` | `86_400_000` (24h) | Delete covered update rows older than this duration. |
| `snapshotRetentionMs` | `3_600_000` (1h) | Retain superseded snapshot generations for this duration. |
| `cleanupIntervalMs` | `600_000` (10m) | Delay between bounded cleanup sweeps. |
| `chunkSize` | `32_768` (32 KiB) | Maximum snapshot payload bytes per row. |
| `pageSize` | `64` | Query page size while scanning updates. |
| `maxUpdatesPerPass` | `5_000` | Maximum update rows scanned per namespace pass. |
| `maxDocumentsPerPass` | `100` | Maximum documents compacted per namespace pass. |
| `maxCleanupDocumentsPerPass` | `50` | Maximum document headers cleaned per namespace pass. |
| `onError` | unset | Callback `(error, { namespace, documentId?, phase })` where `phase` is `"pass" \| "namespace" \| "scan" \| "compact" \| "cleanup"`. |
| `onCompacted` | unset | Callback `({ namespace, documentId, updates, bytes })` fired after a snapshot commits. |

Returns `YjsCompactorHandle`: `{ readonly running: boolean; stop(): Promise<void> }`.

See [Yjs Collaboration Guide](../guides/yjs-collaboration.md) for the full client, React, awareness, and compactor setup.

## `zyncbase/dev`

Programmatic dev runtime from the `zyncbase` package (runs on Bun 1.3.13+ or Node 22+). When `ZYNCBASE_URL` is set in the environment (such as inside `zyncbase dev --run` child processes), `startZyncBase` attaches to that running server instead of spawning a second instance.

```ts
import { startZyncBase } from "zyncbase/dev";

const runtime = await startZyncBase({ config: "./zyncbase-config.json" });
runtime.onStop(() => workers.stop());
runtime.stopOnSignals();
```

### `startZyncBase(options)`

| Option | Purpose |
|---|---|
| `config` | Required path to `zyncbase-config.json`. Relative paths inside it resolve against its directory. |
| `overrides` | `{ dataDir?, ephemeral?, reset?, databasePort?, host? }`. |
| `port` | Application HTTP listener port (not started by ZyncBase; informs printed URLs/origins). |
| `origins` | Browser origins allowed by the app and ZyncBase; defaults to `ORIGINS`. |
| `databaseUrl` | Connect to an already-running ZyncBase URL instead of spawning a child process. |
| `env` | Set `false` to ignore `PORT`, `HOST`, `ORIGINS`, and `ZYNCBASE_*` from the shell (binary lookup variables still apply). |
| `serverBin` | Explicit server executable path. |
| `quiet` | Silence server logs and override reports (startup errors still include last log lines). |
| `test` | Preset for test runners: fills in `env: false`, `quiet: true`, `overrides.databasePort: 0`, and `overrides.ephemeral: true` (unless `overrides.dataDir` is set). Rejects `databaseUrl`. |

### `ZyncBaseRuntime` Handle

| Member | Description |
|---|---|
| `host`, `port`, `origins` | Resolved app bind host, port, and allowed browser origins. |
| `dataDir` | Resolved server data directory. |
| `databaseHost`, `databasePort`, `databaseUrl` | Resolved ZyncBase bind host, port, and `ws(s)://` URL. |
| `jwtSecret`, `serviceSecret` | Resolved secrets from config placeholders (reading an unconfigured/unset secret throws). |
| `tls` | Resolved `{ certFile, keyFile }` from `server.tls`, or `undefined`. |
| `quiet`, `config`, `external`, `exited` | Quiet flag, effective config snapshot, whether attached to an external URL, and child exit code promise. |
| `onStop(callback)` | Register cleanup callback executed newest-first during `stop()` before stopping the database. |
| `stop()` | Idempotently run `onStop` callbacks and stop the database (concurrent callers await the same shutdown). |
| `stopOnSignals()` | Register `SIGINT`/`SIGTERM` cleanup handler that stops all active runtimes before exiting. |

For automated test suites, prefer `@zyncbase/testing` ([Testing API](./testing.md)), which wraps `startZyncBase({ test: true })` with client tracking and snapshot waiters.
