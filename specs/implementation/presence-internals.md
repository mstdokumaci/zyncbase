# Presence Internals

**Drivers**: [ADR-017](../architecture/adrs.md#adr-017-strict-sdk-api-surface--store-vs-presence), [ADR-020](../architecture/adrs.md#adr-020-typed-two-tier-presence-system), [Wire Protocol](./wire-protocol.md), [Auth System](./auth-system.md)

Presence is an in-memory, typed, two-tier system. User presence is keyed by resolved namespace/user/connection, while shared presence is keyed by namespace and field. Presence writes are authorized and schema-validated before acknowledgement; the accepted mutation is then queued fire-and-forget.

## Source Files

| File | Responsibility |
|------|----------------|
| `src/presence/service.zig` | Event-loop facade that validates/enqueues presence operations and cleanup requests. |
| `src/presence/manager.zig` | Presence state, user/shared snapshots, writes, removals, and subscriber tables. |
| `src/presence/record.zig` | Typed presence record encoding/decoding and field validation. |
| `src/presence/subscriber.zig` | Presence subscriber ids and subscriber tables. |
| `src/presence/worker.zig` | Dedicated `PresenceWorker` OS thread; SPSC input queue of `PresenceOp`; drains ops, mutates `PresenceManager`, encodes snapshots and broadcasts, pushes owned bytes to per-loop send queue. |
| `src/message_handler.zig` | Presence route handling and scoped presence session gates. |
| `src/wire/decode.zig` | Presence request extractors. |
| `src/wire/encode.zig` | Presence snapshot and broadcast encoders. |
| `src/schema/*` | Presence schema parsing and field metadata. |
| `src/authorization/evaluate.zig` | Presence namespace/write authorization. |

## Important Types

| Type | Dependencies | Responsibility |
|------|--------------|----------------|
| `PresenceManager` | schema, typed values, subscribers | Owns in-memory user/shared presence state and snapshot construction. |
| `PresenceService` | `PresenceWorker`, authorization, connection ids | Accepts reactor requests and enqueues typed `PresenceOp` work for the dedicated worker. |
| `PresenceWorker` | `managedThread(PresenceWorker)`, `spscQueue(PresenceOp, AllocPool)`, `PresenceManager`, per-loop send queue, `Notifier` | Dedicated OS thread; drains `PresenceOp` queue, mutates `PresenceManager`, encodes snapshots/broadcasts, pushes owned bytes to per-loop send queue. |
| `PresenceOp` | `Allocator` | Typed union of presence operations: `set_user`, `set_shared`, `remove_user`, `subscribe_user`, `subscribe_shared`, `unsubscribe_user`, `unsubscribe_shared`, `remove_all_for_connection`. Each op carries an allocator for correct teardown. |
| `PresenceRecord` | `Schema.PresenceField`, `typed.Value` | Validates and stores typed presence field values. |
| `Subscriber` | connection id, subscription id | Identifies one presence subscription target. |
| `SubscriberTable` | allocator | Stores subscribers for user/shared presence channels. |
| `PresenceField` | schema parser | Defines allowed presence fields and field ids. |
| `PresenceSetRequest` / `PresenceSetSharedRequest` | wire decoder | Carries user/shared presence patches from clients. |

## Two-Tier Model

| Tier | Key | Writer | Reader |
|------|-----|--------|--------|
| User presence | namespace id + user doc id | Connections of that user merge into one record; the record lives until the last contributing connection leaves. | Subscribers receive user snapshots and join/update/leave broadcasts. |
| Shared presence | namespace id + shared field | Authorized connections write shared fields. | Shared subscribers receive full shared snapshots and update broadcasts. |

## Lifecycle

1. Client resolves a presence namespace through `PresenceSetNamespace`.
2. Server authorizes namespace access and records the scoped presence session.
3. Client may write user fields with `PresenceSet` or shared fields with `PresenceSetShared`.
4. Client subscribes to user or shared presence channels.
5. Server sends snapshots on subscribe and broadcasts subsequent updates.
6. Disconnect or `PresenceRemove` releases the connection's contribution; the user record, `leave` broadcast, and empty-namespace grace period are produced only when the last connection for that user in the namespace leaves.

## Wire Contract

- Presence messages and push names are owned by [Wire Protocol](./wire-protocol.md).
- Presence field ids and dictionary shape come from schema sync; do not duplicate the integer encoding catalog here.
- Presence writes use schema field ids and enforce types and value constraints before queueing.
- User and shared channels are separate push streams.
- A `null` payload value clears the field. The record stores a typed nil slot, snapshots and broadcasts carry the nil value, and readers treat it as absent. A `null` on an object field is not a field index; object fields are cleared leaf by leaf.

## Authorization

- Namespace admission uses the authorization namespace rules.
- User presence writes are scoped to the resolved session user.
- Shared presence writes require explicit shared-presence authorization.
- Authorization is server-side only and fail-closed.
- Public errors are owned by [Error Taxonomy](./error-taxonomy.md).

## Invariants

- Presence state is memory-only; it is not persisted through SQLite.
- Presence writes must not mutate store records or subscription state.
- User presence cleanup on disconnect must be idempotent and remove the user record only when no connection for that user remains in the namespace.
- Subscriptions must be removed during disconnect teardown.
- Snapshots and broadcasts must use schema field ids so SDK dictionaries remain stable.
- Presence implementation must not reuse store APIs for user-facing SDK shape; store and presence stay separate.

## Performance Contract

| Property | Value | Notes |
|----------|-------|-------|
| Flush cadence | Count or time, whichever comes first | With a non-zero time window, the worker flushes when the pending-update count reaches the configured maximum or when the window expires. The worker starts a non-sliding deadline when it dequeues the first op. Defaults and zero-value behavior: [Server Configuration — Performance](../../docs/reference/configuration.md#performance). |
| Grace period | 5,000 ms | Time before an empty namespace's shared state is evicted after the last user leaves. |
| Field limit | 500 per tier | Hard limit on flat presence fields per user/shared tier. |
| Latency target | Sub-100 ms | Presence operations should complete within 100 ms end-to-end. |

**Overflow policy**: Presence writes are fire-and-forget after authorization and schema validation. If enqueue/allocation fails at the service boundary, the failure is logged and that ephemeral operation is dropped rather than blocking the owning reactor indefinitely.

New arrivals wake the worker so their state is applied immediately, but they never extend the active batch deadline. Subscription snapshots and errors keep their direct send path and are not held for the mutation flush. Shutdown bypasses the window, drains the remaining queue, and publishes one final batch.

## Threading Model

| Subsystem | Thread | Synchronization | Ownership Boundary |
|-----------|--------|-----------------|-------------------|
| `PresenceManager` | `PresenceWorker` thread | `data_mutex: std.Io.Mutex` | All mutable presence state is behind a single mutex; `PresenceWorker` is the sole mutator. |
| `PresenceWorker` input queue | `PresenceWorker` thread (consumer) + all active reactors (up to 4) (producers via `enqueue()`) | `managedThread` mutex + condvar; SPSC queue whose producers are serialized by the mutex | One producer at a time; `enqueue()` holds `thread.mutex` while pushing and signals `thread.cond`. |
| Send path | `PresenceWorker` thread (producer) | Per-loop MPSC send queues | Worker encodes snapshots/broadcasts, pushes owned `{conn_id, encoded_bytes}` to the subscriber's owning loop, and wakes the reactors. |

**Key invariants**:
- `PresenceWorker` is the sole consumer of its SPSC work queue and the sole mutator of `PresenceManager` state.
- The owning reactor enqueues `PresenceOp` values via `PresenceWorker.enqueue()`, which holds `thread.mutex` during push and signals `thread.cond`.
- `PresenceWorker` waits indefinitely when idle. The worker uses a timed wait only for the remainder of an active batch window (default 8 ms). Enqueue signals wake either wait. Enqueue signals do not extend the batch deadline.
- The active deadline is checked after every operation so sustained input cannot starve broadcasts; queued work after a flush begins a new window.
- Presence broadcasts and snapshots are encoded by the `PresenceWorker` thread and delivered through the subscriber's owning-loop send queue; reactors do not directly call presence sends.
- `SubscriberTable` is not thread-safe; `PresenceManager` provides synchronization via `data_mutex`.
- Presence cleanup on disconnect must be idempotent and handled through `PresenceOp.remove_all_for_connection` enqueued by the owning reactor.

## Related Specifications

- [Wire Protocol](./wire-protocol.md)
- [Auth System](./auth-system.md)
- [Schema Grammar](./schema-grammar.md)
- [TypeScript SDK](./typescript-sdk.md)
