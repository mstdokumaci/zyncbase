---
title: Yjs Collaboration
description: End-to-end collaborative editing with @zyncbase/client/yjs, React useYjsDocument, ProseMirror/Tiptap awareness cursors, and @zyncbase/backend/yjs compaction.
---

# Yjs Collaboration

ZyncBase ships a Yjs persistence and sync provider (`@zyncbase/client/yjs`), a React lifecycle hook (`@zyncbase/client/yjs/react`), and a server-side update compactor (`@zyncbase/backend/yjs`) layered directly on top of Store and Presence.

`yjs` (`^13.6.0`) is an optional peer dependency so apps that do not use Yjs pay zero bundle cost:

```sh
bun add yjs
```

## 1. Declare the Yjs Schema Collections

Yjs documents store state across three namespaced collections: document headers (`documents`), chunked snapshots (`snapshots`), and chunked incremental updates (`updates`). Merge `yjsStoreSchema()` when generating schemas, or copy the default tables into `schema.json`:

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

### Custom Collection Names & Metadata Validation

To use custom table names (such as `pages`, `page_snapshots`, `page_changes`), declare `metadata.zyncbase.yjs` at the root of `schema.json`:

```json
{
  "metadata": {
    "zyncbase": {
      "yjs": {
        "collections": {
          "documents": "pages",
          "snapshots": "page_snapshots",
          "updates": "page_changes"
        },
        "awarenessPreset": "prosemirror"
      }
    }
  }
}
```

- Omitted roles keep the default names (`yjs_documents`, `yjs_snapshots`, `yjs_updates`), and those tables must exist.
- `zyncbase-generate` validates every mapped table against `yjsStoreSchema` (and `presence.user` against `prosemirrorPresenceSchema` when `awarenessPreset: "prosemirror"` is set). It emits `yjsCollections` **only** when `metadata.zyncbase.yjs.collections` is declared and `yjsAwarenessPreset` **only** when `metadata.zyncbase.yjs.awarenessPreset` is declared. Omit `collections` when using the default table names, and pass `preset: "prosemirror"` directly if `awarenessPreset` is not declared in metadata.
- Snapshot and update collections must not add required fields that the SDK does not write.

## 2. Connect the Provider (`ZyncBaseYjsProvider`)

Create or resolve the document header row first, then pass its `id` to `ZyncBaseYjsProvider`:

```ts
import * as Y from "yjs";
import { createClient } from "@zyncbase/client";
import { ZyncBaseYjsProvider } from "@zyncbase/client/yjs";
import { type ZyncBaseSchema } from "./zyncbase-schema";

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

Key provider semantics:

- `provider.connect()` connects the shared `client` if needed, while `disconnect()` / `destroy()` only stop this provider.
- One provider per `Y.Doc`; multiple documents can share one `client`.
- Seed initial document content **after** the first `sync` event (the provider persists updates emitted after construction).
- `provider.on("status" | "sync" | "connection-close" | "connection-error" | "error" | "destroy")` mirrors standard Yjs provider events; `provider.synced` and `provider.connected` are synchronous getters.
- A non-retryable write failure (such as `PERMISSION_DENIED`) pauses later writes and keeps the failed payload queued; fix the cause and call `provider.flush()` to retry. Transient errors retry with backoff automatically.

## 3. React Integration (`useYjsDocument`)

`@zyncbase/client/yjs/react` manages the `Y.Doc` and `ZyncBaseYjsProvider` lifecycle for a component:

```tsx
import { editorDocOf, useYjsDocument } from "@zyncbase/client/yjs/react";

function PageEditor({ pageId }: { pageId: string | null }) {
  const { phase, doc, provider, error } = useYjsDocument(pageId, {
    // Pass `collections: yjsCollections` when metadata.zyncbase.yjs.collections is declared.
    awareness: pageId
      ? {
          namespace: `page:${pageId}`,
          // Or `preset: yjsAwarenessPreset` when metadata.zyncbase.yjs.awarenessPreset is declared.
          preset: "prosemirror",
        }
      : false,
  });

  const activeDoc = editorDocOf(phase, doc);
  // Render editor when activeDoc is non-null (stays mounted across reconnects)
}
```

- `phase` transitions through `"idle"` | `"loading"` | `"ready"` | `"reconnecting"` | `"failed"`.
- `editorDocOf(phase, doc)` returns `doc` for both `"ready"` and `"reconnecting"`, keeping the editor mounted through brief network drops.
- Pass `enabled: false` (or a `null`/empty `documentId`) to pause without destroying buffered edits.
- Do **not** destroy `doc` or `provider` manually; `useYjsDocument` owns their lifetime. See [React API → Yjs Hook](../reference/react.md#yjs-hook-zyncbaseclientyjsreact) for full option details.

## 4. Awareness & ProseMirror / Tiptap Cursors

Awareness is opt-in and bridges Yjs awareness state onto ZyncBase's Presence tier. `provider.connect()` automatically switches the client's presence namespace to `awareness.namespace`.

```ts
const provider = new ZyncBaseYjsProvider(client, documentId, doc, {
  awareness: { namespace: "doc:" + documentId },
});

provider.awareness?.setLocalStateField("user", { name: "Ada", color: "#3366ff" });
const at = Y.createRelativePositionFromTypeIndex(doc.getXmlFragment("default"), 3);
provider.awareness?.setLocalStateField("cursor", { anchor: at, head: at });
```

Declare the matching fields in `schema.json` under `presence.user`:

```json
{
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
}
```

Important awareness constraints:

- **Cursor format:** Publish relative positions produced by the editor binding (`Y.createRelativePositionFromTypeIndex` plain `{ type, tname, item, assoc }` objects, not `Uint8Array` from `Y.encodeRelativePosition` and never character offsets). ProseMirror/Tiptap caret plugins throw `Unexpected case` on unresolvable positions.
- **Explicit `null`s on merge:** Because ZyncBase presence merges object leaves, clear absent `item.client`, `item.clock`, and `tname` (or released selections) with explicit `null`s; `preset: "prosemirror"` handles this mapping and `lastSelection` filtering automatically. (`preset` cannot be combined with custom `toPresence` / `fromPresence`.)
- **One awareness doc per client:** Presence is per user per namespace; `provider.connect()` switches the connection's `presenceNamespace` and leaves it there after `disconnect()` / `destroy()`, so switch it manually before reusing that client for non-document presence.

## 5. First-Class Document Integration & Sizing

Treat the `yjs_documents` (or custom `documents`) row as your domain entity:

- Add app fields (`title`, `owner_id`, etc.) directly to the documents table, and link related collections via `references` with `onDelete: "cascade"` or `"set_null"`.
- Destroy active providers before deleting a document header (which cascades to snapshots and updates).
- `yjs_documents.updated_at` moves on metadata edits and snapshot compaction commits; for a live "last edited" timestamp while typing, query the newest `yjs_updates` row ordered by `created_at desc`.

| Option | Default | Keep Below |
|---|---|---|
| `chunkSize` | 32 KiB | `security.maxMessageSize` (1 MiB default) |
| `pageSize` | 64 | `security.maxQueryResponseSize` (8 MiB default) |
| `writeDebounceMs` | 150 | — |

Readers accept chunks written with any `chunkSize`, and halve `pageSize` automatically on `RESPONSE_TOO_LARGE`.

## 6. Server-Side Compaction (`@zyncbase/backend/yjs`)

Run `startYjsCompactor` in your backend process with a dedicated service client so incremental `yjs_updates` are periodically folded into `yjs_snapshots` and old rows are pruned:

```ts
import { serviceAuth } from "@zyncbase/backend";
import { startYjsCompactor } from "@zyncbase/backend/yjs";
import { createClient } from "@zyncbase/client";
import { type ZyncBaseSchema } from "./zyncbase-schema";

const compactorClient = createClient<ZyncBaseSchema>({
  url: process.env.ZYNCBASE_URL ?? "ws://localhost:3000",
  auth: serviceAuth({
    secret: process.env.ZYNCBASE_SERVICE_SECRET!,
    sub: "service:compactor",
  }),
});
await compactorClient.connect();

const compactor = startYjsCompactor(compactorClient, {
  // Pass `collections: yjsCollections` when metadata.zyncbase.yjs.collections is declared.
  namespaces: () => activeNamespaces(),
  intervalMs: 30_000,
  updateRetentionMs: 24 * 60 * 60_000,
  snapshotRetentionMs: 60 * 60_000,
});

// On shutdown:
await compactor.stop();
```

- Commits each snapshot and advances the watermark via `compaction_version` compare-and-swap, so running multiple compactor instances is safe.
- Always initialize `compaction_version` to `0` when creating new document header rows.
- See [Backend & Dev API → `@zyncbase/backend/yjs`](../reference/backend.md#zyncbasebackendyjs) for every compactor option.
