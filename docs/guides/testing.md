---
title: Testing Applications
description: Write fast integration tests against a real ephemeral ZyncBase server using @zyncbase/testing.
---

# Testing Applications

`@zyncbase/testing` boots a real ZyncBase server on a free port with an ephemeral data directory, mints user and service credentials, tracks client cleanup, and gives you awaitable waiters for live queries, presence, and reconnect drills.

```sh
bun add -d --exact @zyncbase/testing
```

See [Testing API](../reference/testing.md) for the complete export and timeout reference.

## Quick Start

Prefer one `createTestRuntime` per test file so tests run fast in parallel with isolated ports and data directories:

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
  await rows.unsubscribe();
});
```

If your test runner supports explicit resource management, you can also use `await using rt = await createTestRuntime(...)`.

## Recipes

### Authorization Matrix

Test `authorization.json` rules directly against real server enforcement using `rt.userAuth` and `rt.serviceAuth` inside isolated namespaces (`rt.uniqueNamespace`):

```ts
const ns = rt.uniqueNamespace("room");
const member = await rt.connect({
  auth: rt.userAuth({ sub: "u:alice", claims: { room: ns, role: "member" } }),
  storeNamespace: ns,
});
const worker = await rt.connect({
  auth: rt.serviceAuth({ sub: `service:${ns}`, claims: { room: ns } }),
  storeNamespace: ns,
});

await expect(member.store.create("cards", card)).rejects.toMatchObject({
  code: "PERMISSION_DENIED",
});
const id = await worker.store.create("cards", card);
expect(await member.store.get(["cards", id])).toMatchObject(card);
```

### Presence

```ts
import { nextPresence } from "@zyncbase/testing";

const alice = await rt.connect({ auth: rt.userAuth({ sub: "u:alice" }) });
const bob = await rt.connect({ auth: rt.userAuth({ sub: "u:bob" }) });
await alice.presence.set({ status: "online" });

const users = await nextPresence(bob, (current) =>
  current.some((entry) => entry.data.status === "online"),
);
```

### Action Workers

```ts
const worker = await rt.connect({
  auth: rt.serviceAuth({ sub: "service:worker" }),
});
await worker.actions.handle("complete_task", (_ctx, params) => ({
  status: "done",
  params,
}));

const user = await rt.connect({ auth: rt.userAuth({ sub: "u:alice" }) });
const result = await user.actions.call("complete_task", { task_id: "t1" });
```

### Reconnect & Socket Fault Injection

```ts
import { dropSockets, eventually, once, recordWebSockets } from "@zyncbase/testing";

const recorder = recordWebSockets();
try {
  const client = await rt.connect({
    auth: rt.anonymousAuth(),
    reconnectDelay: 50,
  });
  const disconnected = once(client, "disconnected");
  dropSockets(recorder);
  await disconnected;
  await eventually("reconnected", () => client.status === "connected");
} finally {
  recorder.restore();
}
```

### React Hooks

```tsx
import { renderHook } from "@testing-library/react";
import { ZyncBaseProvider, useQuery } from "@zyncbase/client/react";

const client = await rt.connect({ auth: rt.anonymousAuth() });
const wrapper = ({ children }: { children: React.ReactNode }) => (
  <ZyncBaseProvider client={client}>{children}</ZyncBaseProvider>
);
const { result } = renderHook(() => useQuery("tasks", {}), { wrapper });
```

### Yjs Convergence

Connect two tracked clients (`await rt.connect(...)`), attach a `ZyncBaseYjsProvider` per client pointing at the same document row ID, edit on one `Y.Doc`, and await convergence with `eventually()`.

## CI & Offline Environments

The test runtime resolves the server binary in this order: `ZYNCBASE_SERVER_BIN`, `ZYNCBASE_BINARY`, `zig-out/bin/zyncbase`, then the cached/downloaded release binary for the installed `zyncbase` package version. Set `ZYNCBASE_SERVER_BIN` in CI or air-gapped environments to avoid downloading on first run.
