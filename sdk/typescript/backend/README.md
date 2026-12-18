<h1><img src="https://raw.githubusercontent.com/mstdokumaci/zyncbase/main/assets/brand/lockup-backend-card.svg" alt="ZyncBase - @zyncbase/backend" height="72"></h1>

Server-side helpers for ZyncBase application backends. This package is
Node/Bun-only; browser code imports `@zyncbase/client` instead.

Full documentation: [docs.zyncbase.dev](https://docs.zyncbase.dev/) ([Backend & Dev API](https://docs.zyncbase.dev/reference/backend/) · [Auth & Multi-Tenancy](https://docs.zyncbase.dev/guides/auth-and-multitenancy/) · [Action Workers](https://docs.zyncbase.dev/guides/action-workers/) · [Yjs Collaboration](https://docs.zyncbase.dev/guides/yjs-collaboration/)).

```bash
bun add --exact @zyncbase/backend @zyncbase/client
```

## Service tokens

Your own backend processes (action workers, compactors, simulations) connect
with service tokens. They work next to any identity provider: ZyncBase routes
them to `authentication.service.secret` by a reserved header `kid`, and their
sessions get `$session.isService`, which no user token can claim.

```ts
import { serviceAuth } from "@zyncbase/backend";
import { createClient } from "@zyncbase/client";

const client = createClient({
  url,
  // A fresh token for every connection and refresh.
  auth: serviceAuth({
    secret: process.env.ZYNCBASE_SERVICE_SECRET!,
    sub: "service:room-1",
    claims: { room: "room-1" },
  }),
  storeNamespace: "room:1",
});
```

Only service sessions may register action handlers. The subject must start with `service:`. Claims use `$session` names directly;
only names declared in `authentication.session.claims` are projected.
`mintServiceToken` returns a single token with the same options.

## User tokens

User identity comes from your identity provider; ZyncBase verifies its tokens
through `authentication.jwt`. If your app is its own provider, `mintToken`
signs HS256 user tokens with `authentication.jwt.secret`. Call it only after
your login has verified the user.

```ts
import { mintToken } from "@zyncbase/backend";

const token = mintToken({
  secret: process.env.ZYNCBASE_JWT_SECRET!,
  sub: user.id,
  claims: { role: "member" },
  ttlSeconds: 3600,
});
```

Claims are projected through `authentication.session.claims`; the `sub` claim
becomes `$session.externalId` through `subjectClaim`. Subjects starting with
`service:` or `anon:` are reserved and rejected.

## Action workers

`createActionWorker` creates and connects a single-namespace worker, then lets
you register handlers with one `ActionRegister`. Reconnect re-registration is
handled by the client. `stop()` stops new calls, waits up to 10 seconds for
running ones, then disconnects.

If the server isn't reachable yet, the worker keeps retrying with the client's
reconnect backoff and resolves once connected, so you don't need a retry loop
around it. To give up after a while, pass `maxReconnectAttempts`; note that it
also limits reconnects after the worker is running.

```ts
import { createActionWorker } from "@zyncbase/backend";

const worker = await createActionWorker({
  url: "ws://localhost:3000",
  auth: serviceAuth({ secret, sub: "service:room-1" }),
  storeNamespace: "room:1",
});

await worker.register({
  checkout: async (ctx, params) => {
    await worker.client.store.increment(
      ["users", ctx.userId, "coins"],
      -100,
      { if: { coins: { gte: 100 } } },
    );
    return { order_id: worker.client.utils.id(), remaining_coins: 900 };
  },
});

await worker.stop();
```

Use `registerActionHandlers` when the application already owns a connected
client and only needs the handler map:

```ts
import { registerActionHandlers } from "@zyncbase/backend";

await registerActionHandlers(worker.client, {
  checkout: async (ctx, params) => { ... },
});
```

Use `createActionDispatcher` when one process serves namespaces that appear
on the fly, such as rooms. It registers the actions for a namespace pattern on
one service connection and starts a namespace's handlers on its first call:

```ts
import {
  createActionDispatcher,
  databaseUrlFromEnv,
  serviceAuthFromEnv,
} from "@zyncbase/backend";

const url = databaseUrlFromEnv(); // ZYNCBASE_URL
const client = createClient({
  url,
  auth: serviceAuthFromEnv("service:rooms"), // ZYNCBASE_SERVICE_SECRET
  storeNamespace: null,
});
await client.connect();

const dispatcher = await createActionDispatcher({
  client,
  pattern: "room:*",
  actions: ["checkout"],
  maxWorkers: 100,
  start: async (namespace) => {
    // The caller chose the namespace: validate it first.
    const room = createClient({
      url,
      auth: serviceAuthFromEnv("service:rooms"),
      storeNamespace: namespace,
    });
    await room.connect({ timeoutMs: 5_000 });
    return { client: room, handlers: roomHandlers(room) };
  },
  canEvict: async (namespace, entry) => {
    // Keep active rooms; stop closed or missing ones.
    return true;
  },
});

await dispatcher.stop(); // drains, then stops every room
client.disconnect();
```

A worker registered for the exact namespace wins over the pattern. Several
dispatchers can serve one pattern; the server keeps each namespace on one of
them. A failed `start`, a full pool, or a missing handler fails the call with
`NO_ACTION_WORKER`, which means the action did not run.
`createActionWorkerPool`, the pool behind the dispatcher, is exported for
other per-key workers.

## Yjs compactor

`@zyncbase/backend/yjs` folds the update log of `@zyncbase/client/yjs`
documents into snapshots. It is editor-agnostic: ProseMirror, Tiptap, and any
other Yjs editor just supply the `Y.Doc` content. It needs `yjs` installed; the
package root does not, so `mintToken` and workers work without it.

Create a dedicated service client, connect it, and start the compactor in the
app server or a background Bun worker:

```ts
import { serviceAuth } from "@zyncbase/backend";
import { startYjsCompactor } from "@zyncbase/backend/yjs";
import { createClient } from "@zyncbase/client";

const compactorClient = createClient<ZyncBaseSchema>({
  url: "ws://localhost:3000",
  auth: serviceAuth({ secret, sub: "service:compactor" }),
});
await compactorClient.connect();

const compactor = startYjsCompactor(compactorClient, {
  // Omit to use the client's current store namespace.
  namespaces: () => activeNamespaces(),
  intervalMs: 30_000,
  updateRetentionMs: 24 * 60 * 60_000,
  snapshotRetentionMs: 60 * 60_000,
});

// shutdown
await compactor.stop();
```

- Discovers work by scanning `yjs_updates.created_at` with a cursor, then reads
  the updates above each document's watermark.
- Writes a chunked snapshot, then commits the header pointer and watermark with
  a `compaction_version` compare-and-swap.
- Incomplete update groups are retried and hold the watermark back. A group
  whose commit row explicitly says `committed = true` is retained even if a part
  is missing; abandoned uncommitted groups are reclaimed after retention.
- Deletes covered updates and old snapshot generations after the configured
  retention.
- Use a dedicated client when `namespaces` is set; the compactor switches the
  client's store namespace.
- Run one compactor per database, or more; the version guard keeps instances
  safe.
- `compaction_version` is required on every `yjs_documents` header. Start it at
  `0`.

## Writing safe handlers

An action is not a transaction: each store call in a handler commits on its
own, and two calls can interleave. These rules keep handlers correct anyway:

- **Only workers write.** Give app collections a write rule such as
  `{ "$session.isService": { "eq": true } }`, so clients can't change data
  behind a handler's back.
- **Read, decide, then write once.** Finish with one `store.batch` whose
  operations carry `if` guards on what you read, such as a phase or a version
  field. A batch is all-or-nothing, so a crash can't leave half the writes
  behind, and a concurrent change fails the batch instead of being overwritten.
- **Retry on conflict.** A failed guard throws `PRECONDITION_FAILED`.
  `retryOnConflict` reruns the whole read-decide-write step; `isConflict`
  recognises the error once the attempts run out.
- **Make timed-out calls safe to repeat.** A timed-out call may already have
  run. Have the caller generate a request ID with `client.utils.id()`. Use it
  as the ID of documents the handler creates, so a retry rewrites the same row.
  For increments and other effects, add a ledger row whose `request_id` field
  has a unique constraint, in the same batch as the effect. A retry then fails
  with `UNIQUE_CONSTRAINT_VIOLATED` and the batch rolls back; treat that as
  "already applied". An `if` guard can't do this, because a conditional `set`
  only updates existing rows.
- **Don't rely on a single worker per namespace.** Exact workers share calls
  round-robin, and namespaces move between dispatchers when one stops; guarded
  batches stay correct however many workers run.

```ts
import { ActionError, isConflict, retryOnConflict } from "@zyncbase/backend";

await worker.register({
  extend_vote: async (ctx, params) => {
    try {
      return await retryOnConflict(async () => {
        const room = await worker.client.store.get(["rooms", params.room_id]);
        if (!room) throw new ActionError("ROOM_NOT_FOUND", "No such room");
        const endsAt = Math.max(room.vote_ends_at, Date.now()) + params.duration_ms;
        await worker.client.store.batch([
          {
            op: "set",
            path: ["rooms", params.room_id, "vote_ends_at"],
            value: endsAt,
            if: { phase: { eq: "vote" }, vote_ends_at: { eq: room.vote_ends_at } },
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

`retryOnConflict` runs the step up to 4 times by default; pass
`{ attempts }` to change that, or `{ retryIf }` to retry a different optimistic
failure. `isUniqueViolation` recognises `UNIQUE_CONSTRAINT_VIOLATED` for the
idempotency pattern above; both predicates are re-exported from
`@zyncbase/client`.

## App server helpers

`appUrl`, `databaseUrlFor`, and `isAllowedOrigin` cover the deployment-side
plumbing of an app server in front of ZyncBase. They take plain runtime values
or a Fetch API `Request`, so they fit Fetch-style handlers such as `Bun.serve`.
A native `node:http` handler receives an `IncomingMessage` and must convert it
to a `Request` before calling them:

```ts
import { appUrl, databaseUrlFor, isAllowedOrigin } from "@zyncbase/backend";

const url = appUrl(host, port, tls !== undefined, origins);

// In a request handler:
if (!isAllowedOrigin(req, origins)) return new Response(null, { status: 403 });
const databaseUrl = databaseUrlFor(req, databasePort);
```

`appUrl` normalizes wildcard and loopback binds to `localhost` and prefers a
configured origin with the same scheme and port. `databaseUrlFor` derives the
browser-facing `ws(s)://.../ws` URL from the request's `Host` or forwarded
headers. `isAllowedOrigin` allows requests without an `Origin` (non-browser
clients) and compares the rest case-insensitively.

## Runtime support

The package uses the client connection and therefore needs a global
`WebSocket` (Bun or a Node version that provides one). It has no browser entry.
