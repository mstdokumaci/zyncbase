---
title: Error Handling
description: ZyncBaseError structure, error propagation, optimistic rollback, public error catalog, disconnect codes, and retry policy.
---

# Error Handling

This document defines the errors returned to SDK consumers and the retry rules they can expect.

---

## The ZyncBaseError Object

All errors surfaced to SDK consumers use a consistent typed object:

```typescript
interface ZyncBaseError extends Error {
  code: string;                          // Machine-readable code (e.g., 'RATE_LIMITED')
  category: string;                   // Stable error category
  retryable: boolean;                    // Whether SDK policy may retry this error category
  retryAfter?: number;                   // ms to wait before retry (server-provided)
  requestId?: number;                    // ID of the failed request, if known
  path?: string[];                       // Affected data path, if applicable
  details?: {
    phase?: 'accept' | 'write';           // Request acceptance or writer-thread outcome
    batchIndex?: number;                  // Failed batch operation, when known
    [key: string]: unknown;
  };
}
```

`retryable` describes SDK policy for the error category. It does not mean the SDK will replay every operation, and it does not forbid an application from retrying manually. A write `TIMEOUT` leaves the outcome ambiguous because the write may still commit.

---

## Error Propagation

Errors reach the developer through four channels:

### 1. `try/catch` on async methods

Methods that return a `Promise` throw `ZyncBaseError` directly:

```typescript
try {
  await client.connect()
} catch (error: ZyncBaseError) {
  if (error.code === 'AUTH_FAILED') {
    // Handle authentication error
  }
}
```

Mutation promises resolve when the write commits. When the server reports a rejection, it carries one of two phases:

- `phase: "accept"`: the server rejected the request before the writer owned it.
- `phase: "write"`: the writer rejected the write.

`TIMEOUT` and connection failures reject without a `details.phase` because no server outcome arrived. They are ambiguous: they do not establish that the write was refused or rejected, or that it failed to commit. See [Write Failure Reporting](#write-failure-reporting).

```typescript
try {
  await client.store.set('tasks.t1.status', 'done')
} catch (error: ZyncBaseError) {
  if (error.details?.phase === 'write') {
    // The writer rejected this write
  }
}
```

### 2. `client.on('error', ...)` for connection and systemic errors

The global error event surfaces connection-level errors and every store operation failure, including failures of writes nobody awaits:

```typescript
client.on('error', (error: ZyncBaseError) => {
  console.error(error.code, error.message)
})
```

### 3. WriteError messages

Writer failures arrive as `WriteError`s. They carry the write's request id, and the SDK rejects that write's promise with them.

A write the SDK showed optimistically reverts when it fails, whatever the failure: an accept-phase `error`, a `WriteError`, a timeout, or a disconnect. The SDK removes only that write's overlay, then recomputes the displayed value from committed state plus any remaining pending writes; earlier or later pending writes to the same document stay visible. The value returns to committed state only when no pending write remains. Subscriptions and listens deliver the recomputed value again before the promise rejects. `WriteError` is used for user feedback and diagnostics.

### 4. React and Solid hooks

React `useQuery` and `useListen` return subscription errors in the `error` field.
The React `<ZyncBaseProvider onError>` subscribes to client-level errors.
See [React API](./react.md#loading-and-errors).

Solid `createQuery` and `createListen` report subscription errors in the `error` field of their state objects.
`createPresence` state has no `error` field.
The Solid `<ZyncBaseProvider onError>` subscribes to client-level errors.
See [Solid API](./solid.md#loading-and-errors).

---

## Write Failure Reporting

ZyncBase separates state delivery from write outcome reporting:

1. Subscription callbacks are the authoritative channel for committed observable state.
2. Every write rejects its promise when the server refuses it or the writer rejects it.
3. Batch write errors include `details.batchIndex` when the failing operation is known.
4. `PRECONDITION_FAILED` means the write did not apply: a conditional `if` did not hold, the row was missing, or an increment was NULL, out of range, or would overflow. No subscription delta is emitted. The application may retry after re-reading.
5. Increments are not idempotent. A manual retry after an ambiguous connection failure or timeout may apply twice; there is no write dedupe.

A write that gets no outcome within `writeTimeoutMs` (default 30 s) rejects with `TIMEOUT`. A timeout or a disconnect does not imply the write was aborted or failed to commit: its optimistic value reverts, and if it committed, the delta brings it back. After reconnect, subscriptions remain the source of truth for final state.

---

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
| `AUTH_FAILED` | `authentication` | Server, SDK | Identity verification failed, the connection lacks required external identity, or `auth.tokenProvider` resolved `null`. In the SDK this is an `AuthRequiredError`: a non-retryable `ZyncBaseError` subclass, so `instanceof AuthRequiredError` means "stop retrying until credentials change". |
| `TOKEN_EXPIRED` | `authentication` | Server | Session token expired. The client is notified and may replace the token in place before the connection is terminated. |
| `SESSION_CLAIMS_CHANGED` | `authentication` | Server | Refreshed credentials carry different session claims. The server answers `ok`, closes with `4007`, and the client reconnects to re-authorize. |
| `NAMESPACE_UNAUTHORIZED` | `authorization` | Server | Namespace-level authorization denied access. |
| `PERMISSION_DENIED` | `authorization` | Server | Store, presence, or action rule denied the operation, or a session that is not a service session (including anonymous ones) tried to register or unregister action handlers. |
| `SESSION_NOT_READY` | `state` | Server | Store/presence operation, action call, or exact action registration arrived before the required scoped session was ready, or a connection with no authenticated identity tried to register or unregister action handlers. |
| `PRECONDITION_FAILED` | `state` | Server | A conditional write's `if` predicate did not hold, or an atomic increment's result was NULL, out of range, or would overflow. The write was not applied. Re-read state before deciding whether to try again. |
| `REQUEST_SUPERSEDED` | `state` | Server | A newer scope request superseded in-flight work (scope resolution or a pending action call). |
| `NAMESPACE_SWITCH_REJECTED` | `state` | Server | Namespace switching is forbidden for the active `users.namespaced` model. |
| `SUBSCRIPTION_NOT_FOUND` | `state` | Server | Requested subscription id is not known for the connection. |
| `NO_ACTION_WORKER` | `state` | Server + SDK | No connected worker is registered for the action in the bound scope and namespace, either exactly or through a pattern. Dispatchers also return it for calls they cannot serve ([Backend & Dev API](./backend.md#createactiondispatcheroptions)). The action was not executed, so calling again is safe. |
| `COLLECTION_NOT_FOUND` | `validation` | Server | Store table/collection is not present in the loaded schema. |
| `FIELD_NOT_FOUND` | `validation` | Server | Referenced field is not present in the table schema. |
| `IMMUTABLE_FIELD` | `validation` | Server | Request attempted to write a protected system field. |
| `SCHEMA_VALIDATION_FAILED` | `validation` | Server | Value failed type, constraint, or required-field validation. |
| `UNIQUE_CONSTRAINT_VIOLATED` | `validation` | Server | Write collided with a schema-declared unique constraint in the row's effective namespace. Non-retryable; the client must change the value. Constraint names are not included in the payload. |
| `INVALID_FIELD_NAME` | `validation` | Server | Field name contains a forbidden sequence or identifier shape. |
| `INVALID_ARRAY_ELEMENT` | `validation` | Server | Array field contains a nested array/object or other unsupported element. |
| `INVALID_MESSAGE` | `validation` | Server | Request payload is malformed for the selected message type. |
| `INVALID_MESSAGE_FORMAT` | `validation` | Server | A request or required field has an invalid format. |
| `INVALID_MESSAGE_TYPE` | `validation` | Server + SDK | Unknown or unsupported client message type ID. The SDK also maps WebSocket close code `1003` (non-binary frame) to this non-retryable error. |
| `INVALID_PATH` | `client` | SDK | Client path parsing failed before the request was sent. |
| `BATCH_TOO_LARGE` | `client` | Server + SDK | Batch exceeds the configured maximum operation count. |
| `MESSAGE_TOO_LARGE` | `client` | Server + SDK | Payload exceeded configured parser or message-size limits, or a filter exceeded 64 conditions or 1024 `in`/`notIn` items. |
| `RESPONSE_TOO_LARGE` | `client` | Server | Store read response exceeded `security.maxQueryResponseSize`, or a query without `limit` matched more than 10000 rows. Narrow the query or page it with `limit` and a cursor. A failed subscribe is unregistered. |
| `RATE_LIMITED` | `rate_limit` | Server | A per-connection request or Ping limit rejected the message, or the server's write or read queue was full. A refused write was not applied. |
| `RESOURCE_EXHAUSTED` | `server` | Server | A subscribe exceeded the per-connection cap (4,096) or `security.maxSubscriptions`, or an action registration exceeded the per-connection cap of 64 distinct patterns. Not retryable. Release subscriptions or unregister action patterns on this connection to free per-connection capacity; server-wide subscription capacity returns when subscriptions on other connections are released or an operator raises `security.maxSubscriptions`. |
| `MAX_CONNECTIONS` | `rate_limit` | Server | Server connection cap reached, globally or per subject; the connection was not accepted. |
| `ACTION_TIMEOUT` | `server` | Server | Sync action worker failed to reply before the server deadline, including a worker that disconnects after the deadline passed. The action may still execute; action calls are never auto-retried. |
| `WORKER_DISCONNECTED` | `server` | Server | Worker disconnected while processing a sync action, before its deadline. The action may have partially executed; action calls are never auto-retried. |
| `INTERNAL_ERROR` | `server` | Server | Unclassified internal failure. This is a bug or operational problem. |
| `ENGINE_UNHEALTHY` | `server` | Server | Storage/write engine is degraded and cannot complete the request now. |
| `SERVER_SHUTDOWN` | `server` | Server | Server is draining or restarting and closed the connection. |
| `CONNECTION_FAILED` | `network` | SDK | WebSocket connection failed or closed unexpectedly. |
| `BACKPRESSURE_LIMIT` | `network` | Server | Outbound buffer exceeded the per-connection limit; the peer is not consuming fast enough. |
| `TIMEOUT` | `network` | SDK | A store write's outcome did not arrive within `writeTimeoutMs`. The write may still commit. |

## Disconnect Codes

`ServerDisconnect.code` uses a subset of the [Public Catalog](#public-catalog). If the SDK cannot classify a disconnect, it reports `CONNECTION_FAILED`.

| `ServerDisconnect` code | Retryable | Client behavior |
|-------------------------|-----------|-----------------|
| `AUTH_FAILED` | No | Credentials are broken; stop retrying until they change. |
| `TOKEN_EXPIRED` | Only with `auth.tokenProvider` | The refresh window closed without a replacement. With a provider, the SDK reconnects and asks it for a fresh token; otherwise reconnect with a fresh ticket via `connect()`. |
| `SESSION_CLAIMS_CHANGED` | Yes | Reconnect with the refreshed token; every registration is re-authorized on the new connection. |
| `SERVER_SHUTDOWN` | Yes | Reconnect on the standard backoff. |
| `BACKPRESSURE_LIMIT` | Yes | Reconnect on normal backoff. See [Connection Management](./connection.md#reconnection-strategy) if it recurs. |
| `MAX_CONNECTIONS` | Yes | Reconnect on the standard backoff. A per-subject rejection succeeds once that subject frees a slot, so do not treat it as permanent. |

Any other `ServerDisconnect` code is treated as `INTERNAL_ERROR`: not retryable, and a bug or operational problem on the server.

`retryable` states whether the SDK reconnects on the normal backoff, not whether the cause is resolved. A retryable close can recur if its cause is unchanged.

`ServerDisconnect` carries no `retryAfter`; its payload is exactly `code` and `message`. Capacity and rate signals pace a reconnecting client through the SDK's backoff schedule rather than a server-supplied delay.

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

Store writes are never retried automatically. A write may commit after the client stops waiting for its result.

Action call results are never auto-retried by the SDK, regardless of category: a retried call may already have executed. Retry policy for actions is an application decision. For action calls, `PERMISSION_DENIED` covers `invoke` rule denials. Invalid parameters use their mapped validation codes, including `SCHEMA_VALIDATION_FAILED` for schema errors and `INVALID_ARRAY_ELEMENT` for nested array or map elements. Invalid worker return payloads use `SCHEMA_VALIDATION_FAILED`.

`server` retries are capped by the SDK's `maxServerRetries` option (default: 3).

## Related Reference Docs

- [Connection Management](./connection.md): Connection retry and reconnect behavior.
- [Store API](./store.md): Write outcomes and operation errors.
