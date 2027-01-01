<h1><img src="https://raw.githubusercontent.com/mstdokumaci/zyncbase/main/assets/brand/lockup-client-card.svg" alt="ZyncBase - @zyncbase/client" height="72"></h1>

Browser-safe TypeScript client for [ZyncBase](https://github.com/mstdokumaci/zyncbase), the self-hosted backend for collaborative TypeScript apps (~7 MB Zig server + typed SQLite WAL; [Benchmarks](https://docs.zyncbase.dev/operations/benchmarks/)). Build live queries, presence, typed backend actions, and Yjs collaboration without operating separate realtime and CRDT services. ZyncBase runs on your own infrastructure with no per-message, per-connection, or MAU platform fees.

Docs: [docs.zyncbase.dev](https://docs.zyncbase.dev/) ([Feature Map & Limits](https://docs.zyncbase.dev/reference/features/) · [Store](https://docs.zyncbase.dev/reference/store/) · [Query Language](https://docs.zyncbase.dev/reference/query-language/) · [Presence](https://docs.zyncbase.dev/reference/presence/) · [Actions](https://docs.zyncbase.dev/reference/actions/) · [Auth & OIDC](https://docs.zyncbase.dev/guides/auth-and-multitenancy/) · [React](https://docs.zyncbase.dev/reference/react/) · [Solid](https://docs.zyncbase.dev/reference/solid/) · [Yjs Guide](https://docs.zyncbase.dev/guides/yjs-collaboration/))

Live examples (all 3 running on one VM): [Verso](https://verso.zyncbase.dev) (Notion-style B2B workspace · [walkthrough](https://docs.zyncbase.dev/examples/verso/)) · [Quorum](https://quorum.zyncbase.dev) (zero-HTTP-server team decision room · [walkthrough](https://docs.zyncbase.dev/examples/quorum/)) · [Annex](https://annex.zyncbase.dev) (20 Hz engine stress test · [walkthrough](https://docs.zyncbase.dev/examples/annex/))

## Install

```sh
bun add --exact @zyncbase/client
```

Keep `@zyncbase/client` on the exact same version as `zyncbase`; all four ZyncBase packages release together.

## Subpaths & Capabilities

| Entry Point | Purpose | Docs |
| --- | --- | --- |
| `@zyncbase/client` | Core WebSocket client, `createGoogleAuth`, optimistic store, live queries, presence, actions | [Connection](https://docs.zyncbase.dev/reference/connection/) · [Store](https://docs.zyncbase.dev/reference/store/) |
| `@zyncbase/client/react` | React 19 hooks (`ZyncBaseProvider`, `useQuery`, `useListen`, `useAction`, `usePresence`, `useSyncStatus`) | [React API](https://docs.zyncbase.dev/reference/react/) |
| `@zyncbase/client/solid` | Solid 2 bindings (`createQuery`, `createListen`, `createAction`, `createPresence`, `createSyncStatus`) | [Solid API](https://docs.zyncbase.dev/reference/solid/) |
| `@zyncbase/client/yjs` | `ZyncBaseYjsProvider`, `watchYjsDocument`, `ChunkAssembler`, awareness bridge (`yjs` optional peer) | [Yjs Guide](https://docs.zyncbase.dev/guides/yjs-collaboration/) |
| `@zyncbase/client/yjs/react` | `useYjsDocument` lifecycle hook for React 19 | [React Yjs Hook](https://docs.zyncbase.dev/reference/react/#yjs-hook-zyncbaseclientyjsreact) |
| `@zyncbase/client/yjs/solid` | `createYjsDocument` lifecycle binding for Solid 2 | [Solid Yjs Binding](https://docs.zyncbase.dev/reference/solid/#yjs-document-zyncbaseclientyjssolid) |
| `zyncbase-generate` | TypeScript codegen CLI emitting schema types, `createAppClient`, `enums`/`limits`, and React/Solid bindings | [Type Generation](https://docs.zyncbase.dev/guides/type-generation/) |

## Quick Start

```ts
import { createClient } from "@zyncbase/client";

const client = createClient({
  url: "ws://localhost:3000",
  auth: { anonymous: true },
});

await client.connect();

// Server-filtered live query (updates optimistically, then settles on WAL commit)
const sub = client.store.subscribe(
  "pages",
  { where: { archived: { eq: false } }, orderBy: [{ created_at: "desc" }], limit: 50 },
  (pages, { pending }) => console.log(pages, pending),
);
await sub.ready;

// Typed SQLite STRICT row write
await client.store.set(["pages", "roadmap"], { title: "Q1 Architecture", archived: false });

// 60fps schema-validated presence over the same connection (100% RAM)
await client.presence.set({ status: "editing" });
await client.presence.subscribe((users) => console.log(users));

// Typed RPC or fire-and-forget actions to Bun/Node backend workers
const result = await client.actions.call("extend_vote", { room_id: "r1", duration_ms: 60_000 });
```

`connect()` resolves once synced and keeps retrying while unreachable; pass `connect({ timeoutMs })` or `connect({ signal })` to bound startup. See [Connection Management](https://docs.zyncbase.dev/reference/connection/), [Query Language](https://docs.zyncbase.dev/reference/query-language/), [Store Batch Operations](https://docs.zyncbase.dev/reference/store/#batch-operations), [Presence API](https://docs.zyncbase.dev/reference/presence/), [Actions API](https://docs.zyncbase.dev/reference/actions/), and [Error Handling](https://docs.zyncbase.dev/reference/errors/).

## Typed Schema (`zyncbase-generate`)

Generate end-to-end TypeScript types directly from the same `schema.json` the server boots with:

```sh
bunx -p @zyncbase/client zyncbase-generate --schema schema.json --out src/zyncbase-schema.ts
# Optional framework bindings:
#   --react src/zyncbase-bindings.ts
#   --solid src/zyncbase-bindings.ts
#   --watch (dev)  |  --check (CI drift gate)
```

```ts
import { createAppClient } from "./zyncbase-schema";

const client = createAppClient({ url: "ws://localhost:3000" });
await client.store.set("users.alice.age", 30); // path & value checked
const rows = await client.store.query("countries", {
  where: { count: { gte: 10 } },
  orderBy: [{ count: "desc" }],
});
```

Generated modules always export `AppClient`, `AppRowOf<C>`, `<Collection>Row` aliases, and `schemaVersion` (compare with `client.schemaVersion` and the `schemaChange` event to detect major server schema upgrades; see [Connection → `client.schemaVersion`](https://docs.zyncbase.dev/reference/connection/#clientschemaversion)). In addition, `enums` is exported only when `schema.json` declares `enum` fields, and `limits` only when it declares validation constraints (for example, `limits.store.members.name.maxLength`). Full guide: [Type Generation](https://docs.zyncbase.dev/guides/type-generation/) · [Schema Reference](https://docs.zyncbase.dev/reference/schema/).

## React 19 & Solid 2

Both bindings are optional peer dependencies, so apps that do not install them pay zero cost. `<ZyncBaseProvider>` shares an already-connected client (it never calls `client.connect()` itself).

```tsx
import { ZyncBaseProvider, useListen, usePresence, useQuery } from "@zyncbase/client/react";

function Workspace() {
  const { data, isLoading, error } = useQuery("pages", { where: { archived: { eq: false } } });
  const { value: title } = useListen(["pages", "roadmap", "title"]);
  const { mine, peers } = usePresence({ status: "viewing" });
  // ...
}
```

- React 19: [React API](https://docs.zyncbase.dev/reference/react/) · live app: [Quorum](https://docs.zyncbase.dev/examples/quorum/).
- Solid 2: [Solid API](https://docs.zyncbase.dev/reference/solid/) (`createQuery`, `createListen`, `createAction`, `createPresence`, `createSyncStatus`, `createYjsDocument`) · live app: [Verso](https://docs.zyncbase.dev/examples/verso/).

## Yjs Collaboration (`/yjs`)

`yjs` (`^13.6.0`) and `y-protocols` (`^1.0.7`) are optional peer dependencies (`bun add yjs y-protocols`). ZyncBase persists chunked snapshots and incremental updates in Store collections (configurable via `metadata.zyncbase.yjs.collections`), bridges Yjs awareness cursors onto Presence (with `preset: "prosemirror"` for Tiptap/ProseMirror), and compacts logs server-side with `@zyncbase/backend/yjs`.

```ts
import { editorDocOf, watchYjsDocument } from "@zyncbase/client/yjs";

const watch = watchYjsDocument(client, pageId, {
  awareness: { namespace: `page:${pageId}`, preset: "prosemirror" },
});
watch.subscribe(({ phase, doc }) => renderEditor(editorDocOf(phase, doc)));
```

Full schema, `ZyncBaseYjsProvider`, `watchYjsDocument`, awareness cursor rules, sizing defaults, and compaction live in the [Yjs Collaboration Guide](https://docs.zyncbase.dev/guides/yjs-collaboration/):

- [1. Yjs Schema Collections & Custom Names](https://docs.zyncbase.dev/guides/yjs-collaboration/#1-declare-the-yjs-schema-collections)
- [3. Document Lifecycle (`watchYjsDocument`)](https://docs.zyncbase.dev/guides/yjs-collaboration/#3-document-lifecycle-watchyjsdocument)
- [4. Awareness & ProseMirror / Tiptap Cursors](https://docs.zyncbase.dev/guides/yjs-collaboration/#4-awareness--prosemirror--tiptap-cursors)
- [6. Server-Side Compaction (`@zyncbase/backend/yjs`)](https://docs.zyncbase.dev/guides/yjs-collaboration/#6-server-side-compaction-zyncbasebackendyjs)
- Complete app: [Verso: Collaborative Workspace](https://docs.zyncbase.dev/examples/verso/) ([live](https://verso.zyncbase.dev))

## Authentication & Token Refresh

Use built-in Google Login (`authentication.google` + `createGoogleAuth`) so ZyncBase verifies Google OIDC `id_token`s and issues sessions directly, with no separate auth server or IdP vendor required, and verified `$session.email` and `$session.hd` claims available in `authorization.json`:

```ts
import { createClient, createGoogleAuth } from "@zyncbase/client";

const google = createGoogleAuth({
  url: "/ws",
  clientId: import.meta.env.VITE_GOOGLE_CLIENT_ID,
  onSignIn: () => void client.connect(),
});

const client = createClient({ url: "/ws", auth: google.auth });
const btn = document.getElementById("google-btn")!;

google.onChange((session) => {
  if (!session) {
    client.disconnect();
    void google.renderButton(btn);
  }
});

if (google.user) {
  void client.connect();
} else {
  await google.renderButton(btn);
}
```

For OIDC providers (Clerk, Auth0, Keycloak), pass the provider's token through `auth.tokenProvider`; ZyncBase verifies it against your configured JWKS. After the server signals token expiry, the SDK calls `tokenProvider` and submits the fresh token over the open socket via `authRefresh()`. You can also pass `auth: { anonymous: true }` or a static JWT. Server-only token minting (`mintToken`, `serviceAuth`) lives in `@zyncbase/backend` so this package stays browser-safe.

See [Connection → Google Auth](https://docs.zyncbase.dev/reference/connection/#google-auth-creategoogleauth), [Authentication & Multi-Tenancy](https://docs.zyncbase.dev/guides/auth-and-multitenancy/), [OIDC Provider Configurations](https://docs.zyncbase.dev/guides/auth-and-multitenancy/#oidc-provider-configurations), [Session Security Properties](https://docs.zyncbase.dev/guides/auth-and-multitenancy/#session-security-properties), [Connection → Token Refresh](https://docs.zyncbase.dev/reference/connection/#token-refresh), and [Authorization](https://docs.zyncbase.dev/reference/authorization/).

## ZyncBase Packages

| Package | Role | License | Docs |
| --- | --- | --- | --- |
| [`zyncbase`](https://www.npmjs.com/package/zyncbase) | Server CLI (`zyncbase`, `zyncbase dev`, `zyncbase deploy`) and `zyncbase/dev` runtime | FSL-1.1-ALv2 | [CLI Reference](https://docs.zyncbase.dev/reference/cli/) |
| **`@zyncbase/client`** | Browser-safe client, Google Login, `zyncbase-generate`, React 19, Solid 2, Yjs provider | Apache-2.0 | [Store API](https://docs.zyncbase.dev/reference/store/) |
| [`@zyncbase/backend`](https://www.npmjs.com/package/@zyncbase/backend) | `mintToken`, `serviceAuth`, action workers/dispatchers, Yjs compactor | Apache-2.0 | [Backend API](https://docs.zyncbase.dev/reference/backend/) |
| [`@zyncbase/testing`](https://www.npmjs.com/package/@zyncbase/testing) | Ephemeral test server, auth helpers, waiters, socket fault injection | Apache-2.0 | [Testing Guide](https://docs.zyncbase.dev/guides/testing/) |

## License

Apache License 2.0. See [LICENSE](LICENSE).
