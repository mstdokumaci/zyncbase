# Wire Protocol

**Drivers**: [ADR-008](../architecture/adrs.md#adr-008-wire-encoding), [ADR-009](../architecture/adrs.md#adr-009-integer-routing-architecture), [ADR-014](../architecture/adrs.md#adr-014-unified-subscription-engine), [ADR-018](../architecture/adrs.md#adr-018-mutation-outcomes-and-optimistic-local-state), [ADR-020](../architecture/adrs.md#adr-020-typed-two-tier-presence-system)

This spec defines ZyncBase's WebSocket message types, stable fields, source files, and routing rules. Query operators, schema dictionaries, and public error codes live in their owner specs.

## Design Principles

- **1:1 SDK mapping:** Every client SDK method maps to exactly one message type. No overloaded messages.
- **Correlate by ID:** Every client request has a unique `id`. The server response echoes it.
- **Pushes are unsolicited:** Server-initiated messages (subscription deltas, presence broadcasts) have their own types and do not carry a request `id`.
- **Spec and SDK move together:** Wire changes are allowed in the green-field stage, but server, SDK, tests, and this spec must be updated together.

## Source Files

| File | Responsibility |
|------|----------------|
| `src/wire/*.zig` | Public wire module facade and wire submodules. |
| `src/wire/decode.zig` | MessagePack envelope and request extractors. |
| `src/wire/encode.zig` | Response, schema sync, subscription delta, write outcome, and presence encoders. |
| `src/wire/errors.zig` | Internal Zig error to public wire-code mapping. |
| `src/wire/comptime.zig` | Compile-time MessagePack key/value encoding helpers. |
| `src/msgpack_utils.zig` | Parser limits and low-level decoding utilities. |
| `src/typed/doc_id.zig` | 16-byte document id packing and parsing used by binary wire fields. |
| `src/message_handler.zig` | Message classification, scoped-session gates, and route dispatch. |
| `sdk/typescript/client/src/connection_wire.ts` | SDK-side wire encoding/decoding boundary. |

## Important Types

| Type | Dependencies | Responsibility |
|------|--------------|----------------|
| `wire.Envelope` | MessagePack extractor | Required client request header: `type`, `id`. |
| `StorePathPayloads` | MessagePack `Payload` | Shared extractor result for `StoreSet` and `StoreRemove`. |
| `StoreBatchPayloads` | MessagePack `Payload` | Extractor result for `StoreBatch`. |
| `PresenceSetRequest` | MessagePack `Payload` | User presence patch payload. |
| `PresenceSetSharedRequest` | MessagePack `Payload` | Shared presence patch payload. |
| `WireError` | public error taxonomy | Encoded error code/message/retry metadata. |
| `QueryResponse` | storage result metadata | Encoded store query/subscription snapshot response. |

## Transport And Encoding

| Property | Contract |
|----------|----------|
| Transport | WebSocket. |
| Frame type | Binary MessagePack frames. |
| Compression | Disabled. |
| Request envelope | MessagePack array `[type, id, ...fields]`: `type` is the numeric message type ID (one-byte positive fixint), `id` is the request id. Every client message is positional. |
| Response envelope | `ok` and `error` remain MessagePack maps with `type: 0x00`/`0x01` and matching `id`. `WriteCommitted` and `WriteError` are tuples. |
| Push envelope | Message-specific MessagePack shape with a numeric push `type` ID; no request `id`. `StoreDelta`, `PresenceBroadcast`, `SharedStateBroadcast`, and `ActionForward` use compact tuples. |
| Unknown fields | Trailing array elements after the documented fields are ignored, so appended fields stay additive. `Ping` is the exception: only the exact two-element tuple is accepted; see [Liveness Probing](#liveness-probing). Map-form requests, short arrays, and arity mismatches within the documented fields are invalid. |
| Document ids | SDK strings at the API boundary; 16-byte binary ids where the wire format carries typed document ids. |
| Field/table routing | Integer ids from `SchemaSync`; see [Schema Grammar](./schema-grammar.md). |
| Value encoding | Sparse field maps use sparse field arrays; complete store records use positional arrays. See [Value Encoding](#value-encoding). |

## Value Encoding

Sparse field maps are encoded as **sparse field arrays** so omitted fields retain their meaning.

**Sparse format:** `[field_index, value, field_index, value, ...]`

- `field_index`: uint, the dense positional index within the table (from `SchemaSync`); every even position (0-based) holds an index.
- `value`: the typed MessagePack value, unchanged encoding; every odd position holds the value belonging to the preceding index.
- The array length must be even; an odd-length array is invalid.
- Indices are unordered, duplicate indices are processed in order with last-wins semantics, and empty `[]` means no fields.
- Arrays whose elements are themselves tuples (query conditions, sort descriptors, or error tuples) are not sparse field arrays.

Complete server-to-client store records are encoded as **positional arrays**.

**Complete-record format:** `[value_0, value_1, ...]`

- Position `i` maps to `SchemaSync.fields[table_index][i]`.
- Every schema field appears exactly once, including system fields.
- The array length must exactly equal the schema field count.
- Nullable fields are present as MessagePack `nil`; they are never omitted.
- Typed value encoding is unchanged, including document-id packing and type coercion.

**Affected locations:**

| Location | Direction | Format |
|----------|-----------|--------|
| `StoreSet.value` | C→S | sparse field array |
| `StoreBatch` set-op `op[2]` | C→S | sparse field array |
| `StoreDelta` set payload | S→C | complete positional record |
| Query/subscription/load-more result row (`ok.value[]`) | S→C | complete positional record |
| `PresenceSet.data` | C→S | sparse field array |
| `PresenceSetShared.data` | C→S | sparse field array |
| `PresenceBroadcast` user `data` | S→C | sparse field array |
| `PresenceSubscribe` ok `users[].data` | S→C | sparse field array |
| `PresenceSubscribeShared` ok `shared` | S→C | sparse field array |
| `SharedStateBroadcast patches` | S→C | always array of sparse field array patches |

## Message Type Registry

Every top-level message carries a fixed numeric `type` ID. The registry is the
single source of truth shared by the Zig enum (`src/wire/message_type.zig`),
the SDK registry (`sdk/typescript/client/src/connection_wire.ts`), and this spec.
All IDs are ≤ `0x7f` so MessagePack encodes them as a one-byte positive
fixint.

| ID | Name | Direction | Purpose |
|----|------|-----------|---------|
| `0x00` | `ok` | S→C | Successful correlated response. |
| `0x01` | `error` | S→C | Failed correlated or uncorrelated response. |
| `0x02` | `Ping` | C→S | Application-level liveness probe. |
| `0x03` | `SchemaSync` | S→C | Schema dictionary bootstrap. |
| `0x04` | `AuthRefresh` | C→S | Refresh connection authentication. |
| `0x05` | `ServerDisconnect` | S→C | Structured disconnect reason. |
| `0x10` | `StoreSetNamespace` | C→S | Establish store scope. |
| `0x11` | `StoreSet` | C→S | Set a document or field. |
| `0x12` | `StoreRemove` | C→S | Remove a document or field. |
| `0x13` | `StoreBatch` | C→S | Apply a write batch. |
| `0x14` | `StoreQuery` | C→S | Execute a one-shot query. |
| `0x15` | `StoreSubscribe` | C→S | Start a live query. |
| `0x16` | `StoreUnsubscribe` | C→S | Stop a live query. |
| `0x17` | `StoreLoadMore` | C→S | Page an active query. |
| `0x18` | `StoreDelta` | S→C | Push committed subscription changes. |
| `0x19` | `WriteCommitted` | S→C | A write committed. |
| `0x1a` | `WriteError` | S→C | A write failed in the writer. |
| `0x20` | `PresenceSetNamespace` | C→S | Establish presence scope. |
| `0x21` | `PresenceSet` | C→S | Update user presence. |
| `0x22` | `PresenceSetShared` | C→S | Update shared presence state. |
| `0x23` | `PresenceSubscribe` | C→S | Subscribe to user presence. |
| `0x24` | `PresenceUnsubscribe` | C→S | Unsubscribe from user presence. |
| `0x25` | `PresenceSubscribeShared` | C→S | Subscribe to shared state. |
| `0x26` | `PresenceUnsubscribeShared` | C→S | Unsubscribe from shared state. |
| `0x27` | `PresenceRemove` | C→S | Remove user presence. |
| `0x28` | `PresenceBroadcast` | S→C | Push user presence changes. |
| `0x29` | `SharedStateBroadcast` | S→C | Push shared state changes. |
| `0x30` | `ActionCall` | C→S | Invoke an action. |
| `0x31` | `ActionForward` | S→W | Forward an action call to a registered worker. |
| `0x32` | `ActionReply` | W→S | Worker reply to a synchronous action call. |
| `0x33` | `ActionRegister` | W→S | Advertise handled actions for the bound namespace or a namespace pattern. |
| `0x34` | `ActionUnregister` | W→S | Stop receiving forwards for actions. |

**Direction rules:** server-only IDs (`0x00`–`0x01`, `0x03`, `0x05`,
`0x18`–`0x1a`, `0x28`–`0x29`, `0x31`) received as client requests are rejected
with `INVALID_MESSAGE_TYPE`. `0x02` (`Ping`), `0x04` (`AuthRefresh`), and
`0x30` (`ActionCall`) are client requests. `0x32` (`ActionReply`) is accepted
only from the worker the call was forwarded to; `0x33` (`ActionRegister`) is
accepted only from service sessions; `0x34` (`ActionUnregister`) touches only
the sender's own registrations.
Unknown or unassigned IDs are rejected the same way.
Legacy string `type` values and map-form requests fail envelope decoding with
`INVALID_MESSAGE_FORMAT`. The map-form responses (`ok`, `error`, `SchemaSync`,
`ServerDisconnect`) keep the `"type"` key with a numeric value.
`StoreDelta`, `PresenceBroadcast`, `SharedStateBroadcast`, and `ActionForward`
use the fixed tuples described below.

## Client Messages

Every client message is the positional array `[type, id, ...fields]`. The table
below lists the fields after `id`, in order. Optional fields occupy their slot
as MessagePack `nil`; a short array is invalid.

| Message | Fields | Scope/session rule | Responsibility |
|---------|--------|--------------------|----------------|
| `StoreSetNamespace` | `namespace` | Authenticated connection; may run before store scope is ready. | Resolve and activate store namespace/user scope. |
| `StoreSet` | `path`, `value`, optional `if` | Ready store scope. | Set or merge store data at a path; with `if`, update only if the existing row matches. |
| `StoreRemove` | `path`, optional `if` | Ready store scope. | Remove a store document; with `if`, only if the existing row matches. |
| `StoreBatch` | `ops` | Ready store scope. | Apply a bounded atomic batch of set/remove/increment operations. |
| `StoreQuery` | `table_index`, optional query fields | Ready store scope. | Execute a one-shot store query. |
| `StoreSubscribe` | `table_index`, optional query fields | Ready store scope. | Create a live store subscription and return initial snapshot. |
| `StoreLoadMore` | `subId`, `nextCursor` | Ready store scope and known subscription. | Page historical results for an active subscription. The server resolves the retained query by `subId`; the SDK keeps the response table index in local request context. |
| `StoreUnsubscribe` | `subId` | Connection-local subscription id. | Stop a store subscription. |
| `ActionCall` | `action_id`, optional `timeoutMs`, `params` | Ready bound scope (store or presence per the action's schema `scope`) and `invoke` authorization. | Invoke an action. |
| `ActionRegister` | `action_ids`, optional `pattern` | Service session. Without `pattern`, each action's bound scope must be ready; with `pattern`, no scope is required. | Receive forwards for the listed actions in the bound namespace, or in every namespace matching `pattern`. |
| `ActionUnregister` | optional `action_ids` | Sender's own registrations; no scope required. | Stop receiving forwards for the listed actions, or for all when `nil`. |
| `AuthRefresh` | `token` | Existing connection. | Refresh base session claims and token expiry. |
| `Ping` | *(none)* | Established connection; requires no scope. | Minimal liveness request containing only the common `type` and `id` fields. See Liveness Probing for its response contract. |
| `PresenceSetNamespace` | `namespace` | Authenticated connection; may run before presence scope is ready. | Resolve and activate presence namespace/user scope. |
| `PresenceSet` | `data` | Ready presence scope. | Merge user presence fields. |
| `PresenceSetShared` | `data` | Ready presence scope and shared-write authorization. | Merge namespace shared presence fields. |
| `PresenceSubscribe` | none | Ready presence scope. | Subscribe to user presence and receive snapshot. |
| `PresenceUnsubscribe` | `subId` | Connection-local subscription id. | Stop user-presence updates. |
| `PresenceSubscribeShared` | none | Ready presence scope. | Subscribe to shared presence and receive snapshot. |
| `PresenceUnsubscribeShared` | `subId` | Connection-local subscription id. | Stop shared-presence updates. |
| `PresenceRemove` | none | Ready presence scope. | Remove the connection's user presence. |

Query fields for `StoreQuery` and `StoreSubscribe` are owned by [Query Grammar](./query-grammar.md). `orderBy` is an ordered array of positional sort tuples, `[[field_index, desc_flag], ...]`; array order defines precedence. Cursor behavior is owned by [Cursor Pagination](./cursor-pagination.md).

## Write Outcomes

Every `StoreSet`, `StoreRemove`, and `StoreBatch` receives exactly one of these replies, correlated by the request `id`. Store writes never receive `ok`.

| Reply | Meaning |
|-------|---------|
| `error` | The server refused the write before it reached the writer (accept phase). |
| `WriteCommitted` | The writer committed the write, including a no-op. An empty `StoreBatch` commits nothing and receives `WriteCommitted` immediately. |
| `WriteError` | The writer rejected the write. |

Committed store state reaches subscriptions only through `StoreDelta` pushes; write outcomes carry no state.

## Conditional Writes and Atomic Increments

`StoreSet`, `StoreRemove`, `StoreIncrement`, and each corresponding `StoreBatch` operation can carry an `if` precondition. Its public limits and behavior live in the [Store API](../../docs/reference/store.md). On the wire, it is the fixed two-element tuple `[conditions, orConditions]`; an absent group is `nil` or an empty array. Each condition is `[field_index, op_code, operand?]`.
- The predicate is evaluated inside the writer transaction.

`StoreBatch` operation tuples:

```text
[0, path, value] or [0, path, value, if]
[1, path] or [1, path, if]
[2, path, field_index, delta] or [2, path, field_index, delta, if]
```

Op tags `0`, `1`, and `2` are permanent protocol values; string tags are invalid.

The increment tuple names one field index and carries a signed integer delta. The [Store API](../../docs/reference/store.md) defines the accepted fields and failure behavior. The SQL guards integer storage, overflow, and the field's declared `minimum`/`maximum`.

A rejected conditional/increment operation is reported through `WriteError` with code `PRECONDITION_FAILED` and `batchIndex` when it belongs to a batch. A rejected operation produces no subscription delta. In an explicit batch the first rejection rolls back the transaction; in the coalesced flush path rejections are per-operation.

The SDK retry policy is defined in [API Error Handling](../../docs/reference/errors.md#retry-policy).

## Server Responses

`ok` and `error` remain MessagePack maps. Every row below is a map shape
distinguished by the correlated request type; `type` and `id` are implicit in
each row.

| Response | Fields | Meaning |
|----------|--------|---------|
| `ok` | `id` | Generic success. Store writes never receive `ok`; see [Write Outcomes](#write-outcomes). |
| `ok` scope | `id`, `userId` | Successful `StoreSetNamespace` or `PresenceSetNamespace`; `userId` is the connection's mandatory bin16 internal `users.id` (one per connection, ADR-015), used by `owner_id`, presence snapshots and broadcasts. |
| `ok` with `session` | `id`, `session` | Namespace or auth refresh resolved session claims. |
| `ok` query response | `id`, `value`, `nextCursor`; optional `subId`, `hasMore` | One-shot query or store subscription snapshot/page. |
| `ok` presence user snapshot | `id`, `subId`, `users` | Initial user presence snapshot. Each `users` entry is the tuple `[userId, data, joinedAt]`. |
| `ok` presence shared snapshot | `id`, `subId`, `shared` | Initial shared presence snapshot. |
| `ok` sync action response | `id`, `value` | Synchronous `ActionCall` result; `value` is the validated returns sparse field array. |
| `error` | `id` (omitted only when the request envelope did not parse, or for a proactive notification), `code`, `message`; optional `retryAfter` | Request failed (for a store write: refused before it reached the writer), or a proactive uncorrelated server notification (see [Token Expiry Notification](#token-expiry-notification)). |

Public error codes and retry categories are owned by [Error Taxonomy](./error-taxonomy.md).

## Server Pushes

| Push | Fields | Meaning |
|------|--------|---------|
| `SchemaSync` | `version`, `tables`, `fields`, `fieldFlags`, `fieldEnums`, `presenceUserFields`, `presenceSharedFields`, `actions`, `actionParams`, `actionReturns`, `actionFlags` | `version` is the `schema.json` version string (`X.Y.Z`); a higher major version means stored data changed shape in a migration. The rest are routing dictionaries used by store, query, presence, and action messages. `fieldEnums` is parallel to `fields`: each entry is `nil` or the field's text `enum` values, used by the SDK to intern enum strings while decoding records. Action arrays are parallel: `actions[i]` is the action name, `actionParams[i]`/`actionReturns[i]` are its flattened param/return field names (empty for no params / async), and `actionFlags[i]` bit 0 marks sync (has `returns`), bit 1 marks presence scope. |
| `StoreDelta` | Fixed tuple (below) | Committed record-level subscription change. |
| `WriteCommitted` | `[0x19, id]` | The write with this request id committed. |
| `WriteError` | `[0x1a, id, code, message, batchIndexOrNil]` | The write with this request id failed in the writer. |
| `ServerDisconnect` | `code`, `message` | Best-effort reason for a classified server-initiated close; its `code` is owned by [API Error Handling](../../docs/reference/errors.md#public-catalog). See [Close Codes](#close-codes) for transport mapping. |
| `PresenceBroadcast` | Fixed tuple (below) | User presence join/update/leave events. |
| `SharedStateBroadcast` | Fixed tuple (below) | Shared presence patch or batch of patches. |

## Push Payload Notes

- `StoreDelta` uses the fixed five-element tuple `[0x18, subId, opTag, tableIndex, payload]`. `opTag` is `0` for `set` and `1` for `remove`. A `set` payload is a complete positional record whose document ID is at position zero; a `remove` payload is the typed document ID. Each push carries exactly one record operation. The SDK expands the tuple to the public `{ type: "StoreDelta", subId, ops: [...] }` shape. Map-form messages, old six-element tuples, partial records, and records with the wrong field count are invalid.
- `PresenceBroadcast` uses the exact three-element tuple `[0x28, subId, entries]`. Each entry is one exact variable-arity tuple: join `[userId, 0, data, joinedAt]`, update `[userId, 1, data]`, or leave `[userId, 2]`. Event tags `0`, `1`, and `2` are permanent protocol values. `userId` is MessagePack `bin16`; `data` is a sparse field array; join `joinedAt` is a non-negative JavaScript-safe integer. Map-form presence broadcasts, string event names, extra fields, and tag/arity mismatches are invalid.
- `SharedStateBroadcast` uses the exact three-element tuple `[0x29, subId, patches]`. Every element of `patches` is a sparse field array patch, including when only one update is flushed. Map-form shared-state broadcasts are invalid.
- Presence snapshot entries are the exact three-element tuple `[userId, data, joinedAt]`, matching the broadcast entry layout. `PresenceSubscribe` ok responses are therefore `{type: 0x00, id, subId, users: [[userId, data, joinedAt], ...]}`; map-form entries are invalid.
- `WriteCommitted` is exactly `[0x19, id]`. `WriteError` is exactly `[0x1a, id, code, message, batchIndexOrNil]`; the writer phase is implicit in the message type, so no `phase` field is carried. Map-form write outcomes are invalid.
- Presence push `subId` values are non-negative JavaScript-safe integers. Empty `entries` and `patches` arrays are structurally valid.
- `SchemaSync` dictionaries are the only source for table/field integer ids. Specs should not repeat generated dictionary contents.

## Action Messages

- `ActionCall` is the tuple `[0x30, id, action_id, timeoutMsOrNil, params]`. `id` is the client envelope id used for the correlated response; `timeoutMs` is a non-negative integer or `nil` and may only shorten the server deadline; `params` is a sparse field array of `field_index, value` entries.
- `ActionForward` uses the fixed seven-element tuple `[0x31, execId, userId, actionId, params, claimsMap, namespace]`. `execId` is minted by the server for this execution and is the only cross-connection correlation key; `userId` is `bin16` from the action's bound scope; `params` is the caller's sparse field array. `claimsMap` is a MessagePack map of string keys to claim values: the caller's session claims projected through the action's schema `claims` list when each forward is encoded, so a claim added or replaced by `AuthRefresh` affects subsequent calls, not forwards already encoded. Keys absent from the caller's session are omitted; the map is present (possibly empty) on every forward. `namespace` is the caller's namespace for the action's bound scope; workers read it instead of their own bound namespace. Tuples of any other length are invalid.
- `ActionReply` is the tuple `[0x32, id, execId, ok, payload]`. When `ok` is `true`, `payload` is a sparse field array of return fields. When `ok` is `false`, `payload` is an error tuple `[code, message]`. The `id` satisfies the standard client envelope but the server does not answer `ActionReply`. The server accepts a reply only from the worker the call was forwarded to; unknown or foreign replies are discarded. Workers send `ActionReply` only for synchronous actions; a reply received for an asynchronous execution id is discarded.
- `ActionRegister` is the tuple `[0x33, id, action_ids, patternOrNil]`. `action_ids` is an array of action ids. Only service sessions may register: a session-less connection gets `SESSION_NOT_READY`, any other session `PERMISSION_DENIED`. Unknown ids fail with `SCHEMA_VALIDATION_FAILED`, and the whole message is validated before any registration changes. With `nil`, each action registers for the worker's bound namespace in that action's scope, which must be ready (`SESSION_NOT_READY` otherwise); the namespace is derived from the worker's resolved scopes, not carried on the wire. With a `pattern`, the actions register for every namespace the pattern matches and no scope is required. Patterns use the authorization namespace grammar: segments split on `:`, `*` or `{name}` matches exactly one segment, and empty segments fail with `INVALID_MESSAGE_FORMAT`. Registering the same pattern again is idempotent. A connection may hold 64 distinct patterns; more fail with `RESOURCE_EXHAUSTED`. Pattern registrations are not affected by bound-scope changes and end with the connection.
- `ActionUnregister` is the tuple `[0x34, id, action_ids | nil]`. It removes the sender's exact and pattern registrations for the listed actions, or all of them for `nil`; unknown ids fail with `SCHEMA_VALIDATION_FAILED`. The server flushes the worker's staged async forwards, removes the registrations, delivers every frame already queued for the worker, and then answers `ok`, so no `ActionForward` follows the `ok`. Pending sync calls stay bound to the worker and still resolve through `ActionReply`.
- **Routing.** A call goes to an exact registration for its `(scope, namespace, action)`, chosen round-robin. Without one, it goes to a pattern registration for the action whose pattern matches the caller's namespace; among several, the server picks the connection with the highest rendezvous hash of `(connection id, namespace)`, so one namespace keeps reaching the same connection while the registered set is unchanged, and adding or removing a connection moves only that connection's share. With neither, the call fails with `NO_ACTION_WORKER` and was not forwarded. Public routing guarantees are owned by [Actions API](../../docs/reference/actions.md#dispatchers-pattern-registration).
- A worker that disconnects fails its pending sync calls with `WORKER_DISCONNECTED`, except calls already past their deadline, which fail with `ACTION_TIMEOUT`.
- `0x31` is a server-only message type. Application clients sending it are rejected with `INVALID_MESSAGE_TYPE`.
- `0x32` (`ActionReply`) is accepted only from the worker the call was forwarded to.
- `0x33` (`ActionRegister`) is accepted only from service sessions.
- A synchronous `ActionCall` success responds `ok` with `value` set to the validated returns sparse field array. Return-payload validation failures reject the caller's pending call with `SCHEMA_VALIDATION_FAILED`; a worker error tuple rejects it with the carried code.

## Scoped Session Rules

- `StoreSetNamespace` and `PresenceSetNamespace` establish independent scoped sessions.
- Store operations before store scope readiness return `SESSION_NOT_READY`.
- Presence operations before presence scope readiness return `SESSION_NOT_READY`.
- Action calls and exact registrations require the action's bound scope (store or presence per the schema `scope`) to be ready; otherwise they return `SESSION_NOT_READY`. Pattern registrations require no scope.
- Every successful `StoreSetNamespace` and `PresenceSetNamespace` returns the connection's internal `users.id` as bin16; the SDK uses that canonical UUID for self-filtering.
- External JWT and anonymous subjects remain server-internal after ticket exchange and are not sent over WebSocket.
- A superseded namespace resolution must not activate an older scope.
- When `users.namespaced` forbids cross-namespace switching on a connection, the server returns `NAMESPACE_SWITCH_REJECTED`.

## Liveness Probing

A broken network path can leave the WebSocket open. Server and client liveness use separate mechanisms (ADR-015).

**Server side.** WebSocket control Ping/Pong behavior and idle timeout are defined in [Networking](./networking.md).

**Client side.** A browser cannot emit a control Ping frame. It uses the correlated MessagePack `Ping` request (type `0x02`), which requires an established WebSocket but no resolved scope.

- `Ping` is the two-element tuple `[0x02, id]`. Only this exact tuple uses the dedicated fast path. A longer Ping array is subject to ordinary request rate limiting and is then rejected with `INVALID_MESSAGE_FORMAT`. The server normally answers a minimal Ping with correlated `ok`; a Ping rejected by its dedicated limit receives correlated `RATE_LIMITED`.
- Any correlated `ok`, `error`, `WriteCommitted`, or `WriteError` for a client-originated request proves a round trip. Server pushes and uncorrelated errors do not.

The server fast path and limiter are specified in [Message Handler](./message-handler.md). Client probe scheduling is specified in the [TypeScript SDK](./typescript-sdk.md); its developer-visible behavior is defined in [Connection Management](../../docs/reference/connection.md).

## Token Expiry Notification

Token expiry is signalled in two steps, so a client can replace its token without losing the connection.

1. **Notification.** When a token expires, the server sends an `error` carrying `TOKEN_EXPIRED`. It is **uncorrelated**: `id` is omitted because no request is being answered, and the message must not resolve or reject an unrelated pending request. The connection stays open.
2. **Refresh window.** The client answers with `AuthRefresh`. If the refreshed credentials carry the same projected claims, the session updates in place and active scopes continue. If the claims changed, the server answers `ok`, then closes with `SESSION_CLAIMS_CHANGED` and `4007`; the client reconnects with the new token and re-authorizes. The window is bounded by the server's configured `tokenGracePeriodSeconds`.
3. **Termination.** If no valid replacement is submitted before the window closes (no provider, provider failure, or timeout), the server sends `ServerDisconnect` with code `TOKEN_EXPIRED` and closes with `4006`. A submitted but invalid, expired, or subject-mismatched token instead fails immediately with `AUTH_FAILED` and `4001`.

The notification is therefore the normal path and the disconnect is the fallback. A client that has no way to obtain a token receives the notification, cannot act on it, and is terminated when the window closes.

## Close Codes

Classified server-initiated closes pair `ServerDisconnect` with a WebSocket close code. The in-band message is best-effort: a connection already over its backpressure limit may drop the frame, leaving the close code as the only signal.

| Close code | Meaning | `ServerDisconnect` code |
|------------|---------|--------------------------|
| `4001` | Submitted credentials are invalid or the session identity cannot be authenticated. | `AUTH_FAILED` |
| `4002` | Server is draining or restarting. | `SERVER_SHUTDOWN` |
| `4004` | Outbound buffer exceeded the per-connection limit. | `BACKPRESSURE_LIMIT` |
| `4005` | Server connection cap reached. | `MAX_CONNECTIONS` |
| `4006` | Session token expired and the refresh window closed. | `TOKEN_EXPIRED` |
| `4007` | Refreshed credentials carry different session claims; reconnect to re-authorize. | `SESSION_CLAIMS_CHANGED` |

`4000`–`4999` is the private-use range, so these cannot collide with codes assigned by the WebSocket specification. A close code outside this set was not produced by ZyncBase (a proxy, load balancer, or the peer sent it) and must not be interpreted as a ZyncBase reason.

Because the in-band `ServerDisconnect` is best-effort, the close code alone must be unambiguous. `4001`, `4006`, and `4007` are therefore distinct: a rejected credential cannot be recovered by replacing the token, an expired one can, and a claims-changing refresh must reconnect rather than continue on the old session.

For a classified close, the server best-effort sends `ServerDisconnect` followed by a WebSocket close frame carrying the mapped code. A raw transport close has no ZyncBase code and is unclassified.

Client-initiated closes carry no ZyncBase code. A client closing its own socket already knows why, and one would imply a server-originated reason it did not produce.

## Extensibility

- Additive fields are allowed when older decoders can safely ignore them.
- New message types must be added to `MessageType` (`src/wire/message_type.zig`), the message routing switch in `src/message_handler.zig`, the SDK registry in `sdk/typescript/client/src/connection_wire.ts`, this file, and the [Message Type Registry](#message-type-registry) in the same change.
- New public errors must be added to `src/wire/errors.zig`, `sdk/typescript/client/src/errors.ts`, and [Error Taxonomy](./error-taxonomy.md).
- Breaking wire changes are acceptable during the current green-field stage, but the docs and SDK must move in the same commit.

## Related Specifications

- [Message Handler](./message-handler.md)
- [Query Grammar](./query-grammar.md)
- [Schema Grammar](./schema-grammar.md)
- [Presence Internals](./presence-internals.md)
- [TypeScript SDK](./typescript-sdk.md)
