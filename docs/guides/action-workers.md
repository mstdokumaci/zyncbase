---
title: Action Workers
description: Run trusted backend workers with @zyncbase/backend and write conflict-safe, idempotent action handlers.
---

# Action Workers

Actions send schema-validated client requests to your own backend worker processes ([Actions API](../reference/actions.md)). `@zyncbase/backend` provides `serviceAuth`, `createActionWorker`, `createActionWorkerPool`, and conflict-retry helpers to run workers reliably.

## 1. Declare the Action & Permissions

Define the action in `schema.json`:

```json
{
  "actions": {
    "extend_vote": {
      "params": {
        "room_id": { "type": "string" },
        "duration_ms": { "type": "integer", "minimum": 1000 }
      },
      "required": ["room_id", "duration_ms"],
      "returns": {
        "vote_ends_at": { "type": "integer" }
      }
    }
  }
}
```

Grant clients `invoke` permission and **only** service tokens `register` permission in `authorization.json`, and ensure workers have store write access on affected collections:

```json
{
  "actions": [
    {
      "action": "extend_vote",
      "invoke": true,
      "register": { "$session.isService": { "eq": true } }
    }
  ],
  "store": [
    {
      "collection": "rooms",
      "read": true,
      "write": { "$session.isService": { "eq": true } }
    }
  ]
}
```

## 2. Start a Worker (`createActionWorker`)

`createActionWorker` connects to a namespace, keeps retrying with backoff until the server is reachable, and registers your handlers (which automatically re-register on reconnect):

```ts
import {
  ActionError,
  createActionWorker,
  isConflict,
  retryOnConflict,
  serviceAuth,
} from "@zyncbase/backend";

const worker = await createActionWorker({
  url: process.env.ZYNCBASE_URL ?? "ws://localhost:3000",
  auth: serviceAuth({
    secret: process.env.ZYNCBASE_SERVICE_SECRET!,
    sub: "service:room-1",
  }),
  storeNamespace: "room:1",
});

await worker.register({
  extend_vote: async (_ctx, params) => {
    try {
      return await retryOnConflict(async () => {
        const room = await worker.client.store.get(["rooms", params.room_id]);
        if (!room) throw new ActionError("ROOM_NOT_FOUND", "No such room");

        const endsAt =
          Math.max(Number(room.vote_ends_at), Date.now()) + params.duration_ms;

        await worker.client.store.batch([
          {
            op: "set",
            path: ["rooms", params.room_id, "vote_ends_at"],
            value: endsAt,
            if: {
              phase: { eq: "vote" },
              vote_ends_at: { eq: room.vote_ends_at },
            },
          },
        ]);
        return { vote_ends_at: endsAt };
      });
    } catch (error) {
      if (isConflict(error)) throw new ActionError("BUSY", "Try again");
      throw error;
    }
  },
});
```

Use `registerActionHandlers(client, handlers)` instead when your backend process already owns a connected client.

## 3. Serve Many Namespaces (`createActionWorkerPool`)

When one backend process serves many dynamic namespaces (e.g. active rooms or tenants), `createActionWorkerPool` lazily acquires one worker connection per namespace and evicts idle ones:

```ts
import { createActionWorker, createActionWorkerPool, serviceAuth } from "@zyncbase/backend";

const pool = createActionWorkerPool({
  start: async (namespace: string) => {
    const worker = await createActionWorker({
      url: process.env.ZYNCBASE_URL ?? "ws://localhost:3000",
      auth: serviceAuth({
        secret: process.env.ZYNCBASE_SERVICE_SECRET!,
        sub: `service:${namespace}`,
      }),
      storeNamespace: namespace,
    });
    await worker.register(handlers);
    return worker;
  },
  maxWorkers: 100,
  idleMs: 10 * 60_000,
  canEvict: async (_namespace, _worker) => true,
});

await pool.acquire("room:1");
```

Call `await pool.stop()` on process shutdown.

## 4. Five Rules for Conflict-Safe Handlers

An action handler is **not** a database transaction: each `store` call inside a handler commits independently, and concurrent invocations can interleave. Follow these five rules to keep handlers race-free:

1. **Only workers write protected state.** Give app collections `{ "$session.isService": { "eq": true } }` write rules so clients must go through your action validation instead of mutating documents directly.
2. **Read, decide, then write once.** End your handler logic with a single `store.batch` whose operations carry `if` preconditions matching the version, phase, or balance you read. A batch is all-or-nothing: a crash cannot leave half the writes behind, and a concurrent modification fails the batch instead of silently overwriting.
3. **Retry conflicts with `retryOnConflict`.** A failed `if` precondition rejects with `PRECONDITION_FAILED`. `retryOnConflict` re-runs the whole read-decide-write step (default 4 attempts), and `isConflict` detects exhausted retries so you can surface a clean `ActionError`.
4. **Make timed-out calls safe to repeat.** A client call that times out (`ACTION_TIMEOUT`) may still have run on the worker. Have callers pass a client-generated `request_id` (`client.utils.id()`):
   - Use `request_id` as the document ID for created records so a retry hits the same row.
   - For increments or side effects, insert a ledger row in the same `store.batch` whose `request_id` has a `unique` constraint in `schema.json`. A duplicate attempt fails with `UNIQUE_CONSTRAINT_VIOLATED` (`isUniqueViolation(error)`), rolling back the batch cleanly so you can treat it as already applied. (An `if` guard alone cannot do this for new rows because conditional `set` only updates existing rows.)
5. **Never assume a single worker per namespace.** Nothing on the server enforces single-worker routing (and during rolling deploys two workers often overlap). Guarded batches stay correct regardless of worker count.

## 5. App Server HTTP Helpers

If your app backend also serves HTTP or mints WS endpoints in front of ZyncBase, `@zyncbase/backend` exports `appUrl`, `databaseUrlFor`, and `isAllowedOrigin` for Fetch-style servers like `Bun.serve` (see [Backend & Dev API](../reference/backend.md#app-server-url--origin-helpers)).
