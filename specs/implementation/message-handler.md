# Message Handler

**Drivers**: [Wire Protocol](./wire-protocol.md), [Threading](./threading.md), [Memory Strategy](./memory-strategy.md), [Error Taxonomy](./error-taxonomy.md), [ADR-015](../architecture/adrs.md#adr-015-scoped-session-management), [ADR-018](../architecture/adrs.md#adr-018-mutation-outcomes-and-optimistic-local-state)

`MessageHandler` is the WebSocket request router. It decodes the envelope, enforces connection-local limits, gates operations on scoped session readiness, dispatches to store/presence/subscription/auth services, and encodes either an immediate response or an error.

## Source Files

| File | Responsibility |
|------|----------------|
| `src/message_handler.zig` | Main request lifecycle, routing, scoped session gates, rate-limit enforcement, and response/error send path. |
| `src/wire/decode.zig` | Zero/low-allocation envelope and payload extractors for supported message types. |
| `src/wire/encode.zig` | Success, query, schema sync, write outcome, presence, and error encoders. |
| `src/connection/state.zig` | Per-connection state, direct uWS send behavior, scoped session fields, and subscription ownership. |
| `src/connection/request_context.zig` | `RequestContext` (per-request snapshot of connection identity/scope), shared `Scope`, and the unset-namespace sentinel. |
| `src/authorization/session_resolver.zig` | Background namespace/user resolution completion and stale-result protection. |
| `src/store_service.zig` | Store mutations, queries, pagination, and scope lookup. |
| `src/presence/service.zig` | Event-loop facade for enqueueing presence operations and disconnect cleanup. |
| `src/presence/manager.zig` | Presence writes, snapshots, and subscriber fanout source state owned by the presence worker. |
| `src/authorization/*` | Namespace, read, write, and presence authorization decisions. |

## Important Types

| Type | Dependencies | Responsibility |
|------|--------------|----------------|
| `MessageHandler` | `MemoryStrategy`, `Connection`, `StoreService`, `PresenceService`, `SubscriptionEngine`, `AuthConfig`, `Schema`, `JwtValidator` | Owns request handling and all domain dispatch from a decoded wire envelope. |
| `Connection` | `Session`, `WebSocket`, allocator | Holds mutable per-client state, scoped namespace/user ids, pending namespace resolution, and connection subscriptions. |
| `RequestContext` | `Connection` state, `DocId`, session claims | Connection identity, claims, and resolved namespace facts snapshotted per request; consumed by store, presence, actions, and authorization. |
| `ConnectionViolationTracker` | Security config | Counts malformed/security-sensitive messages and closes abusive connections. |
| `wire.Envelope` | MessagePack extractor | Carries `type` and `id`, the only fields needed before routing. |
| `StoreService` | `StorageEngine`, `Schema`, `Authorization` | Executes store reads/writes and resolves namespace/user scope. |
| `SubscriptionEngine` | `QueryFilter`, `RecordChange` | Tracks store subscriptions and evaluates record changes for fanout. |
| `PresenceService` | `PresenceWorker`, schema, authorization | Accepts presence requests on the owning reactor and hands work to the dedicated presence thread. |

## Ping Fast Path

Before ordinary request rate limiting or arena acquisition, `MessageHandler` attempts bounded, low-allocation extraction of the Ping envelope. A recognized Ping uses a separate per-connection limit of two requests per second with a burst of two, then sends the correlated response defined by the wire protocol. It bypasses full payload decoding, generic routing, scope resolution, and per-message authorization. Frames the fast path does not recognize continue through the normal lifecycle below.

## Request Lifecycle

1. Apply ordinary per-connection message rate limiting from `Config.SecurityConfig` to every frame the minimal-Ping fast path did not recognize, including Ping arrays with trailing elements, which are then rejected with `INVALID_MESSAGE_FORMAT`; recognized minimal Pings stay on the separate Ping limit above. A rejected message gets `RATE_LIMITED` with `retryAfter`, correlated with the message's `id` when its envelope parses; it is never routed, and an unparseable envelope gets an uncorrelated error.
2. Decode `wire.Envelope` from the raw MessagePack frame by reading the positional prefix `[type, id]`.
3. Use the owning event loop's reusable request arena, `MessageHandler.request_arenas[conn.loop_id]`; it is reset with the shared retain/free policy after the request and is never shared across loops.
4. Convert the envelope `type` ID to `MessageType` via `std.enums.fromInt`; unknown or server-only IDs return `error.UnknownMessageType` → `INVALID_MESSAGE_TYPE`.
5. Route to the store, auth, presence, or action handler with an exhaustive `switch` over `MessageType` (adding a registry member is a compile-time routing decision). Each handler reads its own positional fields after the prefix; no second map scan occurs.
6. Send an immediate response when the route completes synchronously.
7. Return `null` for store writes and for asynchronous read, subscribe, load-more, presence, or scope-resolution paths; the relevant worker later sends the response if the connection state is still current. Action paths settle as follows:
   - `ActionCall` picks its worker in `ActionsService` (`src/actions/service.zig`) under the service mutex: an exact registration for `(scope, namespace, action)`, round-robin; otherwise the matching pattern registration with the highest `Wyhash(conn_id, namespace)`, ties to the lower `conn_id`; otherwise `NO_ACTION_WORKER` with nothing forwarded. Public guarantees: [Actions API](../../docs/reference/actions.md#dispatchers-pattern-registration).
   - Async `ActionCall` answers immediately with `0x00 OK` once admitted to the forward path; it has no deferred response.
   - Sync `ActionCall` records a pending entry and answers only when the worker's `ActionReply` resolves it, or fails it with `ACTION_TIMEOUT` / `WORKER_DISCONNECTED` / `REQUEST_SUPERSEDED`.
   - `ActionRegister` completes on the owning reactor and answers immediately.
   - `ActionUnregister` removes the registrations under the service mutex, delivers frames already queued for the worker after releasing it, then answers, so no forward follows the `ok`.
   - A worker disconnect fails its pending sync calls with `WORKER_DISCONNECTED`, or `ACTION_TIMEOUT` for calls already past their deadline.
   - `ActionReply` resolves a pending caller by `execId`; a reply that does not match a pending `execId` owned by the sending worker is discarded. `execId` carries the caller's loop in bits 48–49; cross-loop replies and worker-disconnect failures route through that loop's send queue and settle on its reactor.
8. Convert route failures through `wire.getWireError` and send a canonical error response.

## Supported Routes

| Group | Message names | Gate |
|-------|---------------|------|
| Scope setup | `StoreSetNamespace`, `PresenceSetNamespace` | Requires authenticated connection; may run before scoped readiness. |
| Store write | `StoreSet`, `StoreRemove`, `StoreBatch` | Requires ready store scope and write authorization. |
| Store read | `StoreQuery`, `StoreSubscribe`, `StoreLoadMore` | Requires ready store scope and read authorization. |
| Store subscription control | `StoreUnsubscribe` | Connection-local subscription id. |
| Liveness | `Ping` | Established WebSocket; handled by the fast path without scope or per-message authorization. |
| Auth | `AuthRefresh` | Requires valid refresh token/JWT validation path. |
| Presence write | `PresenceSet`, `PresenceSetShared`, `PresenceRemove` | Requires ready presence scope and presence authorization. |
| Presence subscription control | `PresenceSubscribe`, `PresenceUnsubscribe`, `PresenceSubscribeShared`, `PresenceUnsubscribeShared` | Requires ready presence scope except local cleanup paths. |
| Action call | `ActionCall` | Requires the action's bound scope (store or presence) to be ready and `invoke` authorization. |
| Action registration | `ActionRegister` | Service session only. Without a pattern, requires the action's bound scope to be ready; with a pattern, requires no scope. |
| Action unregistration | `ActionUnregister` | Sender's own registrations; no scope required. |
| Action reply | `ActionReply` | Accepted only from the worker the call was forwarded to; return payload validated; unknown or foreign replies are discarded. |

## Scoped Session Rules

- Transport open is not the same as store/presence readiness.
- Store operations require the connection's store scope to be ready with a resolved namespace id; the handler snapshots it into a `RequestContext` before dispatch.
- Presence operations require the presence namespace/user scope to be ready.
- Namespace setup messages start a new resolution sequence and detach stale store subscriptions.
- `users.namespaced = true` forbids switching to a different namespace on the same connection; clients must reconnect for a different namespace.
- Background resolution must check `scope_seq` before committing results so stale async work cannot activate an older scope.

## Error Handling

- Public codes and retry categories are owned by [Error Taxonomy](./error-taxonomy.md).
- Message format and parser-limit failures are recorded in `ConnectionViolationTracker`.
- Repeated security-sensitive violations close the WebSocket instead of allowing unbounded error responses.
- Store writes (`StoreSet`, `StoreRemove`, `StoreBatch`) get no `ok`. They complete through `WriteCommitted` or `WriteError` pushes correlated by request `id`; an accept-phase failure gets an `error` response instead. An empty `StoreBatch` commits nothing, so the handler answers it with `WriteCommitted` directly. The writer thread encodes the outcome after the transaction commits or rejects, pushes owned bytes to the per-loop send queue, and wakes the owning reactor.

## Error Propagation

Errors flow through four distinct paths depending on when they occur:

### Synchronous Request Errors

1. Error originates in `routeMessageFast` (validation, authorization, storage, etc.).
2. `handleMessage` catches the error and calls `wire.getWireError(err)` to translate it.
3. `wire.encodeError()` builds the MessagePack error response with the request `id`.
4. `conn.send()` delivers the response; uWS backpressure is accepted/buffered, while a dropped send closes the connection.

### Asynchronous Write Outcomes

1. The owning reactor enqueues the write operation with its `WriteAck` (`conn_id` and request `msg_id`) and sends no immediate response.
2. Writer thread commits or rejects the transaction after durable ordering is known.
3. Writer encodes `WriteCommitted` (success) or `WriteError` (failure) with the request `msg_id` as `id` and optional `batch_index` into the transaction's `OutcomeFence`.
4. Once the subscription workers have pushed the transaction's deltas, the last fence holder pushes the outcomes to the origin loop's send queue and wakes the owning reactor.
5. The owning reactor drains its per-loop send queue and delivers the encoded push to the origin connection via `Connection.send()`.

### Asynchronous Session Resolution Errors

1. The cache miss enqueues a `resolve_session` op.
2. The writer thread resolves the namespace and user IDs. The writer batches the ops.
3. The writer pushes a `ResolutionApply` outcome to the origin loop's send queue.
4. The owning reactor calls `MessageHandler.applyResolutionOutcome`.
5. `applyResolutionOutcome` applies the outcome to the connection. On failure, it encodes the error response with the original request `id`.
6. If the scope was superseded, it sends `REQUEST_SUPERSEDED` instead.

### Security Violations

1. Decode-level errors (max depth, array too large, etc.) are identified by `isSecurityError()`.
2. `ConnectionViolationTracker` records the violation.
3. If the threshold is exceeded, the connection is closed immediately without sending an error response.
4. Repeated malformed messages follow the same path; the tracker is connection-scoped.

**Canonical translation**: All Zig errors map through `wire.getWireError()` in `src/wire/errors.zig`. The translation table is the single source of truth for public error codes.

## Memory And Concurrency Invariants

- Request-temporary allocations use the owning loop's reusable request arena and are reset before `handleMessage` returns.
- Subtree MessagePack decode is zero-copy: container nodes are arena-owned, while `str`/`bin`/`ext` bodies borrow the inbound frame. Borrowed bodies must not outlive synchronous request handling and are never individually freed; anything retained (presence clones, decoded columns/guards, encoded forwards) is copied into long-lived storage first.
- An active scope carries a pre-bound namespace match on the `Connection` (`store_binding`/`presence_binding`): the matched rule plus pattern-ordered captures whose values borrow the connection-owned namespace. It is refreshed after every successful scope commit (including async resolution outcomes), freed on scope reset/disconnect/pooled reuse, and a populated binding with a null rule is an authoritative `NAMESPACE_UNAUTHORIZED`. Unpopulated bindings fall back to per-request rule matching.
- Persistent connection-owned data is allocated from the connection allocator and cleared during teardown.
- Per-connection mutable state is guarded by `Connection` methods; cross-connection fanout is handled by dedicated managers.
- Store writes are serialized by the storage write queue; read/subscription paths must not mutate connection scope.
- Disconnect teardown clears violation state, detaches subscriptions, resets scope, and removes presence owned by the connection.
- Pending sync-action entries are per-connection and removed on reply, deadline, worker disconnect, caller disconnect, and bound-scope change; worker registrations are removed on disconnect and bound-scope namespace change.

## Related Specifications

- [Wire Protocol](./wire-protocol.md)
- [Auth Exchange](./auth-exchange.md)
- [Presence Internals](./presence-internals.md)
- [Storage](./storage.md)
