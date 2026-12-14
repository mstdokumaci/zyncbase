# @zyncbase/testing

Test helpers for ZyncBase apps: an ephemeral server, connected clients, auth
helpers, and awaitable snapshots.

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

Recipes and the full API: [Testing Guide](https://docs.zyncbase.dev/guides/testing/)
and [Testing API Reference](https://docs.zyncbase.dev/reference/testing/).
