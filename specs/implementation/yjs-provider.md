# Yjs Provider

**Source files**: `sdk/typescript/client/src/yjs/{provider,storage,awareness,prosemirror,document_watch,index}.ts` and `sdk/typescript/client/src/yjs/react/index.ts`

The Yjs provider persists a `Y.Doc` in ZyncBase. Yjs updates are stored as
append-only rows, and a separate compactor folds them into chunked snapshots.

## Data model

Documents are first-class store rows. Other collections can reference
`yjs_documents.id` with a foreign key.

| Collection | Owner | Purpose |
|---|---|---|
| `yjs_documents` | application | One header row per document: slug, app metadata, snapshot commit pointer |
| `yjs_snapshots` | compactor | Chunked compacted `Y.Doc` state |
| `yjs_updates` | providers, compactor | Chunked append-only incremental updates (`compacted` flag written `false` by providers, set `true` by the compactor) |

These are the SDK default names. An app can map each role to another collection with `metadata.zyncbase.yjs.collections` in its schema (see [Schema](../../docs/reference/schema.md)). The rest of this document uses the SDK default names; substitute the app's names when collections are configured.

`yjs_documents` fields:

- `slug` (optional, unique, ≤ 120 chars) — application-facing name.
- `current_snapshot_id` (optional) — commit pointer to the active snapshot generation.
- `compaction_version` (required integer) — compare-and-swap counter owned by the compactor. Apps create headers with `0`; the provider ignores it.
- Apps may add fields such as `title` or `owner_id`.

System fields are structural:

- `yjs_documents.id` is the document identity and FK target.
- `yjs_documents.updated_at` changes when metadata or the snapshot pointer is written.
- `yjs_updates.created_at` orders paging and is the age cutoff for abandonment and retention cleanup.
- `yjs_updates.compacted` (required boolean) — provider writes `false` on every row; the compactor sets `true` after a snapshot commit covers the row.
- Snapshot/update row `id` values are the per-chunk row identities.

`yjs_snapshots` and `yjs_updates` both reference `yjs_documents` with
`onDelete: "cascade"`. Deleting a document header deletes its content.

## Chunk protocol

A logical payload (one update or one snapshot) is stored as one or more rows.
`chunkSize` is the maximum `data` bytes per row.

- Single part: `parts = 1`, `part = 0`, `data` present. Complete immediately.
- Multi part: data rows `part = 0..parts-1`, plus a commit row
  `part = parts` with no `data` and a `committed` flag. Update writers create
  the commit row first with `committed = false`, write the parts, then commit
  it with a conditional write `committed = false → true`. Snapshot writers
  write the commit row with `committed = true` after the parts.
- A payload is complete only when every part exists and the commit row
  explicitly has `committed = true`. There is no default: an absent or `false`
  flag means uncommitted and never seals the payload.
- A failed write attempt requeues its bytes. The next attempt uses a fresh
  payload ID and row IDs; the abandoned rows are ignored until the compactor
  reclaims them.
- Readers accept any chunk size; payloads are self-describing.
- Incomplete payloads are ignored (in-flight or abandoned writers). The
  compactor removes an uncommitted marker before it reclaims the group; after
  that removal, the writer's conditional commit fails and the group cannot
  become visible.

## Snapshot commit protocol (compactor)

1. Load the current snapshot and updates; apply both to a temporary `Y.Doc`.
2. Encode with `Y.encodeStateAsUpdate`.
3. Write `yjs_snapshots` parts, then the commit row with `committed = true`.
4. Atomically set `current_snapshot_id` and increment `compaction_version` on the
   header, guarded by the observed version. **This header write is the commit.**
5. Emit `onCompacted`, then mark covered rows `compacted = true` in conditional
   batches. Marking conflicts are benign; the committed snapshot stands.
6. Delete old snapshot generations and `compacted = true` updates older than the
   retention window on the cleanup sweep.

Never mark or delete rows before step 4. `created_at` is assigned by the server
at commit, so an update that commits after the scan is not part of the snapshot
and remains `compacted = false` for a later pass.

## Provider sync

`connect()`:

1. Ensure the shared client is connected (only when `client.status === "disconnected"`).
2. Subscribe to `yjs_updates` for `document_id`, ordered `created_at desc`,
   `limit: 1`. Awaiting the subscription is the session-readiness barrier.
3. Read the `yjs_documents` header by id. Missing → `YjsDocumentNotFoundError`.
4. Run the sync loop. On success emit `sync(true)` and flush buffered local edits.

Sync loop (up to 3 passes):

1. Read the header; note `current_snapshot_id`.
2. If a snapshot pointer exists and has not been applied in this run, page
   `yjs_snapshots` by `{ document_id, snapshot_id }`, assemble, and apply.
   An incomplete snapshot re-reads the header: if the pointer moved, retry;
   otherwise fail as corrupt.
3. Page `yjs_updates` for the document, ordered `created_at asc`, and apply
   complete updates with the provider as the Yjs origin. Reads do not filter by
   `compacted`, so retained compacted rows and a chunked write that straddles a
   compaction boundary still reach a complete payload. Yjs makes
   already-compacted duplicates a no-op.
4. Re-read the header. If either pointer changed, repeat so a compaction that
   landed mid-sync cannot hide rows it deleted. Applying a newer snapshot is a
   Yjs no-op for content already present.

The subscription callback receives the SDK's full materialized view each
delivery. `seenRowIds` (bounded) prevents reprocessing, and `applied` update
IDs (bounded) prevent re-applying payloads. Evicting either is safe because
Yjs updates are idempotent.

On client reconnect, the SDK replays subscriptions with a fresh snapshot.
The provider then reruns the sync loop and re-reads the document snapshot,
because updates written while offline may already have been compacted away.
`active` is true for that whole span (including retries) and becomes false only
after `disconnect()`, `destroy()`, or a load failure that cannot retry.

## Local writes

`doc.on("update")` buffers updates whose origin is not a provider instance.
After `writeDebounceMs`, pending updates are merged with `Y.mergeUpdates` and
written as one payload. Writes are serialized and one row per message is sent:
batching all chunks would recreate the oversized message that chunking avoids.

Retryable failures requeue the merged bytes and retry with exponential backoff.
Every attempt creates a fresh update ID and row IDs; no partial resume, because
an uncertain timeout may or may not have committed and the compactor may
already have reclaimed the failed attempt. A non-retryable failure also
requeues the bytes and sets a write-blocked state: later Yjs deltas queue
instead of being written past the failed predecessor. The application calls
`flush()` after fixing the cause to retry the retained payload; if it still
fails, the block stays. Partial rows from an interrupted attempt remain but are
ignored by readers until the compactor cleans them up.

Multi-part writes create the uncommitted commit marker first, then the parts,
then commit the marker with a conditional write. If the compactor removes an
abandoned marker first, that conditional commit fails. The provider requeues
the merged bytes and retries with a new update ID and marker, so the local
update is not lost.

`flush()` forces the debounce and returns the current drain promise. It rejects
when the provider is disconnected, a drain loses the connection with unwritten
bytes, or a write fails. Terminal write failures are retried by `flush()`;
transient failures are reported and continue on automatic backoff.

When a drain loses the connection mid-flight, it rejects rather than resolving
with bytes still queued. The bytes remain buffered and the reconnect path
resumes draining. The post-drain reschedule requires a connected client and no
active write block, so an offline drain cannot spin.

## Awareness

Awareness is opt-in through the provider's `awareness` option. It maps a
`Y.Doc`-scoped `Awareness` instance onto the connection's `presence.user`
record; awareness state is ephemeral and never touches SQLite.

```ts
const provider = new ZyncBaseYjsProvider(client, documentId, doc, {
  awareness: { namespace: "doc:123" },
});
const at = Y.createRelativePositionFromTypeIndex(doc.getXmlFragment("default"), 3);
provider.awareness?.setLocalStateField("cursor", { anchor: at, head: at });
```

`awareness.namespace` is required. `connect()` switches the shared client to it
(`client.setPresenceNamespace`) before the bridge starts; a rejected switch
(`NAMESPACE_SWITCH_REJECTED`, `NAMESPACE_UNAUTHORIZED`) fails `connect()`, emits
`error`, and reports `disconnected`. Presence scope is per connection, so one
client bridges one document; another document needs another client (with another
presence namespace). A namespace changed outside the provider pauses the bridge
once and reports it; `disconnect()` followed by `connect()` restores it. After
`disconnect()` or `destroy()` the client stays in the document namespace, so
switch it before another presence consumer reuses the client. The provider
creates the `Awareness` instance unless `instance` is supplied, and destroys
only the instance it owns.

**Field mapping.** The provider writes the client id field (`yjsClientId` by
default) and, by default, copies every other local state key into
`presence.user`. The presence schema must therefore declare an integer client
id field plus every awareness key the app publishes (for example `cursor` and
`user` object fields with their own sub-fields). `prosemirrorPresenceSchema`
from `@zyncbase/client/yjs` declares the fields the cursor preset reads and
writes; the schema-side configuration is in [Schema](../../docs/reference/schema.md).

`toPresence` and `fromPresence` override the mapping; `toPresence` returns the
complete desired presence state, not a partial patch. Removed keys are sent as
leaf `null`s; the client id is cleared when the local state becomes `null`. The
SDK README carries a complete copy-paste schema example.

`preset: "prosemirror"` selects the built-in Tiptap cursor mapping in
`prosemirror.ts` and cannot be combined with `toPresence`/`fromPresence`. It
normalizes both cursor ends to `{ type, tname, item, assoc }` with explicit
`null` leaves, drops a position carrying none of `type`/`tname`/`item`, and
strips `null` user leaves on the way back. `cursorToPresence` and
`cursorFromPresence` are exported from `@zyncbase/client/yjs` for bindings that
need the shape.

**Cursor state belongs to the binding.** The bridge transports awareness values
as JSON and never interprets them: only the editor binding that produced a
cursor can resolve it. Publish positions the binding produced, never a character
offset. A relative position carrying none of `type`, `tname`, or `item` cannot be
resolved, and ProseMirror-backed bindings (Tiptap included) throw
`Unexpected case` from their cursor plugin when they read one; a caret on an
empty node is the common source of such a position. Because presence merges
object leaves, every cursor write carries the complete position and clears the
absent leaves (`type.*`, `item.*`, `tname`) with `null`, or a previous position
survives the merge and renders stale.

**Synchronization.**

- A local awareness update (`origin === "local"`) sends the full mapped
  top-level fields. Presence broadcasts are sparse and the SDK merges them
  shallowly, so nested objects are always sent whole.
- A presence subscription snapshot is the remote source of truth. Each entry
  with a valid client id is applied as an awareness state with a fabricated
  clock (the receiver's clock + 1); entries missing from the snapshot and
  entries without a client id are removed. Unchanged states only refresh the
  awareness `lastUpdated` timestamp so the 30 s timeout does not drop them.
- The awareness heartbeat (local renewal every 15 s) is the presence heartbeat;
  no additional timer exists.
- `stop()` clears the fields this bridge published, removes remote states and
  unsubscribes. Transport loss pauses the bridge; reconnect republishes the
  local state and reconciles the fresh snapshot.
- Presence failures are reported through the client's `error` event and do not
  fail document sync.
- Only one awareness-enabled provider may be active per client.

**Limits.** Presence is keyed by user: two tabs of the same user collapse to one
awareness state and the last writer wins. Awareness state must be
JSON-representable and map to declared presence fields; arrays and bytes are not
presence field types. Store the plain object from
`Y.createRelativePositionFromTypeIndex`, not the `Uint8Array` from
`Y.encodeRelativePosition`: `type` and `item` are `{client, clock}` IDs, and the
presence schema has to mirror that shape or the bridge drops the reference.

## Sizing

| Option | Default | Server limit |
|---|---|---|
| `chunkSize` | 32 KiB | `security.maxMessageSize` (1 MiB default) per write message |
| `pageSize` | 64 | `security.maxQueryResponseSize` (8 MiB default) per read |
| `writeDebounceMs` | 150 | — |

Reads halve `pageSize` and retry on `RESPONSE_TOO_LARGE`. If `pageSize` reaches
1 and the read still fails, `chunkSize` is too large for the configured limit.

Small chunks increase message count and can touch `maxMessagesPerSecond`;
large chunks risk `MESSAGE_TOO_LARGE` and reduce headroom for row overhead.

## Operational requirements

- The application creates the document header before constructing the provider.
- The provider uses the shared client; applications own the client lifecycle.
- Keep the store namespace stable while a provider is active.
- Destroy active providers before deleting the document header. Cascade delete
  removes snapshots, updates, and app rows referencing the document.
- The compactor's `updateRetentionMs` controls how long update rows remain in
  the SDK's materialized subscription view.

## Tests

- `sdk/typescript/client/src/yjs/storage.test.ts`: chunk split/assembly edge cases.
- `sdk/typescript/client/src/yjs/provider.test.ts`: lifecycle, snapshot and history
  paging, snapshot plus retained compacted updates, a chunked update straddling
  a snapshot boundary, `compacted: false` on written rows, multi-part commit
  gating, write retry/chunking, header re-read race, reconnect snapshot reload,
  connection isolation, and the opt-in awareness lifecycle.
- `sdk/typescript/client/src/yjs/awareness.test.ts`: local mapping and leaf clearing,
  remote state application and removal, timeout refresh, namespace pause/resume,
  ProseMirror preset normalization and round-trip, and one-bridge-per-client.
- `sdk/typescript/client/src/yjs/document_watch.test.ts`: `watchYjsDocument` phases
  (loading, ready, reconnecting, failed, idle), notifications only on change and
  superseded by a nested change, load errors vs. errors while synced, pause/resume
  keeping the document, buffered edits, and a retryable error non-terminal,
  disabled creation, dispose, and `editorDocOf`.
- `sdk/typescript/client/src/yjs/react/hooks.test.ts`: `useYjsDocument` wiring only:
  context and explicit-client resolution, idle/null/disabled documents, option
  stability, no previous document after an id or option change, resuming without
  an idle render, the latest `onError`, unmount, and StrictMode remount.
- `tests/e2e/src/test-yjs.ts`: real-server cross-client sync, forced chunking,
  seeded snapshot recovery, slug lookup, system fields, and cascade delete.
  It also imports the emitted package and checks shared `ZyncBaseError`
  identity, retryable/oversized-error recognition across entry points, `yjs`
  remaining external, and the `yjs/react` bundle importing the package entries
  instead of duplicating the shared context or error class. Awareness sync,
  update, clear, and rejoin run against the real server.

## Framework bindings and package split

`watchYjsDocument` (`document_watch.ts`, exported from `@zyncbase/client/yjs`)
owns the `Y.Doc`, the provider, and the phase derivation.
`@zyncbase/client/yjs/react` exposes `useYjsDocument(documentId, options?)`, an
adapter that creates and disposes one watch per option identity; the hook
contract lives in [React API](../../docs/reference/react.md). The bundle is
built with `react`, `yjs`, `@zyncbase/client`, `@zyncbase/client/react`, and
`@zyncbase/client/yjs` external, and its relative imports of `../../react` and
`../index` are rewritten to those package specifiers. A single runtime copy of
`SharedClientContext`, `ZyncBaseYjsProvider`, and `ZyncBaseError` is what lets a
generated `<ZyncBaseProvider>` serve the Yjs hook. `scripts/build.ts` enforces
that layout; the E2E package check fails if a local `createContext(` definition
or a duplicated `ZyncBaseError` class reappears in the bundle.

`@zyncbase/client/yjs/solid` exposes `createYjsDocument`.
`createYjsDocument` takes accessors for the document id and the options.
It returns an accessor for the document state.
The Solid binding is a thin adapter over the same `watchYjsDocument`.
See [Solid API](../../docs/reference/solid.md).
