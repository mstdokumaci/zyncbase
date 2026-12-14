# @zyncbase/testing

Test helpers for ZyncBase apps: an ephemeral server, connected clients, auth
helpers, and awaitable snapshots.

Full documentation: [docs.zyncbase.dev](https://docs.zyncbase.dev/) ([Testing Guide](https://docs.zyncbase.dev/guides/testing/) · [Testing API Reference](https://docs.zyncbase.dev/reference/testing/)).

```sh
bun add -d --exact @zyncbase/testing
```

Requires Bun or Node 22+ (the SDK needs a global `WebSocket`). The package's
own peer dependencies are `zyncbase`, `@zyncbase/client`, and
`@zyncbase/backend`.

## Quick start

```ts
import { afterAll, expect, test } from "bun:test";
import { createTestRuntime, subscribeRows } from "@zyncbase/testing";

const rt = await createTestRuntime({ config: "./zyncbase-config.json" });
afterAll(() => rt.stop());

test("a write reaches the subscriber", async () => {
  const writer = await rt.connect({ auth: rt.anonymousAuth() });
  const reader = await rt.connect({ auth: rt.anonymousAuth() });

  const rows = await subscribeRows(reader, "tasks", {
    where: { status: { eq: "active" } },
  });
  await writer.store.create("tasks", { status: "active" });

  const active = await rows.next((current) => current.length === 1);
  expect(active[0]).toMatchObject({ status: "active" });
  rows.unsubscribe();
});
```

`createTestRuntime` starts the server with an ephemeral data directory, a free
port, isolated environment variables, and quiet logs. Every client created with
`rt.connect` is disconnected before the server stops. Use
`await using rt = await createTestRuntime(...)` if your test runner supports
explicit resource management.

## API

| Export | Purpose |
|---|---|
| `createTestRuntime({ config, overrides?, serverBin? })` | Start an ephemeral server |
| `rt.connect({ auth, ...clientOptions })` | Create and connect a tracked client |
| `rt.userAuth({ sub, claims?, ttlSeconds? })` | Mint a user token |
| `rt.serviceAuth({ sub, claims?, ttlSeconds? })` | Mint service auth (`sub` starts with `service:`) |
| `rt.anonymousAuth()` | Anonymous auth when the config enables it |
| `rt.uniqueNamespace(prefix)` | `prefix:<uuid>` for isolated namespaces |
| `rt.stop()` | Run `onStop` callbacks, disconnect clients, then stop the server (idempotent) |
| `subscribeRows(client, collection, query?, { timeoutMs }?)` | Live-query handle with `rows`, `next()`, and a synchronous `unsubscribe(): void`; `timeoutMs` is the default for its `next()` calls |
| `nextPresence(client, predicate?, options?)` | Resolve on the current or next matching presence snapshot from the server |
| `once(client, event, options?)` | Resolve with a lifecycle event's args |
| `eventually(label, check, timeout?)` | Poll until truthy |
| `freePort()` | Reserve a free localhost port for an app listener |
| `waitForHttp(url)` | Poll a URL until it answers 2xx |
| `recordWebSockets()` / `dropSockets(recorder)` | Capture and close a client's transport |
| `decodeJwt(token)` | Read a token payload (diagnostics only) |
| `isolatedRuntimeEnv(overrides)` | Child env without selected runtime overrides (URL, secrets, quiet flag, binary, TLS, `ORIGINS`, `HOST`); explicit overrides win |

`rows.next`, `nextPresence`, and `once` default to 10 seconds and take
`{ timeoutMs }`. `subscribeRows`' fourth argument, `{ timeoutMs }`, changes
that default for the handle's `next()` calls; subscribing itself has no
timeout. `eventually` also defaults to 10 seconds but takes
the timeout as a number, `eventually(label, check, 5_000)`. `waitForHttp`
defaults to 30 seconds and takes `{ timeoutMs, intervalMs }`.

## Recipes

### Authorization matrix

```ts
const member = await rt.connect({
  auth: rt.userAuth({ sub: "u:alice", claims: { room: "A", role: "member" } }),
  storeNamespace: "room:A",
});
const worker = await rt.connect({
  auth: rt.serviceAuth({ sub: "service:A", claims: { room: "A" } }),
  storeNamespace: "room:A",
});

await expect(member.store.create("cards", card)).rejects.toMatchObject({
  code: "PERMISSION_DENIED",
});
const id = await worker.store.create("cards", card);
expect(await member.store.get(["cards", id])).toMatchObject(card);
```

### Presence

```ts
const alice = await rt.connect({ auth: rt.userAuth({ sub: "u:alice" }) });
const bob = await rt.connect({ auth: rt.userAuth({ sub: "u:bob" }) });
await alice.presence.set({ status: "online" });

const users = await nextPresence(
  bob,
  (current) => current.some((entry) => entry.data.status === "online"),
);
```

### Action worker

```ts
const worker = await rt.connect({ auth: rt.serviceAuth({ sub: "service:worker" }) });
await worker.actions.handle("complete_task", (_ctx, params) => ({
  status: "done",
  params,
}));

const user = await rt.connect({ auth: rt.userAuth({ sub: "u:alice" }) });
const result = await user.actions.call("complete_task", { task_id: "t1" });
```

### Reconnect

```ts
const recorder = recordWebSockets();
try {
  const client = await rt.connect({ auth: rt.anonymousAuth(), reconnectDelay: 50 });
  const disconnected = once(client, "disconnected");
  dropSockets(recorder);
  await disconnected;
  await eventually("reconnected", () => client.status === "connected");
} finally {
  recorder.restore();
}
```

### React hooks

```tsx
import { renderHook } from "@testing-library/react";

const client = await rt.connect({ auth: rt.anonymousAuth() });
const wrapper = ({ children }: { children: React.ReactNode }) => (
  <ZyncBaseProvider client={client}>{children}</ZyncBaseProvider>
);
const { result } = renderHook(() => useQuery("tasks", {}), { wrapper });
```

### Yjs

```ts
const client = await rt.connect({ auth: rt.anonymousAuth() });
// Use the provider from @zyncbase/client/yjs with client and a doc name,
// then wait for convergence with eventually().
```

## Notes

- Prefer one runtime per test file; each runtime owns its port and data
  directory. Any number of runtimes can share a process: on SIGINT or SIGTERM
  every running one is stopped before the process exits.
- The server binary is resolved like `zyncbase dev`: `ZYNCBASE_SERVER_BIN`,
  `ZYNCBASE_BINARY`, `zig-out/bin/zyncbase`, then the release download. Set
  `ZYNCBASE_SERVER_BIN` in CI or offline environments.
- An explicit `overrides.dataDir` disables the ephemeral directory, so the
  data survives `stop()`.
