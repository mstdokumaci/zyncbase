---
title: Testing API
description: API reference for @zyncbase/testing ephemeral test runtimes, tracked clients, auth helpers, snapshot waiters, and WebSocket fault injection.
---

# Testing API (`@zyncbase/testing`)

`@zyncbase/testing` provides an ephemeral ZyncBase runtime, tracked client connections, token minting helpers, awaitable live-query/presence waiters, and WebSocket fault-injection utilities for integration tests.

Requires Bun or Node 22+ (a global `WebSocket` is required). Peer dependencies are `zyncbase`, `@zyncbase/client`, and `@zyncbase/backend` at the same version.

See [Testing Applications Guide](../guides/testing.md) for complete recipes (authorization matrices, presence, action workers, reconnect drills, React hooks, and Yjs).

## `createTestRuntime(options)`

Starts an ephemeral ZyncBase server on a free port with isolated environment variables and quiet logs (unless startup fails).

```ts
const rt = await createTestRuntime({
  config: "./zyncbase-config.json",
});
```

Supports explicit resource management (`await using rt = await createTestRuntime(...)`) via `[Symbol.asyncDispose]()`. Runtimes can share a process; SIGINT or SIGTERM stops every running one before the process exits.

| Option | Purpose |
|---|---|
| `config` | Required path to `zyncbase-config.json`. Relative paths inside it resolve against its directory. |
| `overrides` | Passed to `zyncbase/dev` (`dataDir`, `reset`, `host`). Passing `overrides.dataDir` disables the ephemeral directory so data survives `stop()`. `databasePort` is always `0`. |
| `serverBin` | Explicit server binary path. Defaults to `ZYNCBASE_SERVER_BIN`, `ZYNCBASE_BINARY`, `zig-out/bin/zyncbase`, then the release binary for the installed `zyncbase` version. |

### `TestRuntime` Members

| Member | Purpose |
|---|---|
| `url` | WebSocket URL (`ws://127.0.0.1:<port>`) of the test server. |
| `databasePort`, `dataDir` | Bound port and active data directory. |
| `jwtSecret`, `serviceSecret`, `statsToken` | Resolved secrets for this runtime instance. |
| `connect(options)` | Create, connect, and track a `ZyncBaseClient<S, A, P>`. Options match `ClientOptions` without `url` (`auth` is required). Tracked clients are disconnected before the server stops. |
| `userAuth({ sub, claims?, ttlSeconds? })` | Mint a user `AuthConfig` signed with `rt.jwtSecret`. |
| `serviceAuth({ sub, claims?, ttlSeconds? })` | Mint a service `AuthConfig` signed with `rt.serviceSecret` (`sub` must start with `service:`). |
| `anonymousAuth()` | Return `{ anonymous: true }` for configs with anonymous auth enabled. |
| `uniqueNamespace(prefix)` | Return `prefix:<uuid>` for isolated parallel tests. |
| `onStop(callback)` | Register cleanup callback executed before tracked clients disconnect and the server stops. |
| `stop()` | Idempotently run `onStop` callbacks, disconnect tracked clients, and stop the server. |

## Waiters & Assertions

| Export | Default Timeout | Purpose |
|---|---|---|
| `subscribeRows(client, collection, query?, wait?)` | `10_000` ms | Subscribes to a collection and resolves with `RowsHandle` (`{ rows, next(predicate?, { timeoutMs }?), unsubscribe() }`) once the initial rows arrived. `unsubscribe()` returns `void`: it detaches synchronously and rejects pending `next()` calls. Passing `{ timeoutMs }` as the 4th argument sets the default for `next()` calls. |
| `nextPresence(client, predicate?, options?)` | `10_000` ms | Resolves with the current or next presence snapshot matching `predicate`. Takes `{ timeoutMs }`. |
| `once(client, event, options?)` | `10_000` ms | Resolves with the argument tuple of the next matching `ClientEvents` event. Takes `{ timeoutMs }`. |
| `eventually(label, check, timeoutMs?)` | `10_000` ms | Polls `check()` every `50` ms until truthy or `timeoutMs` expires (note: `timeoutMs` is a number, not an options object). |

## Network, Environment & Diagnostics

| Export | Purpose |
|---|---|
| `freePort()` | Reserve and release an available localhost TCP port for an application HTTP listener. |
| `waitForHttp(url, options?)` | Poll a URL until it returns a 2xx response. Defaults: `timeoutMs = 30_000`, `intervalMs = 100`. Also accepts `label`. |
| `recordWebSockets()` | Intercept global `WebSocket` constructions and return `{ sockets, restore() }` for inspecting or dropping transports. |
| `dropSockets(recorder)` | Close every socket captured by `recordWebSockets()` to simulate connection drops. |
| `decodeJwt(token)` | Decode JWT header/payload claims without verifying signatures (diagnostics only). |
| `isolatedRuntimeEnv(overrides)` | Build a child-process env stripped of runtime overrides (`ZYNCBASE_URL`, secrets, quiet flag, binary overrides, TLS, `ORIGINS`, `HOST`) with explicit `overrides` winning. |
