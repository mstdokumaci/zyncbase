<h1><img src="https://raw.githubusercontent.com/mstdokumaci/zyncbase/main/assets/brand/lockup-testing-card.svg" alt="ZyncBase - @zyncbase/testing" height="72"></h1>

Mock-free integration testing helpers for [ZyncBase](https://github.com/mstdokumaci/zyncbase), the self-hosted backend for collaborative TypeScript apps (~7 MB Zig server + typed SQLite WAL; [Benchmarks](https://docs.zyncbase.dev/operations/benchmarks/)). Test real persistence, authorization, reconnects, and live-query behavior locally and in CI using an isolated real server, without mocks, Docker, or a shared cloud environment.

With the binary already available, a warm ephemeral runtime typically starts in under 500 ms, making it practical to validate configuration and authorization changes against the real server after each edit. Initial binary download or compilation is separate.

Docs: [docs.zyncbase.dev](https://docs.zyncbase.dev/) ([Feature Map & Limits](https://docs.zyncbase.dev/reference/features/) · [Testing Guide](https://docs.zyncbase.dev/guides/testing/) · [Testing API Reference](https://docs.zyncbase.dev/reference/testing/) · [AI-Assisted Dev](https://docs.zyncbase.dev/guides/ai-assisted-development/) · [Authorization](https://docs.zyncbase.dev/reference/authorization/))

Live examples (all 3 running on one VM): [Quorum](https://quorum.zyncbase.dev) (authz matrix & race tests · [walkthrough](https://docs.zyncbase.dev/examples/quorum/)) · [Verso](https://verso.zyncbase.dev) (Yjs convergence & history · [walkthrough](https://docs.zyncbase.dev/examples/verso/)) · [Annex](https://annex.zyncbase.dev) (20 Hz stress test & reconnects · [walkthrough](https://docs.zyncbase.dev/examples/annex/))

## Install

```sh
bun add -d --exact @zyncbase/testing
```

Requires Bun 1.3.13+ or Node 22+ (needs a global `WebSocket`). Peer dependencies: `zyncbase`, `@zyncbase/client`, and `@zyncbase/backend` at the same version.

## Quick Start

Prefer one `createTestRuntime` per test file so tests run fast in parallel with isolated ports and temporary data directories:

```ts
import { afterAll, expect, test } from "bun:test";
import { createTestRuntime, subscribeRows } from "@zyncbase/testing";

const rt = await createTestRuntime({ config: "./zyncbase-config.json" });
afterAll(() => rt.stop());

test("a write reaches the subscriber", async () => {
  const writer = await rt.connect({ auth: rt.anonymousAuth() });
  const reader = await rt.connect({ auth: rt.anonymousAuth() });

  const rows = await subscribeRows(reader, "pages", {
    where: { archived: { eq: false } },
  });
  await writer.store.create("pages", { title: "Launch Plan", archived: false });

  const active = await rows.next((current) => current.length === 1);
  expect(active[0]).toMatchObject({ title: "Launch Plan", archived: false });
  rows.unsubscribe();
});
```

See [Testing API → `createTestRuntime(options)`](https://docs.zyncbase.dev/reference/testing/#createtestruntimeoptions) for all runtime options and cleanup semantics.

## Recipes

### Authorization Matrix Tests

Test real `authorization.json` rules using `rt.userAuth`, `rt.serviceAuth`, and isolated namespaces (`rt.uniqueNamespace`). See [Testing Guide → Authorization Matrix](https://docs.zyncbase.dev/guides/testing/#authorization-matrix) and [Quorum](https://docs.zyncbase.dev/examples/quorum/):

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
await worker.store.create("cards", card);
```

### Presence & Action Workers

Await presence updates with `nextPresence` and register inline action handlers on a tracked service client. See [Presence Recipe](https://docs.zyncbase.dev/guides/testing/#presence), [Action Workers Recipe](https://docs.zyncbase.dev/guides/testing/#action-workers), and [Waiters & Assertions](https://docs.zyncbase.dev/reference/testing/#waiters--assertions):

```ts
import { nextPresence } from "@zyncbase/testing";

const alice = await rt.connect({ auth: rt.userAuth({ sub: "u:alice" }) });
const bob = await rt.connect({ auth: rt.userAuth({ sub: "u:bob" }) });
await alice.presence.set({ status: "online" });

const users = await nextPresence(bob, (current) =>
  current.some((entry) => entry.data.status === "online"),
);
```

### Reconnect & WebSocket Fault Injection

Record live sockets, drop them mid-test, and await clean reconnection. See [Reconnect Recipe](https://docs.zyncbase.dev/guides/testing/#reconnect--socket-fault-injection) and [Network, Environment & Diagnostics](https://docs.zyncbase.dev/reference/testing/#network-environment--diagnostics):

```ts
import { dropSockets, once, recordWebSockets } from "@zyncbase/testing";

const recorder = recordWebSockets();
try {
  const client = await rt.connect({ auth: rt.anonymousAuth(), reconnectDelay: 50 });
  const disconnected = once(client, "disconnected");
  const synced = once(client, "synced");
  dropSockets(recorder);
  await disconnected;
  await synced;
} finally {
  recorder.restore();
}
```

### React, Solid, Yjs & CI

- Test React hooks, Solid bindings, and Yjs document convergence directly against tracked `rt.connect(...)` clients. See [Testing Guide → React Hooks](https://docs.zyncbase.dev/guides/testing/#react-hooks) and [Yjs Convergence](https://docs.zyncbase.dev/guides/testing/#yjs-convergence).
- In CI or offline environments, set `ZYNCBASE_SERVER_BIN` to point at a preinstalled binary. See [Testing Guide → CI & Offline Environments](https://docs.zyncbase.dev/guides/testing/#ci--offline-environments).

## ZyncBase Packages

| Package | Role | License | Docs |
| --- | --- | --- | --- |
| [`zyncbase`](https://www.npmjs.com/package/zyncbase) | Server CLI (`zyncbase`, `zyncbase dev`, `zyncbase deploy`) and `zyncbase/dev` runtime | FSL-1.1-ALv2 | [CLI Reference](https://docs.zyncbase.dev/reference/cli/) |
| [`@zyncbase/client`](https://www.npmjs.com/package/@zyncbase/client) | Browser-safe client, Google Login, `zyncbase-generate`, React 19, Solid 2, Yjs provider | Apache-2.0 | [Store API](https://docs.zyncbase.dev/reference/store/) |
| [`@zyncbase/backend`](https://www.npmjs.com/package/@zyncbase/backend) | `mintToken`, `serviceAuth`, action workers/dispatchers, Yjs compactor | Apache-2.0 | [Backend API](https://docs.zyncbase.dev/reference/backend/) |
| **`@zyncbase/testing`** | Ephemeral test server, auth helpers, waiters, socket fault injection | Apache-2.0 | [Testing Guide](https://docs.zyncbase.dev/guides/testing/) |

## License

Apache License 2.0. See [LICENSE](LICENSE).
