---
title: "Verso: Collaborative Workspace"
description: "Notion-style nested workspace combining LWW store columns, Yjs CRDT bodies, ProseMirror awareness carets, cascade deletes, and replayable history in Solid 2."
---

# Verso: Collaborative Workspace

**Live demo:** [verso.zyncbase.dev](https://verso.zyncbase.dev) · **Source:** [examples/verso](https://github.com/mstdokumaci/zyncbase/tree/main/examples/verso) · **Stack:** Store · Yjs CRDT · Presence Awareness · Yjs Compactor · Solid 2

Verso is a Notion-style collaborative workspace where pages nest arbitrarily deep, two people edit the same paragraph with live carets, and every page can be replayed from its change log. It runs over one WebSocket with zero extra CRDT or history services.

## What It Proves

Verso stores page trees and titles in `pages`, profiles in `users`, and rich-text CRDT updates and snapshots in `page_changes` and `page_snapshots`. `owner_id` links rows to `users`. The Yjs collections reference `pages` with cascade deletes, so relational metadata and CRDT history share one transactional store:

- **The title is last-write-wins; the body is a CRDT.** Renaming a page is a plain store write (`store.set(["pages", id, "title"], ...)`). Prose goes through Yjs so concurrent edits and offline changes merge automatically on reconnect.
- **One-write cascade deletes:** `pages.parent_id` self-references `pages` with `onDelete: "cascade"`, and both Yjs chunk tables reference `pages` the same way. Deleting a folder removes the entire subtree, every update, and every snapshot in one `remove`.
- **Zero-extra-table history:** Because `page_changes` is already an append-only update log, time-travel replay assembles those rows into a fresh read-only `Y.Doc` with no separate audit table.
- **Live user attribution:** Every row stamps `owner_id` on creation. Verso joins `pages.owner_id` (creator) and the newest `page_changes.owner_id` (last body editor) against a global `users` collection so renaming a profile updates attribution everywhere without a reload.

## Domain-Named Yjs Collections

Instead of generic `yjs_documents` / `yjs_updates` / `yjs_snapshots` tables, Verso maps the Yjs roles onto its own schema names using `metadata.zyncbase.yjs` and enables the built-in ProseMirror cursor preset:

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
  },
  "store": {
    "users": {
      "fields": { "name": { "type": "string", "maxLength": 64 } }
    },
    "pages": {
      "required": ["compaction_version", "title", "position"],
      "unique": [["slug"]],
      "fields": {
        "slug": { "type": "string", "minLength": 1, "maxLength": 120 },
        "compaction_version": { "type": "integer", "minimum": 0 },
        "current_snapshot_id": { "type": "string", "minLength": 1, "maxLength": 64 },
        "title": { "type": "string", "maxLength": 120 },
        "icon": { "type": "string", "maxLength": 8 },
        "parent_id": {
          "type": "string",
          "references": "pages",
          "onDelete": "cascade",
          "indexed": true
        },
        "position": { "type": "number" }
      }
    }
  }
}
```

When you run `zyncbase-generate --solid bindings.ts`, the generator validates every mapped table against `yjsStoreSchema` and `presence.user` against `prosemirrorPresenceSchema`, then emits `yjsCollections` and `yjsAwarenessPreset` so drift fails at build time.

## Awareness Carets & Solid 2 Lifecycle

In `examples/verso/page.tsx`, each open page binds a single `createYjsDocument` accessor from `@zyncbase/client/yjs/solid` and attaches Tiptap core (no framework wrapper) using the ProseMirror awareness preset:

```ts
const yjs = createYjsDocument<ZyncBaseSchema, never, ZyncBasePresence>(
  () => props.page().id,
  () => ({
    collections,
    onError,
    awareness: {
      namespace: pageNamespace(props.page().id),
      preset: yjsAwarenessPreset,
    },
  }),
);

// Track the last body editor from the newest update row.
const changes = createQuery("page_changes", () => ({
  where: { document_id: props.page().id },
  orderBy: [{ created_at: "desc" as const }],
  limit: 1,
}));
```

Because ZyncBase presence merges object leaves, `preset: "prosemirror"` handles explicit `null` clearing for absent cursor positions and excludes Tiptap's `lastSelection` field automatically. Switching pages switches the presence namespace and rebuilds the provider.

In the background, `examples/verso/server.ts` runs `startYjsCompactor` from `@zyncbase/backend/yjs` on a dedicated service connection to fold `page_changes` into `page_snapshots` via `compaction_version` compare-and-swap.

## Replayable History from the Update Log

Verso's History panel (`examples/verso/history-data.ts`) reads the chunked rows from `page_changes` (capped to the 200 newest changes) and reuses `ChunkAssembler` from `@zyncbase/client/yjs`:

```ts
import { ChunkAssembler } from "@zyncbase/client/yjs";

const assembler = new ChunkAssembler();
for (const row of rows) {
  const assembled = assembler.add({ ...row, payloadId: row.update_id });
  if (!assembled) continue;
  // Apply assembled.bytes to an empty Y.Doc and record row.owner_id / row.created_at.
}
```

Dragging the history slider steps through each committed document state labeled with who wrote it. The replay window is bounded by both the 200-row cap and the compactor's `updateRetentionMs` (7 days in the demo).

## Workspace Isolation

`examples/verso/authorization.json` scopes both store and per-page presence namespaces to `$session.workspace`, and restricts profile edits to the row owner:

```json
{
  "namespaces": [
    {
      "pattern": "verso:{workspace}",
      "storeFilter": { "$session.workspace": { "eq": "$namespace.workspace" } },
      "presenceRead": { "$session.workspace": { "eq": "$namespace.workspace" } },
      "presenceWrite": { "$session.workspace": { "eq": "$namespace.workspace" } },
      "presenceSharedWrite": false
    },
    {
      "pattern": "verso:{workspace}:doc:{page}",
      "storeFilter": { "$session.workspace": { "eq": "$namespace.workspace" } },
      "presenceRead": { "$session.workspace": { "eq": "$namespace.workspace" } },
      "presenceWrite": { "$session.workspace": { "eq": "$namespace.workspace" } },
      "presenceSharedWrite": false
    }
  ],
  "store": [
    {
      "collection": "users",
      "read": true,
      "write": { "$doc.owner_id": { "eq": "$session.userId" } }
    },
    { "collection": "pages", "read": true, "write": true },
    { "collection": "page_changes", "read": true, "write": true },
    { "collection": "page_snapshots", "read": true, "write": true }
  ],
  "actions": []
}
```

> [!NOTE]
> The public demo uses claimed identities (`POST /session` mints a JWT for the entered email) and allows everyone in `verso:main` to edit pages. In a real product, verify identity before calling `mintToken` (or point `authentication.jwt.jwksUrl` at your IdP) and tighten page write rules.

## Related Documentation

- [Yjs Collaboration Guide](../guides/yjs-collaboration.md): Schema, `ZyncBaseYjsProvider`, `watchYjsDocument`, awareness carets, and `startYjsCompactor`.
- [Solid API (`@zyncbase/client/solid`)](../reference/solid.md): `createQuery`, `createPresence`, and `createYjsDocument`.
- [Schema Reference](../reference/schema.md): Foreign keys, `onDelete: "cascade"`, and `bytes` fields.
- [Authorization Reference](../reference/authorization.md): Namespace pattern captures and row ownership rules.
