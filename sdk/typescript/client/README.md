<h1><img src="https://raw.githubusercontent.com/mstdokumaci/zyncbase/main/assets/brand/lockup-client-card.svg" alt="ZyncBase - @zyncbase/client" height="72"></h1>

TypeScript client for ZyncBase: realtime store access, subscriptions, presence, and actions over WebSocket.

Full documentation: [docs.zyncbase.dev](https://docs.zyncbase.dev/) ([Store](https://docs.zyncbase.dev/reference/store/) · [Presence](https://docs.zyncbase.dev/reference/presence/) · [Actions](https://docs.zyncbase.dev/reference/actions/) · [React](https://docs.zyncbase.dev/reference/react/) · [Yjs Guide](https://docs.zyncbase.dev/guides/yjs-collaboration/)).

```bash
bun add --exact @zyncbase/client
```

Keep it on the same version as the `zyncbase` server package; both are released
together.

## Quick start

```ts
import { createClient } from "@zyncbase/client";

const client = createClient({
  url: "ws://localhost:3000",
  auth: { anonymous: true },
});

await client.connect();
await client.store.set("users.alice.name", "Alice");
const name = await client.store.get("users.alice.name");
```

`connect()` is single-flight: a second call while connecting joins the same
attempt, and a call when already synced resolves immediately. Call
`disconnect()` first to start a fresh session. It keeps retrying while the
server is unreachable. To give up, pass `connect({ timeoutMs })` or
`connect({ signal })`; either one rejects and disconnects the client. An
already-aborted signal rejects without touching an existing connection. A
fatal failure in the store restore path rejects `connect()` and disconnects
the client; individual subscription or action-registration failures are
dropped or reported without rejecting `connect()`. In a browser, `url` may be
relative (`"/ws"`) when your dev server or proxy forwards `/ws` and
`/auth/ticket` to ZyncBase. Lifecycle callbacks run synchronously; return
promptly, and note that a throwing callback is logged without changing the
connection state.

## Typed schema

Generate types from the same `schema.json` the server boots with. Besides the types, the file exports `schemaVersion`, the schema version it was generated from; compare it with `client.schemaVersion` (or the `schemaChange` event's `{ previousVersion, version }`) to notice a server on a newer major version:

```bash
bunx -p @zyncbase/client zyncbase-generate --schema path/to/schema.json --out src/zyncbase-schema.ts
```

With `@zyncbase/client` installed, bunx runs your installed version, so the
types match the SDK you ship. In `package.json` scripts, call the
`zyncbase-generate` command directly:

```json
{
  "scripts": {
    "types": "zyncbase-generate --schema schema.json --out src/zyncbase-schema.ts"
  }
}
```

React apps can pass `--react <path>` to emit a `"use client"` hooks module
alongside the types:

```bash
bunx -p @zyncbase/client zyncbase-generate --schema path/to/schema.json --out src/zyncbase-schema.ts --react src/zyncbase-bindings.ts
```

The file also exports `AppClient`, the client type bound to your schema, and
`createAppClient`, a `createClient` with the type arguments filled in:

```ts
import { type AppClient, createAppClient } from "./zyncbase-schema";

const client: AppClient = createAppClient({
  url: "ws://localhost:3000",
});

await client.store.set("users.alice.age", 30); // value type checked
await client.store.get("users.alice.age");      // Promise<number | undefined>
await client.store.query("countries", {
  where: { count: { gte: 10 } },
  orderBy: [{ count: "desc" }],
});                                              // rows include id: string
await client.store.queryOne("countries", { where: { count: { gte: 10 } } }); // one row or null
await client.store.queryAll("countries", {       // every page, all rows
  where: { count: { gte: 10 } },
  pageSize: 500,
});

const joined = await client.actions.call("player_join", {
  name: "Alice",
  country_id: 1,
  session_id: "...",
});                                              // joined.user_id is string
await client.presence.set({ status: "active" }); // enum checked (when declared)
```

What is checked: collection names, dot-path and tuple-path fields, `get`/`set`/`create`/`listen` value types, `query`/`subscribe` rows and `getSnapshot()`, `where` fields and operators, single-field `orderBy` clauses, `batch` operations (schema-checked paths, values, and `if` clauses), `increment` numeric leaf fields, action names/params/enums/returns, and presence payloads. Reads include the server-issued `id`, `owner_id`, `created_at`, and `updated_at` (timestamps in microseconds); writes use the schema fields only.

An `AppBatchOperation[]` annotation checks each operation's shape and value, but widens dot-string paths. Inline the array in `store.batch` (or use tuple paths) when you also want the 3-segment path check.

The generated module also exports `AppRowOf<C>`, one `<Collection>Row` alias per collection, and the `enums` and `limits` constants, so app code and UI caps stay tied to `schema.json`:

```ts
import {
  enums,
  limits,
  type AppRowOf,
  type RoomsRow,
} from "./zyncbase-schema";

const row: AppRowOf<"rooms"> = /* a stored row */;
const typed: RoomsRow = row;
const nameMax = limits.store.members.name.maxLength;
const templates = enums.store.rooms.template; // readonly ["retro", "list"]
```

Aliases capitalize each `_`-separated segment and never singularize (`country_chunks` -> `CountryChunksRow`, `countries` -> `CountriesRow`). `enums` and `limits` are `as const`, omit sections with nothing to report, and are omitted entirely when the schema declares none.

Not yet typed: the wire-internal message types — they accept their dynamic shapes.

Generic helpers should be parameterized (`Store<S>`, `ZyncBaseClient<S>`) rather than annotated with the bare fallback types: the typed and permissive surfaces are not mutually assignable, so a `ZyncBaseClient<ZyncBaseSchema>` does not flow into a slot typed `ZyncBaseClient`.

### Regeneration lifecycle

| When | Command |
|---|---|
| Schema changed | `bunx -p @zyncbase/client zyncbase-generate --schema ... --out ...`. Commit the generated file together with `schema.json` and any migration folder (`zyncbase migrate new`); the server applies the change at its next start |
| Local development | add `--watch` to regenerate on save |
| CI | add `--check` — exits non-zero when the checked-in file is stale |

Generated files are the single source of truth for client types; commit them and gate drift with `--check`.

## Server-side helpers

Server-only helpers such as `mintToken` and action-worker lifecycle moved to
[`@zyncbase/backend`](https://docs.zyncbase.dev/reference/backend/). This package stays browser-safe.

## React

React 19 bindings ship in the same package under the `/react` subpath:

```tsx
import { createClient } from "@zyncbase/client";
import {
  ZyncBaseProvider,
  useQuery,
  useListen,
  useSyncStatus,
} from "@zyncbase/client/react";

const client = createClient({ url: "ws://localhost:3000" });

function Tasks() {
  const { data, isLoading, error } = useQuery("tasks", {
    where: { done: false },
  });
  const title = useListen("projects.p1.name");
  const sync = useSyncStatus();
  // ...
}

root.render(
  <ZyncBaseProvider client={client}>
    <Tasks />
  </ZyncBaseProvider>,
);
```

- Hooks: `useQuery`, `useListen`, `useAction`, `usePresence`, `useSyncStatus`,
  and `useClient` — writes go through `useClient()` directly.
- `usePresence(state?)` owns one `client.presence.layer()` per mounted
  component (later mounts win per key) and clears its keys on unmount; outside
  React, use `presence.layer()` directly. `publish` updates immediately and never
  rejects (failures arrive on the client's `error` event).
- `@zyncbase/client/yjs/react` adds `useYjsDocument(documentId, options?)`, which
  owns the `Y.Doc` and provider for one document and reads the client from the
  same `<ZyncBaseProvider>`.
- Pass `onError` to the provider to subscribe to client errors:
  `<ZyncBaseProvider client={client} onError={report}>`.
- The provider never connects; call `await client.connect()` yourself.
- With a generated schema, bind types once for fully typed hooks:
  `const z = createZyncBaseReact<ZyncBaseSchema, ZyncBaseActions, ZyncBasePresence>();`
- React 19 is an optional peer dependency; the core client works without it.

## Yjs

A Yjs persistence/sync provider ships under the `/yjs` subpath. `yjs` is an optional peer dependency, like React: the core client does not install it, and your app supplies the one shared copy. If your app does not already have it:

```sh
bun add yjs
```

Add the three collections to the server schema. Merge `yjsStoreSchema()` from
the package, or copy this JSON:

```json
{
  "yjs_documents": {
    "required": ["compaction_version"],
    "unique": [["slug"]],
    "fields": {
      "slug": { "type": "string", "minLength": 1, "maxLength": 120 },
      "current_snapshot_id": { "type": "string", "minLength": 1, "maxLength": 64 },
      "compacted_through": { "type": "integer", "minimum": 0 },
      "compaction_version": { "type": "integer", "minimum": 0 }
    }
  },
  "yjs_snapshots": {
    "required": ["document_id", "snapshot_id", "compaction_version", "part", "parts"],
    "unique": [["snapshot_id", "part"]],
    "fields": {
      "document_id": { "type": "string", "references": "yjs_documents", "onDelete": "cascade", "indexed": true },
      "snapshot_id": { "type": "string", "minLength": 1, "maxLength": 64 },
      "compaction_version": { "type": "integer", "minimum": 0 },
      "part": { "type": "integer", "minimum": 0 },
      "parts": { "type": "integer", "minimum": 1 },
      "committed": { "type": "boolean" },
      "data": { "type": "bytes" }
    }
  },
  "yjs_updates": {
    "required": ["document_id", "update_id", "part", "parts"],
    "unique": [["update_id", "part"]],
    "fields": {
      "document_id": { "type": "string", "references": "yjs_documents", "onDelete": "cascade", "indexed": true },
      "update_id": { "type": "string", "minLength": 1, "maxLength": 64 },
      "part": { "type": "integer", "minimum": 0 },
      "parts": { "type": "integer", "minimum": 1 },
      "committed": { "type": "boolean" },
      "data": { "type": "bytes" }
    }
  }
}
```

To rename the collections, configure them at the schema root:

```json
"metadata": {
  "zyncbase": {
    "yjs": {
      "collections": {
        "documents": "pages",
        "snapshots": "page_snapshots",
        "updates": "page_changes"
      }
    }
  }
}
```

The roles are `documents`, `snapshots`, and `updates`; omitted roles keep the
SDK names, and those tables must exist too. `yjsStoreSchema({ documents,
snapshots, updates })` returns the matching fragment. `zyncbase-generate` emits
a `yjsCollections` constant with all three resolved names and validates every
resolved table against the SDK fragment: SDK-owned fields must match exactly
(app `metadata` excepted), and the snapshot and update collections cannot add
required fields the SDK does not write. A schema that drifts from the SDK fails
generation instead of breaking at runtime. Pass the generated names to the
provider and the compactor as `collections`. The examples below use the SDK
default names; configured names replace them everywhere.

The awareness cursor is configured the same way: add
`"awarenessPreset": "prosemirror"` under `metadata.zyncbase.yjs`, and the
generator validates `presence.user` against `prosemirrorPresenceSchema` and
emits `yjsAwarenessPreset`. The preset config validates the default client id
field (`yjsClientId`); a custom `clientIdField` is app-owned and must be
declared in addition when using it.

The document header is a normal store row. Create it first, then pass its id to
the provider:

```ts
import * as Y from "yjs";
import { createClient } from "@zyncbase/client";
import { ZyncBaseYjsProvider } from "@zyncbase/client/yjs";

const client = createClient<ZyncBaseSchema>({ url: "ws://localhost:3000" });
await client.connect();

const documentId = await client.store.create("yjs_documents", {
  slug: "notes-demo",
  compaction_version: 0,
});

const doc = new Y.Doc();
const provider = new ZyncBaseYjsProvider(client, documentId, doc, {
  chunkSize: 32 * 1024,
});

provider.on("sync", (synced) => {
  if (synced) bindEditor(doc);
});
provider.on("error", (error) => console.error(error));

await provider.connect();
```

- The provider connects the shared client if needed, but never disconnects it.
  `disconnect()`/`destroy()` only stop this provider.
- The schema above declares the provider fields; add app fields such as `title`
  or `owner_id` to that table before writing them.
- `provider.on("status", ...)`, `"sync"`, `"connection-close"`,
  `"connection-error"`, `"error"`, and `"destroy"` mirror the usual Yjs
  provider surface. `provider.synced` and `provider.connected` are synchronous.
- Pass the document row id. Resolve a slug first if your app routes by name.
- One provider per `Y.Doc`. Multiple documents can share one client.
- A non-retryable write failure (for example `PERMISSION_DENIED`) blocks later
  writes and keeps the failed payload queued. Fix the cause and call
  `flush()` to retry; transient failures retry automatically with backoff.

### React hook

In React, `@zyncbase/client/yjs/react` owns the `Y.Doc` and provider for one document:

```tsx
import { useYjsDocument } from "@zyncbase/client/yjs/react";

const { phase, doc, provider, error } = useYjsDocument(
  pageId || null,
  {
    collections: {
      documents: "pages",
      snapshots: "page_snapshots",
      updates: "page_changes",
    },
    awareness: { namespace: pageNamespace(pageId), preset: "prosemirror" },
  },
);
```

`phase` is the request lifecycle: `"idle"` (no id, paused, or not started),
`"loading"` (first sync pending), `"ready"` (synced), `"reconnecting"` (synced
before, now waiting for a resync after a drop), or `"failed"` (terminal load
failure; `error` is set). `phase === "ready"` means synced;
`phase === "loading"` is initial loading only - a reconnect is `"reconnecting"`,
so an editor gated on `"loading"` stays mounted through a network blip. The raw
connection status is `provider?.status`. `editorDocOf(phase, doc)` applies that
rule: it returns the document for `"ready"` and `"reconnecting"` and `null`
otherwise. Pass `onError` to receive provider errors while the document is
synced (writes, subscriptions, awareness) instead of wiring the provider's
`error` event yourself; errors during reconnect stay in `error`.

The client comes from `<ZyncBaseProvider>` unless you pass `client`. Inline
`collections`/`awareness` objects do not recreate the document; changing the id,
a collection, a numeric option, or the awareness namespace/preset does. A `null`
or empty id keeps the hook idle without a provider. Pass `enabled: false` to
pause: it disconnects the provider, returns `null` handles, and keeps buffered
edits so re-enabling reuses the same document.

### Awareness

Awareness is opt-in. Declare the fields the awareness state uses, then enable the
bridge on the provider; `connect()` switches the client's presence namespace to
`awareness.namespace` automatically:

```ts
const client = createClient({
  url: "ws://localhost:3000",
  presenceNamespace: "doc:" + documentId,
});

const provider = new ZyncBaseYjsProvider(client, documentId, doc, {
  awareness: { namespace: "doc:" + documentId },
});

provider.awareness?.setLocalStateField("user", { name: "Ada", color: "#3366ff" });
const at = Y.createRelativePositionFromTypeIndex(
  doc.getXmlFragment("default"),
  3,
);
provider.awareness?.setLocalStateField("cursor", { anchor: at, head: at });
```

```json
"presence": {
  "user": {
    "yjsClientId": { "type": "integer", "minimum": 0, "maximum": 4294967295 },
    "cursor": {
      "type": "object",
      "fields": {
        "anchor": {
          "type": "object",
          "fields": {
            "type": { "type": "object", "fields": { "client": { "type": "integer" }, "clock": { "type": "integer" } } },
            "tname": { "type": "string" },
            "item": { "type": "object", "fields": { "client": { "type": "integer" }, "clock": { "type": "integer" } } },
            "assoc": { "type": "integer" }
          }
        },
        "head": {
          "type": "object",
          "fields": {
            "type": { "type": "object", "fields": { "client": { "type": "integer" }, "clock": { "type": "integer" } } },
            "tname": { "type": "string" },
            "item": { "type": "object", "fields": { "client": { "type": "integer" }, "clock": { "type": "integer" } } },
            "assoc": { "type": "integer" }
          }
        }
      }
    },
    "user": {
      "type": "object",
      "fields": {
        "name": { "type": "string", "maxLength": 64 },
        "color": { "type": "string", "maxLength": 32 }
      }
    }
  }
}
```

- The provider adds the `yjsClientId` field automatically; every other local
  state key is copied into `presence.user` unless you supply `toPresence` /
  `fromPresence`. Tiptap's caret extension also writes `lastSelection`; declare
  it or filter it out with `toPresence`.
- `preset: "prosemirror"` selects the built-in Tiptap cursor mapping and cannot
  be combined with `toPresence` / `fromPresence`.
- Presence is per user, so two tabs of the same user share one awareness state
  (last writer wins).
- Presence scope is per connection: one awareness-enabled document per client.
  Use another client for another document.
- The provider switches the client's presence namespace on `connect()` and
  leaves it there after `disconnect()` / `destroy()`. Switch it yourself before
  another presence consumer (room presence, typing state) reuses the client.
- Awareness state must be JSON-representable and map to declared presence
  fields. For cursors, store the plain object from
  `Y.createRelativePositionFromTypeIndex`, not the `Uint8Array` from
  `Y.encodeRelativePosition`: `type` and `item` are `{client, clock}` IDs, and
  the schema above mirrors that shape.
- **The cursor format belongs to the editor binding.** Publish positions the
  binding produced, never a character offset. A relative position with none of
  `type`, `tname`, or `item` cannot be resolved, and ProseMirror-backed peers
  (Tiptap included) throw `Unexpected case` when their cursor plugin tries. A
  caret on an empty node often has `type` only.
- Presence merges object leaves. When the selection has no `item`, send explicit
  `null`s for `item.client`, `item.clock`, and `tname`: omission keeps the
  previous position and the caret renders stale. Clear the whole cursor the same
  way when the selection is released.
- `provider.awareness` is `null` when the option is off. The provider
  destroys the awareness instance it creates; a supplied `instance` is yours.

### First-class integration

The header row is the document entity:

- Link app data with a foreign key to `yjs_documents.id`, for example
  `projects.document_id → yjs_documents`, with `onDelete: "cascade"` or
  `"set_null"`.
- Add app fields (`title`, `owner_id`, …) to the `yjs_documents` table.
- List documents with `store.query("yjs_documents", { orderBy: [{ updated_at: "desc" }] })`.
  `updated_at` moves on metadata writes and snapshot commits; it lags text edits
  until the compactor runs. For a live "last edited" value, query the newest
  `yjs_updates` row for the document ordered by `created_at desc`.
- Delete the header to cascade-delete updates, snapshots, and linked app rows.
  Destroy active providers first.

### Sizing

| Option | Default | Keep below |
|---|---|---|
| `chunkSize` | 32 KiB | `security.maxMessageSize` (1 MiB default) |
| `pageSize` | 64 | `security.maxQueryResponseSize` (8 MiB default) |
| `writeDebounceMs` | 150 | — |

Chunking is independent per writer: readers accept snapshots and updates written
with any chunk size. Reads halve `pageSize` and retry on `RESPONSE_TOO_LARGE`.
Small chunks mean more messages and can touch `maxMessagesPerSecond`; large
chunks risk `MESSAGE_TOO_LARGE`.

### Compactor

The compactor folds updates into snapshots on the server side, so it ships in
`@zyncbase/backend/yjs`. See the
[Backend & Dev API (`@zyncbase/backend/yjs`)](https://docs.zyncbase.dev/reference/backend/#zyncbasebackendyjs).

### Operational notes

- Seed content after the first `sync`; the provider persists updates emitted
  after it is constructed.
- Destroy active providers before deleting a document header.

## License

Apache License 2.0 — see [LICENSE](LICENSE).
