<h1><img src="https://raw.githubusercontent.com/mstdokumaci/zyncbase/main/assets/brand/lockup-backend-card.svg" alt="ZyncBase - @zyncbase/backend" height="72"></h1>

Server-side Bun/Node SDK for [ZyncBase](https://github.com/mstdokumaci/zyncbase), the self-hosted backend for collaborative TypeScript apps (~7 MB Zig server + typed SQLite WAL; [Benchmarks](https://docs.zyncbase.dev/operations/benchmarks/)). Run privileged business logic in long-lived outbound workers instead of exposing another public HTTP service or forcing room and tenant logic into request/response functions. ZyncBase runs on your own infrastructure with no per-message, per-connection, or MAU platform fees.

Use `serviceAuth`, `mintToken`, `createActionWorker`, `createActionDispatcher`, `retryOnConflict`, and the Yjs compactor over outbound WebSockets in Bun or Node 22+. Browser code imports `@zyncbase/client` instead.

Docs: [docs.zyncbase.dev](https://docs.zyncbase.dev/) ([Feature Map & Limits](https://docs.zyncbase.dev/reference/features/) · [Backend & Dev API](https://docs.zyncbase.dev/reference/backend/) · [Auth & Multi-Tenancy](https://docs.zyncbase.dev/guides/auth-and-multitenancy/) · [Action Workers](https://docs.zyncbase.dev/guides/action-workers/) · [Yjs Compactor](https://docs.zyncbase.dev/guides/yjs-collaboration/#6-server-side-compaction-zyncbasebackendyjs))

Live examples (all 3 running on one VM): [Quorum](https://quorum.zyncbase.dev) (`createActionDispatcher` + zero HTTP server · [walkthrough](https://docs.zyncbase.dev/examples/quorum/)) · [Verso](https://verso.zyncbase.dev) (`startYjsCompactor` · [walkthrough](https://docs.zyncbase.dev/examples/verso/)) · [Annex](https://annex.zyncbase.dev) (20 Hz engine stress test · [walkthrough](https://docs.zyncbase.dev/examples/annex/))

## Install

```sh
bun add --exact @zyncbase/backend @zyncbase/client
```

Keep all four ZyncBase packages on the exact same version.

## Service Tokens (`serviceAuth`)

Backend processes (action workers, background AI agent workers, Yjs compactors) connect alongside any user IdP using service tokens signed with `authentication.service.secret`. They receive `$session.isService: true`, which no user token can claim, and are the only sessions allowed to register action handlers.

```ts
import { serviceAuth } from "@zyncbase/backend";
import { createClient } from "@zyncbase/client";

const client = createClient({
  url: process.env.ZYNCBASE_URL!,
  auth: serviceAuth({
    secret: process.env.ZYNCBASE_SERVICE_SECRET!,
    sub: "service:room-1",
    claims: { room: "room-1" },
  }),
  storeNamespace: "room:1",
});
```

Subjects must start with `service:`. Claims use `$session` names directly and are projected through `authentication.session.claims`. See [Auth & Multi-Tenancy](https://docs.zyncbase.dev/guides/auth-and-multitenancy/), [Server Config → Authentication](https://docs.zyncbase.dev/reference/configuration/#authentication), and [Backend API → Token Helpers](https://docs.zyncbase.dev/reference/backend/#token-helpers).

## User Tokens (`mintToken`)

ZyncBase supports built-in Google Login (`authentication.google`), external OIDC providers (Clerk, Auth0, Keycloak) via `authentication.jwt.jwksUrl`, and HS256 tokens from your own backend, with no custom auth server. When your own backend issues user sessions, call `mintToken` after verifying the user's login:

```ts
import { mintToken } from "@zyncbase/backend";

const token = mintToken({
  secret: process.env.ZYNCBASE_JWT_SECRET!,
  sub: user.id,
  claims: { role: "member" },
  ttlSeconds: 3600,
});
```

Subjects starting with `service:`, `anon:`, or `google:` are reserved and rejected for user JWTs. See [Auth & Multi-Tenancy → Choosing a User Auth Strategy](https://docs.zyncbase.dev/guides/auth-and-multitenancy/#choosing-a-user-auth-strategy), [OIDC Provider Configurations](https://docs.zyncbase.dev/guides/auth-and-multitenancy/#oidc-provider-configurations), and [Session Security Properties](https://docs.zyncbase.dev/guides/auth-and-multitenancy/#session-security-properties).

## Action Workers & Dispatchers

`createActionWorker` connects a single-namespace worker, retries until the server is reachable, re-registers handlers automatically on reconnect, and drains gracefully on `stop()`. Use `registerActionHandlers` when your process already owns a connected client.

```ts
import { createActionWorker, serviceAuth } from "@zyncbase/backend";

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

Use `createActionDispatcher` when one process serves dynamic namespaces (such as `room:*` or `tenant:*`) on demand without an HTTP server. Multiple dispatcher processes share a pattern safely via consistent hashing:

```ts
import {
  createActionDispatcher,
  databaseUrlFromEnv,
  serviceAuthFromEnv,
} from "@zyncbase/backend";
import { createClient } from "@zyncbase/client";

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
    const room = createClient({
      url,
      auth: serviceAuthFromEnv("service:rooms"),
      storeNamespace: namespace,
    });
    await room.connect({ timeoutMs: 5_000 });
    return { client: room, handlers: roomHandlers(room) };
  },
  canEvict: async () => true,
});

await dispatcher.stop();
client.disconnect();
```

See [Action Workers Guide](https://docs.zyncbase.dev/guides/action-workers/), [Actions API](https://docs.zyncbase.dev/reference/actions/), [Backend API → Action Workers](https://docs.zyncbase.dev/reference/backend/#action-workers), [`createActionDispatcher` Options](https://docs.zyncbase.dev/reference/backend/#createactiondispatcheroptions), and the real-world [Quorum walkthrough](https://docs.zyncbase.dev/examples/quorum/).

## Conflict-Safe Handlers (`retryOnConflict`)

Each store call inside a handler commits independently. Lock durable writes to `$session.isService: true`, finish with one `if`-guarded `store.batch`, retry `PRECONDITION_FAILED` with `retryOnConflict`, and use `request_id` unique constraints (`isUniqueViolation`) for idempotency:

```ts
import { ActionError, isConflict, retryOnConflict } from "@zyncbase/backend";

await worker.register({
  extend_vote: async (_ctx, params) => {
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

See [Five Rules for Conflict-Safe Handlers](https://docs.zyncbase.dev/guides/action-workers/#4-five-rules-for-conflict-safe-handlers), [Store Batch Operations](https://docs.zyncbase.dev/reference/store/#batch-operations), [Conflict & Idempotency Helpers](https://docs.zyncbase.dev/reference/backend/#conflict--idempotency-helpers), and [Error Handling](https://docs.zyncbase.dev/reference/errors/).

## Yjs Compactor (`@zyncbase/backend/yjs`)

Fold incremental `@zyncbase/client/yjs` update logs into snapshots safely using `compaction_version` compare-and-swap (requires `yjs` as an optional peer dependency):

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
  namespaces: () => activeNamespaces(),
  intervalMs: 30_000,
  updateRetentionMs: 24 * 60 * 60_000,
  snapshotRetentionMs: 60 * 60_000,
});

await compactor.stop();
```

Full options and retention semantics: [Yjs Collaboration → Compaction](https://docs.zyncbase.dev/guides/yjs-collaboration/#6-server-side-compaction-zyncbasebackendyjs), [Backend API → `@zyncbase/backend/yjs`](https://docs.zyncbase.dev/reference/backend/#zyncbasebackendyjs), and the [Verso walkthrough](https://docs.zyncbase.dev/examples/verso/).

## App Server URL & Origin Helpers

For Fetch-style handlers (such as `Bun.serve`) running in front of ZyncBase:

```ts
import { appUrl, databaseUrlFor, isAllowedOrigin } from "@zyncbase/backend";

const url = appUrl(host, port, tls !== undefined, origins);
if (!isAllowedOrigin(req, origins)) return new Response(null, { status: 403 });
const databaseUrl = databaseUrlFor(req, databasePort);
```

See [Backend API → App Server URL & Origin Helpers](https://docs.zyncbase.dev/reference/backend/#app-server-url--origin-helpers) and [Deployment](https://docs.zyncbase.dev/operations/deployment/).

## ZyncBase Packages

| Package | Role | License | Docs |
| --- | --- | --- | --- |
| [`zyncbase`](https://www.npmjs.com/package/zyncbase) | Server CLI (`zyncbase`, `zyncbase dev`, `zyncbase deploy`) and `zyncbase/dev` runtime | FSL-1.1-ALv2 | [CLI Reference](https://docs.zyncbase.dev/reference/cli/) |
| [`@zyncbase/client`](https://www.npmjs.com/package/@zyncbase/client) | Browser-safe client, Google Login, `zyncbase-generate`, React 19, Solid 2, Yjs provider | Apache-2.0 | [Store API](https://docs.zyncbase.dev/reference/store/) |
| **`@zyncbase/backend`** | `mintToken`, `serviceAuth`, action workers/dispatchers, Yjs compactor | Apache-2.0 | [Backend API](https://docs.zyncbase.dev/reference/backend/) |
| [`@zyncbase/testing`](https://www.npmjs.com/package/@zyncbase/testing) | Ephemeral test server, auth helpers, waiters, socket fault injection | Apache-2.0 | [Testing Guide](https://docs.zyncbase.dev/guides/testing/) |

## Runtime Support

Bun 1.3.13+ or Node 22+ (requires a global `WebSocket`). No browser entry point.

## License

Apache License 2.0. See [LICENSE](LICENSE).
