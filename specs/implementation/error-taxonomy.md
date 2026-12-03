# Error Taxonomy

This document maps internal errors to the public codes defined in [API Error Handling](../api-design/error-handling.md). It also records the source path and propagation behavior.

## Source Files

- `src/wire/errors.zig` owns server-side mapping from Zig errors to public wire codes.
- `sdk/typescript/client/src/errors.ts` owns the SDK `ErrorCodes`, category derivation, retryability, and `ZyncBaseError` shape.
- `src/wire/encode.zig` owns the encoded error response and write-error push payloads.
- `src/message_handler.zig` owns request error propagation for WebSocket operations.

## Internal Error Mapping Rules

- `src/wire/errors.zig` maps internal Zig errors to the public codes listed in [API Error Handling](../api-design/error-handling.md).
- Parser limit failures map to `MESSAGE_TOO_LARGE` or `INVALID_MESSAGE_FORMAT`.
- SQLite, cache, checkpoint, and allocator failures map to `ENGINE_UNHEALTHY` or `INTERNAL_ERROR`.
- Authorization failures map to `NAMESPACE_UNAUTHORIZED` only for namespace admission. Store, presence, and action operation denials map to `PERMISSION_DENIED`.
- Writer failures use the same code catalog inside `WriteError` pushes; top-level `phase` and optional `batchIndex` fields explain where the failure happened.

## Propagation

- Synchronous request failures: `MessageHandler.handleMessage` catches the Zig error, converts it with `wire.getWireError`, and sends an error response with the request id.
- Asynchronous scope resolution failures: background resolution checks `scope_seq`; superseded work reports `REQUEST_SUPERSEDED` or is dropped if no longer relevant.
- Writer failures: the writer emits `WriteError` with the write's request id when a store write fails after the immediate request phase.
- Local SDK failures: the SDK creates `ZyncBaseError` directly for path validation, write timeout, and connection failures.
- Token expiry first emits an uncorrelated `TOKEN_EXPIRED` error (`id` omitted); [Connection Management](../api-design/connection-management.md) defines the terminal disconnect behavior.

## Related Specifications

- [API Error Handling](../api-design/error-handling.md) — Public error codes and retry behavior.

- [Wire Protocol](./wire-protocol.md) - Error response and `WriteError` push shape.
- [Message Handler](./message-handler.md) - Request propagation path.
- [TypeScript SDK](./typescript-sdk.md) - SDK error object and pending request handling.
- [ADR-019](../architecture/adrs.md#adr-019-error-taxonomy-and-sdk-error-handling) - Error taxonomy decision.
