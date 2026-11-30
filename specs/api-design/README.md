# ZyncBase API Design Specifications

This directory documents the public SDK and configuration contracts for developers using ZyncBase.

## API Categories

ZyncBase's API is divided into three primary namespaces to separate persistent state, ephemeral peer awareness, and backend-enforced business logic.

### 1. Store API ([store-api.md](./store-api.md))
For durable, synchronized data. Store values are validated against your schema and sent to subscribed clients.
- **CRUD Operations**: Get, Set, and Remove data by path.
- **Conditional Writes & Increments**: Compare-and-set writes with `if`, and atomic integer field updates with `store.increment`.
- **Query API**: Filter, sort, and search through data.
- **Batch Operations**: Perform multiple write operations atomically, including per-operation preconditions and increments.
- **Query Language**: See [Query Language Reference](./query-language.md) for the Prisma-inspired DSL syntax.

### 2. Presence API ([presence-api.md](./presence-api.md))
For ephemeral, transient user awareness (cursors, typing indicators). Data is kept only in memory and is automatically wiped when a user disconnects.
- **Methods**: Set, Get, and Subscribe to user presence.

### 3. Actions API ([actions-api.md](./actions-api.md))
For private calls and streams between clients and backend workers. Action messages are schema-validated and remain separate from peer-visible presence.
- **Methods**: `client.actions.call` (Client) and `server.actions.handle` (Worker).
- **Execution Tiers**: Inherent sync RPC vs. async streaming derived from `schema.json`.
- **Namespace Scope**: Per-action `scope` binds to the store (default) or presence scope.
- **Authorization**: `actions` rules in `authorization.json` control invocation and worker registration.

## Lifecycle & Setup

### React Bindings ([react-api.md](./react-api.md))
Thin hook layer (`@zyncbase/client/react`) over Store, Presence, Actions, and connection lifecycle:
- **Provider & Hooks**: `ZyncBaseProvider`, `useQuery`, `useListen`, `useAction`, `usePresence`, `useSyncStatus`, `useClient`.
- **Contract**: triad return states, `skip` sentinel, no `useMutation` (writes via `useClient`), Suspense deferred.
- **Status**: implemented (`@zyncbase/client/react`, React 19 optional peer); acceptance criteria in the spec.

### Connection Management ([connection-management.md](./connection-management.md))
SDK client lifecycle:
- Creating clients (`createClient` options)
- Connecting, disconnecting, reconnection strategy
- Namespace switching at runtime
- Event listeners and connection status

### Configuration Files

- [Server Configuration](./configuration.md) — `zyncbase-config.json` and environment variables.
- [Schema](./schema.md) — `schema.json` declarations.
- [Authorization](./authorization.md) — `authorization.json` rules.
- [Schema Migrations](./schema-migrations.md) — Developer-written data migrations.

### Server Configuration ([configuration.md](./configuration.md))
Runtime settings, authentication setup, environment variables, and configuration paths.

## Error Handling ([error-handling.md](./error-handling.md))
- `ZyncBaseError` interface and error codes
- Error propagation model (try/catch vs events)
- Write failure reporting
- Error categories, public codes, and retry policy

---

These documents describe behavior visible to SDK users and application developers.
