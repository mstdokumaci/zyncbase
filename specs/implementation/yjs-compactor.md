# Yjs Compactor

**Source files**: `sdk/typescript/backend/src/yjs/index.ts`, `sdk/typescript/backend/src/yjs/worker.ts`

**Package**: `@zyncbase/backend/yjs`. It reads and writes the chunk format
through the public `ChunkAssembler`, `chunkPayload`, and `parseCommitted` from
`@zyncbase/client/yjs`, so the provider and the compactor share one definition
of the stored layout.

The compactor is a long-running worker that folds `yjs_updates` rows into the
chunked snapshot stored in `yjs_snapshots` and commits the snapshot pointer on
`yjs_documents`. It operates on `Y.Doc` state, so ProseMirror, Tiptap, and other
Yjs editors use the same worker. Apps start it in their server process or an
existing Bun worker and stop it on shutdown.

## Public API

```ts
const compactor = startYjsCompactor(client, options);
await compactor.stop();
```

The app owns the client connection and connects a dedicated service client
first. When `namespaces` is set, the worker calls `client.setStoreNamespace` for
each namespace, so give it a client dedicated to the worker.

## Schema addition

`yjs_documents` gains a required `compaction_version` integer (start at `0`).
It is the compare-and-swap guard for the header commit. The provider ignores it.

`yjs_snapshots` rows also carry the writer's `compaction_version`. It tags the
generation, so cleanup can distinguish a snapshot a writer may still publish
from an older generation. The provider ignores it.

`yjs_updates` and `yjs_snapshots` commit rows carry a `committed` flag. Update
writers create the commit row with `committed = false` before writing parts,
then set it to `true` after all parts exist. Snapshot writers set it to `true`
after writing the parts. A group is readable only when its marker explicitly has
`committed = true`; an absent or `false` flag never seals it. This is the chunk
group's commit gate, not document-level publishing.

`yjs_updates` also has a required `compacted` boolean. Providers write `false`
on every row (marker, data chunks, and marker commit). After a snapshot header
commits, the compactor sets `compacted = true` on the rows covered by that
snapshot, guarded by `if: { compacted: { eq: false } }`.

The invariant is asymmetric:

- `true` means the row is covered by a committed snapshot, so cleanup may
  delete it without a header guard because snapshots are cumulative.
- `false` means coverage has not been confirmed. Because commit and marking are
  separate steps, a false row may still have been included in a recent snapshot.
  Retained false rows are always safe to re-read idempotently.

## Discovery

Per namespace, the worker keeps an in-memory update cursor.

1. Query `yjs_updates` with `created_at > cursor` and `compacted = false`,
   ordered `created_at ASC`, paged by `pageSize`.
2. Collect distinct `document_id` values.
3. Advance the cursor to the last scanned row.
4. Stop at `maxUpdatesPerPass`; schedule the next pass immediately while work
   remains.

On worker start the cursor is `0`, so the first pass scans unmarked retained
updates. Retention bounds that scan. New rows always have a greater
`created_at` and are picked up next pass. Retained `compacted = true` rows do
not wake documents or consume `maxUpdatesPerPass`; cleanup discovers documents
from `yjs_documents`, so retention still runs on idle documents.

Documents that cannot compact yet (incomplete chunk groups, transient errors,
version conflicts, unfinished marking) go into a bounded retry set with
exponential backoff. A document with active incomplete groups stays in the
retry set even after a snapshot is committed; it is cleared only when neither
incomplete groups nor unmarked rows remain. Newly discovered docs are processed
even if a retry entry exists; overflow beyond `maxDocumentsPerPass` is deferred
to the retry set so no discovered document is lost after the cursor advances.

## Per-document pass

1. Read the header and its `compaction_version`.
2. Load the current snapshot from `yjs_snapshots` and apply it to a temporary
   `Y.Doc`. A missing or incomplete pointed-to snapshot retries the document.
3. Page updates where `document_id` matches and `compacted = false`, ordered
   `created_at ASC`. `maxUpdatesPerPass` is a discovery bound, not a
   per-document scan bound.
4. Group rows by `update_id` while paging. Assemble each page as it arrives and
   apply a group as soon as it is complete (single part, or every part plus a
   commit row that explicitly has `committed = true`). Completed groups release
   their chunk bytes immediately; only incomplete groups keep buffers until they
   complete or retention reclaims them. A marker with `committed = false` does
   not complete a group.
5. Committed groups that are still incomplete (a part missing) are retained and
   treated as active regardless of age; committed data is never deleted.
6. Uncommitted groups:
   - older than `updateRetentionMs` → abandoned. If the group has an
     uncommitted marker, remove that marker first with
     `if: { committed: { eq: false } }`. If removal fails, the publisher
     committed first: keep the group and treat it as active for the next pass.
     If it succeeds, the writer's conditional commit can no longer succeed;
     delete the remaining parts. A group with no marker has no publication path.
   - recent → keep and retry the document on the next pass.
7. If no group completed, return skipped with `retry` set when an incomplete
   group remains.
8. Encode `Y.encodeStateAsUpdate`, split with `chunkSize`, write snapshot parts,
   then the commit row with `committed = true`.
9. Commit the header atomically:
   - `current_snapshot_id = new snapshot`
   - `compaction_version = observed + 1`
   - both ops guarded by `if: { compaction_version: { eq: observed } }`
10. On `PRECONDITION_FAILED`, another worker won. Leave the new snapshot chunks
    for cleanup and retry the document.
11. Emit `onCompacted` now, then mark the covered rows:
    - Pack intact groups into batches of at most 400 operations so a group fits
      atomically when possible; each op is a conditional set
      `compacted = true` with `if: { compacted: { eq: false } }`.
    - Split a group larger than 400 rows with its marker row first, then chunks,
      so an interrupted split never exposes a committed marker with missing
      chunks to the `compacted = false` scan.
    - `PRECONDITION_FAILED` during marking is benign (another compactor marked
      a row, or cleanup reclaimed it): the committed snapshot stands, emit no
      error, and retry the document.
    - Non-conflict marking errors propagate through the normal error callback
      and retry.
    - Honor stop between batches; any unmarked rows keep `retry` true.
    - A partial oversized group cannot be reassembled once its marker or first
      chunks are marked; its remaining false rows look markerless and are
      reclaimed by the age-based abandonment path after `updateRetentionMs`.
      This is safe because the snapshot already covers them.

Complete group rows are never deleted by the compaction pass itself.

## Cleanup

A bounded header sweep runs every `cleanupIntervalMs`:

- Delete `yjs_updates` rows where `compacted = true` and
  `created_at < Date.now() * 1000 - updateRetentionMs * 1000`, in plain batches
  of at most 400 removals with no header guard. With `updateRetentionMs: 0`,
  deletion therefore happens on the cleanup schedule rather than inside the
  compaction pass.
- Delete a snapshot generation only when it is not current, is complete (has a
  commit row with `committed = true`), is older than `snapshotRetentionMs`, and
  every row's `compaction_version` is strictly older than the header's version.
- Leave incomplete generations and generations tagged with the current header
  version untouched; a writer may still publish them.
- Batch removals at 400 ops per batch. Each guarded snapshot batch starts with
  a no-op header write comparing both `compaction_version` and
  `current_snapshot_id`; if either changed, the batch is rejected and no rows
  are removed.

## Defaults

| Option | Default |
|---|---|
| `intervalMs` | 30 s |
| `updateRetentionMs` | 24 h |
| `snapshotRetentionMs` | 1 h |
| `cleanupIntervalMs` | 10 m |
| `chunkSize` | 32 KiB |
| `pageSize` | 64 |
| `maxUpdatesPerPass` | 5 000 |
| `maxDocumentsPerPass` | 100 |
| `maxCleanupDocumentsPerPass` | 50 |

`created_at` values are Unix microseconds. Retention cutoffs are computed as
`Date.now() * 1000 - retentionMs * 1000`.

## Tests

- `sdk/typescript/backend/src/yjs/worker.test.ts`: snapshot creation and header
  CAS, compaction while incomplete groups remain, straddling multi-part groups,
  compaction-version conflict retry, benign marking conflict retry, oversized
  marker-first marking and stop/restart recovery, retention cleanup, no rescan of
  retained compacted rows, namespace isolation, cursor resumption, start/stop.
- `tests/e2e/src/test-yjs.ts`: real-server compaction, update cleanup, fresh
  client recovery from the compacted snapshot, and post-compaction editing.
