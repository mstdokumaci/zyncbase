<h1><img src="https://raw.githubusercontent.com/mstdokumaci/zyncbase/main/assets/brand/lockup-backend-card.svg" alt="ZyncBase - @zyncbase/backend" height="72"></h1>

Server-side helpers for ZyncBase application backends. This package is
Node/Bun-only; browser code imports `@zyncbase/client` instead.

```bash
bun add --exact @zyncbase/backend @zyncbase/client
```

## Token minting

`mintToken` signs an HS256 JWT for the ticket exchange. Keep the signing secret
on the backend; it must match `authentication.jwt.secret` in the server config.

```ts
import { mintToken } from "@zyncbase/backend";

const token = mintToken({
	secret: process.env.ZYNCBASE_JWT_SECRET!,
	sub: "service:room-1",
	claims: { role: "service" },
	ttlSeconds: 3600,
});
```

Claims are projected through `authentication.session.claims`; the `sub` claim
becomes `$session.userId` through `subjectClaim`.

## Action workers

`createActionWorker` creates and connects a single-namespace worker, then lets
you register handlers. Reconnect re-registration is handled by the client.

If the server isn't reachable yet, the worker keeps retrying with the client's
reconnect backoff and resolves once connected, so you don't need a retry loop
around it. To give up after a while, pass `maxReconnectAttempts`; note that it
also limits reconnects after the worker is running.

```ts
import { createActionWorker } from "@zyncbase/backend";

const worker = await createActionWorker({
	url: "ws://localhost:3001/ws",
	auth: { tokenProvider: () => mintToken({ ... }) },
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

Use `createActionWorkerPool` when one process serves many namespaces:

```ts
import { createActionWorkerPool } from "@zyncbase/backend";

const pool = createActionWorkerPool({
	start: async (namespace) => {
		const worker = await createActionWorker({
			url,
			auth: { tokenProvider: () => mintToken({ ... }) },
			storeNamespace: namespace,
		});
		await worker.register(handlers);
		return worker;
	},
	maxWorkers: 100,
	idleMs: 10 * 60_000,
	canEvict: async (namespace, worker) => {
		// Keep active rooms; stop closed or missing ones.
		return true;
	},
});

await pool.acquire("room:1");
```

The pool opens one connection per namespace, matching the current protocol.
It exposes `acquire`, `sweep`, `stop`, and `size`.

## Yjs compactor

`@zyncbase/backend/yjs` folds the update log of `@zyncbase/client/yjs`
documents into snapshots. It is editor-agnostic: ProseMirror, Tiptap, and any
other Yjs editor just supply the `Y.Doc` content. It needs `yjs` installed; the
package root does not, so `mintToken` and workers work without it.

Create a dedicated service client, connect it, and start the compactor in the
app server or a background Bun worker:

```ts
import { startYjsCompactor } from "@zyncbase/backend/yjs";
import { createClient } from "@zyncbase/client";

const compactorClient = createClient<ZyncBaseSchema>({
	url: "ws://localhost:3000",
	auth: { tokenProvider: serviceToken },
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
  `{ "$session.role": { "eq": "service" } }`, so clients can't change data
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
- **Don't rely on a single worker per namespace.** Nothing on the server
  enforces it; guarded batches stay correct however many workers run.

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
`{ attempts }` to change that.

## Runtime support

The package uses the client connection and therefore needs a global
`WebSocket` (Bun or a Node version that provides one). It has no browser entry.
