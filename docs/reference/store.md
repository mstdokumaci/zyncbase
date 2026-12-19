---
title: Store API
description: Durable path-based CRUD, filtered live subscriptions, conditional writes, atomic increments, and atomic batches.
---

# Store API Reference

The Store API handles durable, synchronized data. Values are validated against [Schema](./schema.md), saved by the server, and synchronized to subscribed clients.

Store methods require a ready store scope. `client.connect()` and `client.setStoreNamespace(namespace)` resolve only after the server has resolved the namespace and internal `users.id`. Data operations (`get`, `set`, `remove`, `increment`, `create`, `query`, `batch`) issued before that point fail with `SESSION_NOT_READY`. Subscription registrations (`listen`, `subscribe`) are the exception: they are queued and dispatched when the session becomes ready (see [Subscription Lifecycle](#subscription-lifecycle)).

Mutating methods (`set`, `remove`, `increment`, `create`, `batch`) resolve when the write commits and reject on failure. A read issued after a write resolves observes that write unless a later write to the same field has superseded it. With default optimistic writes, subscription callbacks may include pending values before commit; use the callback's `pending` marker to distinguish them from committed state ([Optimistic Writes](#optimistic-writes)).

---

## Direct Path Access (CRUD)

Target specific items or properties using dot-notation or arrays.

There are strict rules on what you can write based on the depth of the path:

| Path Target | Depth | Allowed Operations | Behavior |
| :--- | :--- | :--- | :--- |
| **Collection** (`'users'`) | `1` | `create`, `query`, `get`, `subscribe` | **Append-only for writes.** You cannot `set` or `remove` an entire collection. You cannot use `listen` on a collection. Use `subscribe` instead. |
| **Document** (`'users.u1'`) | `2` | `get`, `set`, `remove`, `listen` | **Full CRUD**. `set` upserts the document, `remove` deletes it. |
| **Field** (`'users.u1.name'`) | `3` | `get`, `set`, `listen` | **Updates only**. To clear a field, `set` it to `null`. `remove` is forbidden. |

### `store.create(collection, value, options?)`
Creates a new document within a collection. The SDK generates a canonical lowercase UUIDv7 string and calls `set` under the hood.

```typescript
const id = await client.store.create('elements', { type: 'rect', x: 10 })
```

**Required Field Validation**: The SDK performs early validation before sending the request. If any required fields (as defined in the schema) are missing from `value`, the call throws `SCHEMA_VALIDATION_FAILED` with `details: { missingFields: [...] }`. Field names in the error use dot notation (e.g., `address.city`) for readability. Note: `store.set` does not perform this validation since it supports partial updates.

**Returns**: `Promise<string>` resolving to the generated ID after the create commits.

Custom document IDs are also supported when supplied in the path directly, but they must match the strict short-ID grammar: `[a-z0-9_-]{1,24}`.

Document IDs are unique per collection across all namespaces. A `set` whose ID already exists in another namespace fails with `UNIQUE_CONSTRAINT_VIOLATED`. Short IDs are global, so use `store.create` (UUIDv7) for namespaced data.

### `store.get(path)`
Read a committed value from the state tree; the client's pending writes are not applied.
```typescript
const element = await client.store.get('elements.rect-1')
```
**Returns** (varies by path depth):
- **Array of Objects**: If the path points to a collection (e.g., `client.store.get('users')` -> `Array<User>`)
- **Single Object**: If the path points to a specific document (e.g., `client.store.get('users.u1')` -> `User`). The return value is `null` if the document does not exist.
- **Field value**: If the path points to a specific field (e.g., `client.store.get('users.u1.name')` -> `string`). The value can be a scalar, an array, an object, or a `Uint8Array` (bytes field). The return value is `undefined` if the document does not exist. The call throws `FIELD_NOT_FOUND` if the document exists but the field does not.

### `store.set(path, value, options?)`
Write a value or upsert a document.

A document-level `set` is a partial upsert: on an existing row, fields you omit keep their stored values. Creating a row this way still needs the schema's required fields (use `create` for that). A nested object you do provide merges leaf by leaf: each provided leaf replaces its stored value, and omitted nested leaves keep theirs. To clear a leaf, see Clearing Fields.

**Path Constraints**: Must target a **Document** (depth 2) or a **Field** (depth 3). Targeting a collection (depth 1) throws an error.
**Clearing Fields**: To remove a field, `set` it to `null`. This triggers schema validation to ensure the field is not required. `set` at an object namespace (for example `'users.u1.address'`) clears every leaf beneath it in one row update; `set` at a leaf clears only that field. A required leaf anywhere under the namespace rejects the whole write with `SCHEMA_VALIDATION_FAILED`.
**Typed Arrays**: For schema fields with `type: "array"`, values are normalized to canonical sorted unique form before persistence and returned in canonical form on reads.
**Binary data**: For schema fields with `type: "bytes"`, pass and receive `Uint8Array` values in TypeScript.

```typescript
// Upsert a full document. ID is extracted from path if needed.
await client.store.set('users.u1', { name: 'Alice', status: 'active' })

// Update a specific field
await client.store.set('users.u1.status', 'offline')

// Write binary data
await client.store.set('files.f1', { data: new Uint8Array([1, 2, 3, 4]) })

// Clear an optional field (instead of remove)
await client.store.set('users.u1.address', null)

// Typed array field is canonicalized as sorted set
await client.store.set('tasks.t1.tags', ['backend', 'urgent', 'backend'])
// Stored/read as: ['backend', 'urgent']
```

**Conflict Resolution**: Server-Time Last-Write-Wins (LWW) at the field level.

**Conditional Writes**: Pass `if` to make the write a compare-and-set on the existing row. It uses the query `where` grammar and is evaluated against the pre-update value. It cannot be empty or unconditional, may contain at most 32 conditions, and cannot include sorting or pagination. A conditional `set` is **update-only**: on a missing row it rejects with `PRECONDITION_FAILED` and does not create. The session must be able to read the row. The same `if` rules apply to `remove`, `increment`, and each batch operation.

```typescript
await client.store.set('accounts.a1.balance', 900, {
  if: { balance: { eq: 1000 } },
})
```

**Outcome**: Resolves when the writer commits the write, including a no-op. Rejects with `ZyncBaseError` when the server refuses the write (`details.phase: "accept"`) or the writer rejects it (`details.phase: "write"`). If no outcome arrives within `writeTimeoutMs` (default 30 s), it rejects with `TIMEOUT`; the write may still commit.

**State Propagation**: The write shows in the client's own subscriptions and listens synchronously, marked pending, unless it has `if` or `optimistic: false` ([Optimistic Writes](#optimistic-writes)). Committed state arrives through subscription updates; once the promise resolves, the client's subscriptions show the committed value.

**Error Handling**: Every failure rejects the promise and is also emitted on `client.on('error')`; an un-awaited write does not raise an unhandled rejection. See [Error Handling](./errors.md#error-propagation). A failed `if` rejects with `PRECONDITION_FAILED` (`state`, non-retryable); the application may retry after re-reading.

**Uniqueness**: Writes that collide with a schema-declared unique constraint (see [Schema](./schema.md#unique-constraints)) are rejected with `UNIQUE_CONSTRAINT_VIOLATED` (`validation`, non-retryable).

**Returns**: `Promise<void>`

### `store.remove(path, options?)`
Deletes an entire document.

**Path Constraints**: Must target a **Document** (exactly depth 2). Targeting a collection (depth 1) or a field (depth 3) throws an error. To remove a field, use `store.set(path, null)`. With a generated schema, a dot-string path with a third segment is also rejected at compile time.

```typescript
await client.store.remove('elements.rect-1')

// Delete only if the stored row still matches.
await client.store.remove('locks.l1', {
  if: { owner_id: { eq: 'u1' } },
})
```

**Outcome**: Same as `store.set`. Deleting a missing document without `if` is success/no-op; with `if`, a missing document rejects with `PRECONDITION_FAILED`.

**Error Handling**: Same as `store.set`.

**Returns**: `Promise<void>`

### `store.increment(path, by, options?)`
Atomically add `by` to an integer field. Resolves when the increment commits.

**Path Constraints**: Must target a **Field** (depth 3). The field must be an integer, must not be a system field, must not have an `enum` constraint, and must not participate in a unique constraint. With a generated schema, only numeric leaf fields are accepted at compile time.

`by` must be a non-zero integer.

**Semantics**: The increment and its validation happen as one write. The operation rejects with `PRECONDITION_FAILED` if the row is missing, the value is null, arithmetic overflows, or the result violates the field's `minimum` or `maximum`. Use `if` to make the increment conditional on the current row.

```typescript
// Atomic decrement; fails if the balance would go below 100.
await client.store.increment('accounts.a1.coins', -100, {
  if: { coins: { gte: 100 } },
})
```

**Returns**: `Promise<void>`. The new value is delivered by the subscription; perform a `get` if the caller needs to report the value now.

> [!WARNING]
> Increments are not idempotent. A manual retry after an ambiguous connection failure or `TIMEOUT` may apply twice. See [Retry Policy](./errors.md#retry-policy).

### `store.listen(path, callback, controls?)`
Listen to real-time updates at a specific path.
The path must name a document or a field.
A collection path throws `INVALID_PATH` synchronously.
To watch a collection, use `store.subscribe` instead.
```typescript
const element = client.store.listen('elements.rect-1', (value, { pending }) => {
  render(value, pending)
})

await element.ready // the initial value has been delivered

// Synchronous read of the current value — no round trip
const current = element.getSnapshot()

element.unlisten()
```

**Callback receives**:
- **Object** for a document path. The value is `null` if the document does not exist.
- **Field value** for a field path. The value can be a scalar, an array, an object, or a `Uint8Array` (bytes field). The value is `null` if the document does not exist or the field is absent from the document.

The second argument is `{ pending: boolean }`: whether the value shows a write not committed yet ([Optimistic Writes](#optimistic-writes)).

`controls` takes an optional `signal` and `onError` ([handle controls](#handles-and-ready)).

**Returns** the `ListenHandle` synchronously; registration starts at once:

- `unlisten(): void`: detaches this consumer; its callback stops firing synchronously ([teardown contract](#teardown-and-the-grace-window)).
- `getSnapshot(): JsonValue | undefined`: last value delivered to callbacks for this path ([snapshot contract](#snapshots)).
- `isPending: boolean`: whether that value shows a write not committed yet.
- `ready: Promise<void>`, `disposed: boolean`, `error: ZyncBaseError | null`: registration state ([handles and `ready`](#handles-and-ready)).

The callback delivers the initial value and each change to the observed value. For a field path, a delta that leaves the projected value deep-equal (for example, a write to a sibling field of the listened document) is not delivered. Document-level listens deliver each updated record.

---

## Query API (Path Filtering)

For filtering, sorting, and searching through data collections.

### When to use
- Form validation (checking existence)
- Server-side rendering (initial load)
- Filtered real-time subscriptions

### `store.query(collection, options)`
Execute a one-off query (non-real-time). Like `get`, it returns committed state only; the client's pending writes are not applied.

```typescript
const users = await client.store.query('users', {
  where: { age: { gte: 18 }, status: { eq: 'active' } },
  orderBy: [{ created_at: 'desc' }],
  limit: 50
})

// Load next page using the attached cursor
if (users.nextCursor) {
  const nextPage = await client.store.query('users', {
    after: users.nextCursor,
    limit: 50
  })
}
```

`collection` names the collection to query. `options` follows the filter, sort, and pagination grammar in [Query Language](./query-language.md).

**Returns**: `Promise<Array & { nextCursor: string | null }>` - A standard JavaScript Array with an additional `nextCursor` property.

Store `created_at` and `updated_at` values are Unix microseconds; convert to a JavaScript `Date` with `new Date(value / 1_000)`.

### `store.queryOne(collection, options?)`
Returns the first matching committed row, or `null`. It accepts the same filter and sort options as `query`, without `limit` or `after`; it always requests one row.

```typescript
const room = await client.store.queryOne('rooms', { where: { code: 'ABC123' } })
if (room === null) throw new Error('room not found')
```

### `store.queryAll(collection, options?)`
Fetches every matching committed row by following cursor pages. It accepts `query`'s filter and sort options (without `limit`/`after`) plus:

- `pageSize` (`1..10_000`, default `1_000`) - rows requested per page. When the server answers `RESPONSE_TOO_LARGE`, the client halves the page size and retries the same cursor.
- `maxRows` (default `Infinity`) - safety cap. When more rows exist beyond it, the call rejects with `RESOURCE_EXHAUSTED` instead of truncating silently.
- `signal` (`AbortSignal`) - cancels pagination. The call rejects with the signal's reason and does not emit on `client.on('error')`.

```typescript
const tasks = await client.store.queryAll('tasks', {
  where: { done: false },
  orderBy: [{ created_at: 'asc' }],
  pageSize: 500,
  maxRows: 50_000,
  signal: AbortSignal.timeout(5_000),
})
```

Pagination is not snapshot-isolated: each page reads committed state when it runs, so concurrent writes can shift results between pages, exactly as with manual `query` pagination.

### `store.subscribe(collection, options, callback, controls?)`
Subscribe to filtered query results (real-time).

```typescript
const tasks = client.store.subscribe('tasks', {
  where: { status: { eq: 'active' } },
  limit: 50
}, (rows, { pending }) => {
  renderTaskList(rows, pending)
})

// Load older history into the live view
await tasks.ready
if (tasks.hasMore) await tasks.loadMore()

tasks.unsubscribe()
```

**Parameters:**
- `collection` (string) - Name of the collection to query
- `options` (object) - Query options (same as `query()`)
- `callback` (function) - Called when results change, with `{ pending }`: the ids of delivered rows that show a write not committed yet ([Optimistic Writes](#optimistic-writes))
- `controls` (object, optional) - `signal` and `onError` ([handle controls](#handles-and-ready))

**Returns** the `SubscriptionHandle` synchronously; registration starts at once:

- `unsubscribe(): void`: detaches this consumer; its callback stops firing synchronously ([teardown contract](#teardown-and-the-grace-window)).
- `loadMore(): Promise<void>`: appends the next page ([shared per key](#keyed-sharing)). Called before the ack, it waits for `ready` and rejects with its error; on a disposed handle it does nothing.
- `hasMore: boolean`: whether more pages exist ([shared per key](#keyed-sharing)); `false` before the ack.
- `getSnapshot(): JsonValue[]`: current sorted results, `[]` before the first delivery ([snapshot contract](#snapshots)).
- `pendingIds: ReadonlySet<string>`: ids of rows in those results that show a write not committed yet.
- `ready: Promise<void>`, `disposed: boolean`, `error: ZyncBaseError | null`: registration state ([handles and `ready`](#handles-and-ready)).

Initial and subsequent results are delivered through the callback.

A collection declared `"namespaced": false` is stored, read and notified under the global namespace, so its subscriptions are shared: a subscriber in any namespace receives the same rows and the same deltas.

**Full Syntax**: See [Query Language Reference](./query-language.md) for all operators (`eq`, `gte`, `contains`, `in`, etc.).

---

## Batch Operations

Perform multiple write operations (`set`, `remove`, and `increment`) atomically.

### `store.batch(operations, options?)`
Performs all operations atomically.
```typescript
await client.store.batch([
  { op: 'set', path: 'tasks.123', value: { status: 'assigned' } },
  { op: 'remove', path: 'temporary_locks.123' }
])
```

The promise resolves only if the full batch commits. If any operation fails, the batch rejects and no partial writes are committed. An empty batch resolves without writing.

Operations execute in declaration order; a later operation sees the uncommitted effects of earlier operations. This makes a batch a multi-document compare-and-set:

```typescript
await client.store.batch([
  {
    op: 'increment',
    path: 'accounts.a1.balance',
    by: -100,
    if: { balance: { gte: 100 } },
  },
  { op: 'increment', path: 'accounts.a2.balance', by: 100 },
])
```

If the first operation's precondition fails, the whole batch rolls back and rejects with `PRECONDITION_FAILED`; the destination is not credited.

**Limits**:
- Max 500 operations per batch.
- Only `set`, `remove`, and `increment` are allowed.

With a generated schema, `operations` is checked as `BatchOperation<ZyncBaseSchema>` (exported as `AppBatchOperation`): document-level `set` takes a partial document, field-level `set` must resolve to a known field with its value type, `remove` is document-only, `increment` targets numeric leaf fields, and each `if` clause is checked against the operation's collection. Without a schema the operation shape stays permissive.

**Error Details**: Batch failures include `details.batchIndex` when the failing operation can be identified.

---

## Optimistic Writes

The client applies its own write to subscriptions immediately and marks the affected data pending. The callbacks fire inside the write call, so a controlled input can read the new value in the same handler.

```typescript
await client.store.subscribe('tasks', { where: { done: false } }, (tasks, { pending }) => {
  render(tasks, pending) // pending: ids of rows that show an uncommitted write
}).ready

void client.store.set('tasks.t1.done', true) // t1 leaves the view now, not on commit
```

`set`, `remove`, `increment`, `create`, and `batch` accept `optimistic?: boolean` (default `true`).

- **Pending marker**: subscription callbacks receive `{ pending }`, the ids of delivered rows that show an uncommitted write; listen callbacks receive `{ pending: boolean }`. Handles expose the same as `pendingIds` and `isPending`. A change to the marker alone is also delivered.
- **Commit**: the row shows the committed value and leaves the pending set in one delivery.
- **Failure**: any failure (accept phase, write phase, timeout, disconnect) removes only the failed write's overlay before the promise rejects, then recomputes the row from committed state plus any remaining pending writes. The row returns to its committed value only when no pending write remains. A batch removes its whole overlay.
- **Membership**: a pending row is in a filtered view exactly when its local value matches the view's `where` under the server's [matching rules](./query-language.md), at its sorted position. A `create` appears in every matching view. `limit` does not bound pending rows, just as it does not bound live deltas.
- **Shown only when known**: a `set` or `increment` on a document no subscription or listen of this client holds waits for the server, because the document's other fields are unknown.
- **Never shown early**: writes with `if` and batches containing one, writes with `optimistic: false`, and writes issued while the session is not ready or a namespace switch is in flight.
- **Scope**: a disconnect or a store namespace switch drops every pending write.
- **Read rules** run on the server only. A local create that a view's read rule hides shows until it commits, then disappears.
- `get` and `query` return committed state only.

---

## Subscription Lifecycle

`store.listen` and `store.subscribe` share one registration lifecycle: synchronous handles, readiness queueing, keyed sharing, reference-counted teardown, and synchronous snapshots.

### Handles and `ready`

`listen` and `subscribe` start registering and return their handle synchronously. Invalid input, such as a collection-level `listen` path, still throws synchronously.

- `ready` resolves once the server acknowledges the registration, or as soon as the handle is detached first. By then the initial value has reached the callback: a view's rows (or `[]` when nothing matches) and a document listen's record (or `null` when it does not exist). It rejects when the registration fails for good, or when `client.disconnect()` discards it while queued. Retries across reconnects and namespace switches keep it pending.
- `ready` is marked handled, so a handle whose failure is only observed through `onError` never raises an unhandled rejection. A chain derived from it (`handle.ready.then(fn)`) is a new promise and needs its own rejection handler.
- `disposed` turns `true` once the handle is detached: by `unlisten()`/`unsubscribe()`, its `signal`, a registration failure, `client.disconnect()` while queued, or a replay drop. A disposed handle never fires its callback again.
- `error` is the registration, disconnect, or replay error that disposed the handle, or `null`.

The optional `controls` argument (`SubscriptionOptions`) carries per-handle controls:

| Field | Behavior |
|-------|----------|
| `signal?: AbortSignal` | Aborting detaches the handle like `unlisten()`/`unsubscribe()`: `ready` resolves and `onError` is not called. An already-aborted signal returns a disposed handle that never registers. |
| `onError?: (error: ZyncBaseError) => void` | Called once when an error disposes the handle: registration failure, `client.disconnect()` while queued, or a replay drop. An exception it throws is logged, not rethrown. |

A registration failure is also reported on `client.on('error')`, once per handle. `client.disconnect()` is not an error event and only reaches the handles.

**Replay drop**: when a reconnect or namespace-switch replay is rejected for good (for example after the user lost read access), the registration is dropped. Its handles are disposed with that error and their `onError` runs, so the UI can clear data the user may no longer see. The error is reported once on `client.on('error')`. Subscribe again to retry.

### Readiness queue

A registration issued before the session is ready (before `connect()` settles, while reconnecting, or during a namespace switch) is queued and dispatched automatically when the session becomes ready. On recovery that is the `synced` point described in [Recovery Complete](./connection.md#recovery-complete); on a namespace switch the switch itself flushes the queue before its promise resolves. Registrations never fail with `SESSION_NOT_READY`.

- `client.disconnect()` discards queued registrations: nothing is dispatched, their handles are disposed with `CONNECTION_FAILED`, `ready` rejects, and `onError` runs.
- Writes and one-shot reads are **not** queued. They fail fast on purpose: a `set` landing minutes later against stale state is worse than an error.

### Keyed sharing

Consumers of the same subscription share one server subscription:

| API | Key |
|-----|-----|
| `listen` | normalized path |
| `subscribe` | collection + `where`/`orderBy`/`limit`/`after` in canonical serialization |

The first consumer establishes the server subscription; later consumers of the same key attach locally. A consumer attaching while establishment is in flight shares its outcome: both handles' `ready` settle together. Attaching to an established subscription resolves `ready` at once and delivers the retained snapshot on a microtask, after `listen`/`subscribe` has returned; detaching in the same tick suppresses it. Every call is its own consumer, so passing the same callback twice creates two independent handles.

`hasMore` and `loadMore()` belong to the key, not the handle: every consumer observes and advances one shared cursor. Each `after` value creates a different key and server subscription for that collection.

### Teardown and the grace window

`unlisten()` / `unsubscribe()` remove **this consumer** synchronously and return nothing: its callback stops firing at once, `disposed` turns `true`, and a pending `ready` resolves. A second call does nothing. Detaching is local, not a server acknowledgement. With sharing, the server subscription usually stays open for other consumers.

The SDK may retain the latest snapshot briefly after the last consumer detaches. A new handle for the same query receives the retained snapshot immediately when one is available.

### Snapshots

Each handle exposes `getSnapshot()`: a synchronous read of current state, shared across all consumers of the key.

- `listen`: the last delivered value (record or `null` for a document path; field value for a field path). The value is `undefined` before the first delivery.
- `subscribe`: the current sorted result array, `[]` before the first delivery.

A view's first snapshot is applied inside the ack, so the callback has received it and `getSnapshot()` returns it by the time `ready` resolves. A reconnect replay applies its snapshot the same way, before any delta queued during the outage. Later deltas and `loadMore()` pages are batched and delivered at most once per event-loop tick.

Snapshots are new arrays per delivery; unchanged records keep their previous object reference, so consumers can use reference equality to skip work.

Snapshots are read-only. Between deltas, repeated reads return the same state; `getSnapshot` never performs I/O and never rejects.

---

## Multiple Connections per User

Store data is scoped to the namespace, not the connection. Every connection authenticated as the same user and bound to the same namespace reads and writes the same rows:

- Each connection has its own scope, session claims, subscriptions, rate limit, and optimistic local state. Two tabs subscribe and receive changes independently; a write committed by one is delivered to the other's subscriptions.
- `owner_id` is stamped from the writer's resolved user when a row is created and is not rewritten by later updates. All connections of one user share it. There is no automatic `updated_by`; add and maintain an actor field yourself.
- Writes are never retried and there is no cross-connection dedupe: the same logical action triggered from two tabs runs twice. Use `create` plus a unique constraint for once-only rows, `if` for compare-and-set, and an idempotency field when a write must happen once.
- Closing one connection does not affect another connection's scope, subscriptions, or pending writes. Committed data is shared; the closing connection's uncommitted optimistic state is lost with it.
- Rate limits are per connection, so multiple connections of one user multiply the effective request budget. Enforce per-user quotas in data (a counter or unique record), not with the per-connection limiter.

---

## Utilities

### `client.utils.id()`
Generates a canonical lowercase UUIDv7 string synchronously on the client. Useful for generating IDs for batch operations where `store.create` cannot be used directly because relational keys need to be explicitly set.

```typescript
const userId = client.utils.id();
const profileId = client.utils.id();

client.store.batch([
  { op: 'set', path: `users.${userId}`, value: { name: 'Alice' } },
  { op: 'set', path: `profiles.${profileId}`, value: { user_id: userId } }
])
```

---

## Path Syntax (Strings vs Arrays)

All methods accept both dot-notation strings and Arrays of strings. **The Array is the canonical format.** A path array has at most three elements: `['users']`, `['users', 'u1']`, or `['users', 'u1', 'profile.address.city']`. Nested field segments belong in the third element, joined with dots; a four-or-more element array is rejected with `INVALID_PATH`. String paths may contain any nesting depth and are normalized to the three-element form.

### Path Examples

| Target | String path | Array path |
|---|---|---|
| Collection | `users` | `['users']` |
| Document | `users.u1` | `['users', 'u1']` |
| Field | `users.u1.name` | `['users', 'u1', 'name']` |
| Nested field | `users.u1.address.city` | `['users', 'u1', 'address.city']` |

---

## Static Typing

`createClient<ZyncBaseSchema, ZyncBaseActions, ZyncBasePresence>(options)` binds the API to types generated from `schema.json` (`bunx -p @zyncbase/client zyncbase-generate --schema schema.json --out zyncbase-schema.ts`). The action and presence arguments are optional. With types bound:

- `get`, `set`, `remove`, `listen` accept only declared paths, including dot strings and three-segment tuples, with the field's declared value type.
- `create` and `set` at document depth take the schema document shape; fields listed in `required` are mandatory.
- `get` on a collection and `query`/`subscribe` rows return the generated document shape plus the server-issued `id: string`; subscription handles expose the same row type from `getSnapshot()`.
- `query`/`subscribe` `where` predicates are keyed by leaf field paths (nested objects use dot paths) and restrict operators by value type; `orderBy` clauses name exactly one leaf field and one direction. The implicit system columns `id`, `created_at`, and `updated_at` are filterable and sortable; doc ids accept equality/membership operators only.
- `actions.call`/`actions.handle` check action names, required params, `enum` literal unions, and sync return shapes; async actions (`returns: null` in the schema) resolve `undefined`.
- `presence.set`, `setShared`, `get`, `getAll`, `getShared`, and subscriptions use the declared `presence.user`/`presence.shared` shapes.
- Nested object fields are addressable at any depth; there is no depth limit.
- Without type arguments, the permissive surface applies (`string` paths, `JsonValue` values, dynamic actions/presence).

`batch` operation values remain dynamic. Generated files are committed and gated with `--check` in CI; `--watch` regenerates during development. The server validates all writes at runtime, regardless of client types. See [Type Generation](../guides/type-generation.md) for the full codegen guide.

---

## Related Reference Docs
- [Presence API](./presence.md) - For user awareness features
- [Query Language Reference](./query-language.md) - Detailed query syntax
- [Configuration & Schema](./configuration.md) - For schema definitions
- [Connection Management](./connection.md) - Client lifecycle and events
- [Error Handling](./errors.md) - Error types and write failure reporting
- Examples: [Quorum](../examples/quorum.md) (atomic guarded batches) and [Annex](../examples/annex.md) (binary `bytes` viewport chunks)
