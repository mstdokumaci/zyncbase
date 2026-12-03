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

## Runtime support

The package uses the client connection and therefore needs a global
`WebSocket` (Bun or a Node version that provides one). It has no browser entry.
