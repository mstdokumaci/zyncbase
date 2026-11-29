# Error Taxonomy

This file is the canonical public error catalog for implementation docs. Other implementation specs may mention local Zig errors when describing control flow, but they should link here for public codes and retry behavior instead of duplicating tables.

## Source Files

- `src/wire/errors.zig` owns server-side mapping from Zig errors to public wire codes.
- `sdk/typescript/src/errors.ts` owns the SDK `ErrorCodes`, category derivation, retryability, and `ZyncBaseError` shape.
- `src/wire/encode.zig` owns the encoded error response and write-error push payloads.
- `src/message_handler.zig` owns request error propagation for WebSocket operations.

## Public Error Object

All server errors are encoded as a normal wire error response or a write-error push:

| Field | Meaning |
|-------|---------|
| `code` | Stable uppercase public code from this catalog. |
| `message` | Human-readable diagnostic. Not a stable parsing target. |
| `retryAfter` | Optional retry delay in milliseconds, currently used by rate limiting. |
| `phase` | Always `"write"` on `WriteError` pushes. The SDK tags write request errors with `"accept"`. |
| `batchIndex` | Optional on `WriteError` pushes when a failing batch operation can be identified. |

SDK errors are surfaced as `ZyncBaseError` with `code`, `message`, `category`, `retryable`, optional `retryAfter`, optional `requestId`, and optional SDK-local `details`.

## Categories

| Category | Retryable | Owner | Notes |
|----------|-----------|-------|-------|
| `authentication` | No | Server + SDK | Token/ticket/session identity problems. The caller must refresh or reconnect; `SESSION_CLAIMS_CHANGED` reconnects automatically. |
| `authorization` | No | Server + SDK | Authorization rules denied access. |
| `state` | No | Server + SDK | Scope, namespace, subscription, or row state is not valid for the request. |
| `validation` | No | Server + SDK | Request payload, path, schema, query, or message format is invalid. |
| `client` | No | SDK + server limits | Client-side path/batch/size issues. |
| `rate_limit` | Yes | Server + SDK | SDK may retry after `retryAfter`; callers can opt out. |
| `server` | Yes | Server + SDK | Bounded retry only; persistent failures are operational issues. `RESOURCE_EXHAUSTED` is not retryable, and action results (`ACTION_TIMEOUT`, `WORKER_DISCONNECTED`) are never auto-retried. |
| `network` | Yes | SDK | Local WebSocket/connectivity failures before a server error exists. |
| `unknown` | No | SDK | Fallback for unrecognized codes. Treat as non-retryable until classified. |

## Public Catalog

| Code | Category | Origin | Meaning |
|------|----------|--------|---------|
| `AUTH_FAILED` | `authentication` | Server | Identity verification failed or the connection lacks required external identity. |
| `TOKEN_EXPIRED` | `authentication` | Server | Session token expired. The client is notified and may replace the token in place before the connection is terminated. |
| `SESSION_CLAIMS_CHANGED` | `authentication` | Server | Refreshed credentials carry different session claims. The server answers `ok`, closes with `4007`, and the client reconnects to re-authorize. |
| `NAMESPACE_UNAUTHORIZED` | `authorization` | Server | Namespace-level authorization denied access. |
| `PERMISSION_DENIED` | `authorization` | Server | Store, presence, or action rule denied the operation. |
| `SESSION_NOT_READY` | `state` | Server | Store/presence operation arrived before the required scoped session was ready. |
| `PRECONDITION_FAILED` | `state` | Server | A conditional write's `if` predicate did not hold, or an atomic increment's result was NULL, out of range, or would overflow. The write was not applied. Non-retryable automatically; the application may retry after re-reading (ADR-023). |
| `REQUEST_SUPERSEDED` | `state` | Server | A newer scope request superseded in-flight work (scope resolution or a pending action call). |
| `NAMESPACE_SWITCH_REJECTED` | `state` | Server | Namespace switching is forbidden for the active `users.namespaced` model. |
| `SUBSCRIPTION_NOT_FOUND` | `state` | Server | Requested subscription id is not known for the connection. |
| `NO_ACTION_WORKER` | `state` | Server | No connected worker is registered for the action in the bound scope and namespace. |
| `COLLECTION_NOT_FOUND` | `validation` | Server | Store table/collection is not present in the loaded schema. |
| `FIELD_NOT_FOUND` | `validation` | Server | Referenced field is not present in the table schema. |
| `IMMUTABLE_FIELD` | `validation` | Server | Request attempted to write a protected system field. |
| `SCHEMA_VALIDATION_FAILED` | `validation` | Server | Value failed type, constraint, or required-field validation. |
| `UNIQUE_CONSTRAINT_VIOLATED` | `validation` | Server | Write collided with a schema-declared unique constraint in the row's effective namespace. Non-retryable; the client must change the value. Constraint names are not included in the payload. |
| `INVALID_FIELD_NAME` | `validation` | Server | Field name contains a forbidden sequence or identifier shape. |
| `INVALID_ARRAY_ELEMENT` | `validation` | Server | Array field contains a nested array/object or other unsupported element. |
| `INVALID_MESSAGE` | `validation` | Server | Request payload is malformed for the selected message type. |
| `INVALID_MESSAGE_FORMAT` | `validation` | Server | MessagePack envelope or required scalar field is malformed/missing. |
| `INVALID_MESSAGE_TYPE` | `validation` | Server | Transport frame or message type is unsupported. |
| `INVALID_PATH` | `client` | SDK | Client path parsing failed before the request was sent. |
| `BATCH_TOO_LARGE` | `client` | Server + SDK | Batch exceeds the configured maximum operation count. |
| `MESSAGE_TOO_LARGE` | `client` | Server + SDK | Payload exceeded configured parser or message-size limits, or a filter exceeded 64 conditions or 1024 `in`/`notIn` items. |
| `RESPONSE_TOO_LARGE` | `client` | Server | Store read response exceeded `security.maxQueryResponseSize`, or a query without `limit` matched more than 10000 rows. Narrow the query or page it with `limit` and a cursor. A failed subscribe is unregistered. |
| `RATE_LIMITED` | `rate_limit` | Server | A per-connection request or Ping limit rejected the message, or the server's write or read queue was full. A refused write was not applied. |
| `RESOURCE_EXHAUSTED` | `server` | Server | A subscribe exceeded the per-connection cap (4,096) or `security.maxSubscriptions`. Not retryable. Release subscriptions on this connection: that is required if the connection is at 4,096, and it also frees server-wide capacity. Server-wide capacity also returns when subscriptions on other connections are released or an operator raises `security.maxSubscriptions`. |
| `MAX_CONNECTIONS` | `rate_limit` | Server | Server connection cap reached; the connection was not accepted. |
| `ACTION_TIMEOUT` | `server` | Server | Sync action worker failed to reply before the server deadline. The action may still execute; action calls are never auto-retried. |
| `WORKER_DISCONNECTED` | `server` | Server | Worker disconnected while processing a sync action. The action may have partially executed; action calls are never auto-retried. |
| `INTERNAL_ERROR` | `server` | Server | Unclassified internal failure. This is a bug or operational problem. |
| `ENGINE_UNHEALTHY` | `server` | Server | Storage/write engine is degraded and cannot complete the request now. |
| `SERVER_SHUTDOWN` | `server` | Server | Server is draining or restarting and closed the connection. |
| `CONNECTION_FAILED` | `network` | SDK | WebSocket connection failed or closed unexpectedly. |
| `BACKPRESSURE_LIMIT` | `network` | Server | Outbound buffer exceeded the per-connection limit; the peer is not consuming fast enough. |
| `TIMEOUT` | `network` | SDK | A store write's outcome did not arrive within `writeTimeoutMs`. The write may still commit. |

## Disconnect Codes

`ServerDisconnect.code` uses a subset of the [Public Catalog](#public-catalog). Classified WebSocket close-code mappings are owned by [Wire Protocol](./wire-protocol.md#close-codes). If neither a classified message nor close code reaches the SDK, including after a raw uWebSockets idle-reaper close, it reports `CONNECTION_FAILED`.

| `ServerDisconnect` code | Retryable | Client behavior |
|-------------------------|-----------|-----------------|
| `AUTH_FAILED` | No | Credentials are broken; stop retrying until they change. |
| `TOKEN_EXPIRED` | No | The refresh window closed without a replacement. Reconnect with a fresh ticket. |
| `SESSION_CLAIMS_CHANGED` | Yes | Reconnect with the refreshed token; every registration is re-authorized on the new connection. |
| `SERVER_SHUTDOWN` | Yes | Reconnect on the standard backoff. |
| `BACKPRESSURE_LIMIT` | Yes | Reconnect; reduce subscription fan-out if it recurs. |
| `MAX_CONNECTIONS` | Yes | Reconnect on the standard backoff. |

Any other `ServerDisconnect` code is treated as `INTERNAL_ERROR`: not retryable, and a bug or operational problem on the server.

`retryable` states whether the SDK reconnects on the normal backoff, not whether the cause is resolved. A retryable close can recur if its cause is unchanged.

`ServerDisconnect` carries no `retryAfter`; its payload is exactly `code` and `message`. Capacity and rate signals pace a reconnecting client through the SDK's backoff schedule rather than a server-supplied delay.

## Internal Error Mapping Rules

- Internal Zig errors are not public API. They map to the closest public code in `src/wire/errors.zig`.
- Parser limit failures currently map to `MESSAGE_TOO_LARGE` or `INVALID_MESSAGE_FORMAT`; do not document separate public MessagePack limit codes unless they are added to `src/wire/errors.zig` and the SDK.
- SQLite, cache, checkpoint, and allocator failures are operational/internal details. They should map to `ENGINE_UNHEALTHY` or `INTERNAL_ERROR` unless a user-facing public error code is intentionally added.
- Authorization failures map to `NAMESPACE_UNAUTHORIZED` only for namespace admission. Store, presence, and action operation denials map to `PERMISSION_DENIED`.
- Writer failures use the same code catalog inside `WriteError` pushes; top-level `phase` and optional `batchIndex` fields explain where the failure happened.

## Propagation

- Synchronous request failures: `MessageHandler.handleMessage` catches the Zig error, converts it with `wire.getWireError`, and sends an error response with the request id.
- Asynchronous scope resolution failures: background resolution checks `scope_seq`; superseded work reports `REQUEST_SUPERSEDED` or is dropped if no longer relevant.
- Writer failures: the writer emits `WriteError` with the write's request id when a store write fails after the immediate request phase.
- Local SDK failures: the SDK creates `ZyncBaseError` directly for path validation, write timeout, and connection failures.
- Token expiry first emits an uncorrelated `TOKEN_EXPIRED` error (`id` omitted); the terminal disconnect behavior is defined above.

## Retry Policy

| Category | SDK auto-retry | User action |
|----------|----------------|-------------|
| `network` | Yes | None unless reconnect keeps failing. |
| `rate_limit` | Yes, honoring `retryAfter` when available | Reduce request rate if sustained. |
| `server` | Bounded retry, except `RESOURCE_EXHAUSTED` and action results (not retried) | Inspect server health if persistent. |
| `authentication` | No (except `SESSION_CLAIMS_CHANGED`, which reconnects) | Refresh credentials or reconnect. |
| `authorization` | No | Fix rules, namespace, or caller identity. |
| `state` | No | Wait for scope readiness, resubscribe, or reconnect depending on the code. |
| `validation` | No | Fix request shape/schema/query. |
| `client` | No | Fix SDK call site or reduce payload/batch size. |

Store writes are never auto-retried by the SDK, regardless of category: a resent write could commit after a later write from the same client (ADR-018).

Action call results are never auto-retried by the SDK, regardless of category: a retried call may already have executed. Retry policy for actions is an application decision. For action calls, `PERMISSION_DENIED` covers `invoke` rule denials. Invalid parameters use their mapped validation codes, including `SCHEMA_VALIDATION_FAILED` for schema errors and `INVALID_ARRAY_ELEMENT` for nested array or map elements. Invalid worker return payloads use `SCHEMA_VALIDATION_FAILED`.

`server` retries are capped by the SDK's `maxServerRetries` option (default: 3).

## Related Specifications

- [Wire Protocol](./wire-protocol.md) - Error response and `WriteError` push shape.
- [Message Handler](./message-handler.md) - Request propagation path.
- [TypeScript SDK](./typescript-sdk.md) - SDK error object and pending request handling.
- [ADR-019](../architecture/adrs.md#adr-019-error-taxonomy-and-sdk-error-handling) - Error taxonomy decision.
