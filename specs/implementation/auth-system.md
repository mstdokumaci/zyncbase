# Authorization Runtime

The public authorization rules and their meaning live in [API Authorization](../../docs/reference/authorization.md). This document maps runtime checks to their implementation.

## Runtime Flow

Authorization has two points of entry. Session setup resolves the requested namespace and user scope. Store and presence operations then use that resolved scope and the parsed rules to decide whether the request can proceed.

The session resolver consumes background scope-resolution results on the owning event loop. A scope that has not resolved cannot serve store or presence operations. A rejected namespace stays blocked for that connection.

Store and presence checks use the authorization configuration loaded at startup.

## Source Files

| File | Responsibility |
|------|----------------|
| `src/authorization/pattern.zig` | Matches namespace patterns and binds captured segments. |
| `src/authorization/evaluate.zig` | Resolves in-memory values and evaluates authorization expressions. |
| `src/authorization/store.zig` | Applies read and write rules to store operations. |
| `src/authorization/presence.zig` | Applies read, write, and shared-write rules to presence operations. |
| `src/authorization/defaults.zig` | Builds the default playground rules when no authorization file is configured. |
| `src/authorization/session_resolver.zig` | Installs background scope-resolution results on the owning event loop. |

The parser and predicate-lowering path is documented in [Authorization Parsing](./auth-grammar.md).

## Runtime Invariant

Store and presence operations stay unavailable until the connection's namespace scope is ready.

## Related Specifications

- [Authorization Parsing](./auth-grammar.md)
- [Authentication Exchange](./auth-exchange.md)
- [Query Grammar](./query-grammar.md)
- [Security](./security.md)
- [ADR-016: Authentication and Authorization](../architecture/adrs.md#adr-016-authentication-authorization-and-the-trust-boundary)
