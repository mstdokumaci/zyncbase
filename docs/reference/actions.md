---
title: Actions API
description: Schema-validated client RPCs and async streams routed to backend workers with typed errors and timeouts.
---

# Actions API Reference

The Actions API sends schema-validated calls from clients to backend workers. Actions are private to the caller and worker, and action messages are not stored as application records.

Actions are defined declaratively in `schema.json`. Whether an action is executed synchronously (as an RPC call) or asynchronously (as a fire-and-forget stream) is determined by its schema declaration: actions with a `returns` definition are synchronous; actions where `returns` is `null` or omitted are asynchronous. Each action is bound to the `store` or `presence` namespace scope (default `store`).

---

## Schema Definition

Declare action names, parameters, and return fields under `actions` in `schema.json`. See [Schema](./schema.md) for accepted fields and validation rules.

## Execution Tiers: Inherent Sync vs. Async

An action's operational mode is determined directly by the presence or absence of the `returns` object in `schema.json`:

| Feature | Async Action (`returns: null`) | Sync Action (`returns: { ... }`) |
| :--- | :--- | :--- |
| **Primary Use Case** | Ephemeral inputs (joystick, movement, telemetry) | Backend-enforced operations (purchases, RPC) |
| **Storage Impact** | Not stored | Not stored unless the worker writes to the store |
| **Acknowledgment** | Resolves when accepted for delivery | Resolves with the worker response |
| **Client Return Type** | `Promise<unknown>` (resolves to `undefined`) | `Promise<unknown>` |
| **Delivery** | At-most-once: no persistence, no redelivery, no failure report | Exactly one reply per call, or a typed failure |
| **Routing** | Round-robin to registered workers in the bound scope | Round-robin to registered workers in the bound scope |
| **Peer Visibility** | Private (Delivered to worker only) | Private (Delivered to caller only) |

> [!IMPORTANT]
> An action does not create a transaction. Use [`if`](./store.md) or [`store.increment()`](./store.md#storeincrementpath-by-options) for per-document atomic operations. Multiple writes in one handler can commit separately, so await a write before returning a result that depends on its commit. A timed-out call may already have executed. See [Error Handling](./errors.md) for retry behavior.

---

## Namespace Scope

Actions reuse the existing store and presence scopes; there is no separate action namespace.

- An action's `scope` (default `"store"`) selects which scope resolves its namespace and user identity.
- Calls and registrations require the bound scope to be ready. Before readiness they fail with `SESSION_NOT_READY`. The SDK requests the presence scope before the first presence-scoped call or registration on a session.
- Namespace admission uses the bound scope's existing rules: `storeFilter` for store-scoped actions, `presenceRead` for presence-scoped actions.
- Switch the namespace on the bound scope. The server removes that scope's registrations on that connection. The SDK registers the handlers again automatically. The new scope must be ready first. If the server rejects a registration, the SDK sends the error to `client.on('error')` callbacks. The handler stays unregistered. The SDK tries again at the next replay for that scope. A reconnect replays both scopes. The namespace switch call does not reject because of this registration error. Do not register the handlers again manually.
- Each action uses the scope declared for it in `schema.json`.

```typescript
const client = createClient({
  url: 'ws://localhost:3000',
  auth: { token },
  storeNamespace: 'room:1',
  presenceNamespace: 'room:1:document:lobby',
})
```

---

## Client API (`client.actions.call`)

Clients invoke actions through `client.actions.call(name, params, options?)`.

```typescript
// 1. Invoking an Asynchronous Action (e.g., game loop movement)
// Resolves immediately upon server forward-path admission (Promise<unknown>,
// resolving to undefined)
await client.actions.call('player_move', {
  direction: 'up',
  seq: 42,
});

// 2. Invoking a Synchronous Action (e.g., checkout)
// Awaits worker response. The server validates the runtime shape; the SDK
// exposes the result as unknown because the schema is received at runtime.
const result = (await client.actions.call('checkout', {
  cart_id: 'cart_123',
})) as { order_id: string; remaining_coins: number };

console.log(result.order_id, result.remaining_coins);
```

### Options (`ActionCallOptions`)

```typescript
interface ActionCallOptions {
  /**
   * Upper bound (in ms) on how long the server may wait for a sync action reply.
   * Defaults to 10000ms on the server. A smaller value only shortens the deadline.
   */
  timeoutMs?: number;
}
```

Example with a shortened timeout:

```typescript
try {
  const result = await client.actions.call('checkout', { cart_id: 'c1' }, {
    timeoutMs: 5000,
  });
} catch (err) {
  if (err.code === 'ACTION_TIMEOUT') {
    console.error('Checkout took too long');
  }
}
```

---

## Backend Worker API (`server.actions.handle`)

A worker is a client that handles actions. A backend service becomes a worker by connecting like any other client and satisfying the action's `register` authorization rule; the server then forwards that action's calls to it. Any client whose session passes the rule can be a worker. Workers handle actions using `server.actions.handle(name, handler)`.

> [!IMPORTANT]
> **Granting `register` is a trust decision.** A worker receives raw action params and replies on the action's behalf. Run workers as trusted backend service processes with service tokens, deployed alongside your infrastructure, and keep `register` rules narrow (for example, `$session.isService`, which no user token can satisfy).

Calling `server.actions.handle()` registers the handler locally and sends `ActionRegister` to the server. It returns a promise that resolves when the server accepts the registration. Registration requires the connection to be established with the action's bound scope ready; calling `handle()` before that throws `SESSION_NOT_READY`.

```typescript
import { serviceAuth } from '@zyncbase/backend';
import { createClient } from '@zyncbase/client';

// authorization.json grants it: "register": { "$session.isService": { "eq": true } }
const server = createClient({
  url: 'ws://localhost:3000',
  auth: serviceAuth({
    secret: process.env.ZYNCBASE_SERVICE_SECRET!,
    sub: 'service:room:1',
  }),
  storeNamespace: 'room:1',
  presenceNamespace: 'room:1:document:lobby',
});

await server.connect();

// Async Action Handler (no return value required)
await server.actions.handle('player_move', async (ctx, params) => {
  world.queueInput(ctx.userId, params.direction, params.seq);
});

// Sync Action Handler (must return an object matching the schema's returns definition)
await server.actions.handle('checkout', async (ctx, params) => {
  // One atomic statement: decrement only if the balance still covers it.
  try {
    await server.store.increment(['users', ctx.userId, 'coins'], -100, {
      if: { coins: { gte: 100 } },
    });
  } catch (err) {
    if (err.code === 'PRECONDITION_FAILED') {
      throw new ActionError('INSUFFICIENT_FUNDS', 'Balance is too low');
    }
    throw err;
  }

  // The increment is committed. This read is "balance now" — it may include
  // later writes from other workers.
  const user = await server.store.get(['users', ctx.userId]);

  return {
    order_id: server.utils.id(),
    remaining_coins: user.coins,
  };
});
```

### Registration Lifecycle

- Registrations are per-connection and removed on disconnect.
- A token refresh that changes the worker's projected claims closes the connection with `SESSION_CLAIMS_CHANGED`/`4007`. The worker reconnects and replays its registrations; `register` runs against the new `$session`, and a registration that no longer passes is rejected with `PERMISSION_DENIED` (the handler may already have executed).
- The SDK re-registers handlers automatically after reconnect.
- A namespace switch on the bound scope removes that scope's registrations. The SDK registers the handlers again when the new scope is ready.
- Round-robin provides no sticky routing: handlers must be stateless across invocations or share state explicitly.

#### Multiple Connections per User

Actions route to connections, not users. If two tabs of the same user call `server.actions.handle()` for the same action in the same namespace, both register as workers and calls alternate between them:

- A call may run in a different tab than the caller. Handlers must not depend on tab-local state (timers, media, DOM, device capabilities).
- Closing one tab unregisters only that tab and fails its in-flight sync calls with `WORKER_DISCONNECTED`. The server does **not** fail over to another registered tab, because retrying an action whose first attempt may have executed breaks the at-most-once contract.
- `ActionContext` exposes the caller's `userId`, not the connection. A handler cannot tell which tab invoked it, and there is no targeted routing to a specific connection.
- The same logical user action triggered from two tabs is two calls; deduplicate with an idempotency key in `params` plus a unique store row or `if` guard.

Run workers as dedicated service connections with a narrow `register` grant, not from user tabs. For a local-first app that must handle actions in a tab, elect one tab in application code (through the store or shared presence) instead of registering from every tab.

> [!WARNING]
> The `checkout` handler is safe for a single-document counter because `store.increment` + `if` is one atomic statement. It is still **not** a multi-step transaction: a handler that reads other documents, decides, and writes across them can interleave with another handler. Use a batch with per-op `if` for multi-document compare-and-set, or serialize that logic through a single worker. The returned `remaining_coins` is a post-commit read, not the value produced by this handler's write.

---

## Action Context (`ActionContext`)

Every worker handler receives an `ActionContext` containing verified request metadata injected by the Zig server:

```typescript
interface ActionContext {
  /** Canonical UUIDv7 string of the authenticated user resolved by the action's bound scope. */
  readonly userId: string;
  /** Active namespace of the action's bound scope. */
  readonly namespace: string;
  /**
   * Server-assigned execution id for this invocation. Matches the `execId`
   * carried by `ActionForward` and echoed by `ActionReply`.
   */
  readonly execId: number;
  /**
   * Caller session claims selected by the action's `claims` list.
   * The names match `$session.<field>` in authorization rules. A refreshed
   * token applies to later calls; an in-flight call keeps its original claims.
   * Missing claims are omitted. The value is `{}` when no claims are selected.
   */
  readonly claims: Readonly<Record<string, JsonValue>>;
}
```

Projection is server-side and read-only: handlers receive only the names the schema declares, never the full session claim set. To make a claim visible to a handler, add it to the action's `claims` list *and* map it in `authentication.session.claims`.

Worker-side cancellation is not part of this version: a caller timeout or disconnect does not stop a running handler. Handlers must assume they may run to completion even when the caller stopped waiting.

---

## Authorization

The action's scope determines which namespace rules apply. `invoke` rules authorize clients to call an action, while `register` rules authorize workers to handle it. See [Authorization](./authorization.md) for rule syntax and defaults.

## Error Handling & Timeouts

### Error Classes

| Class | Public Error Code | Category | Cause |
| :--- | :--- | :--- | :--- |
| `NoActionWorkerError` | `NO_ACTION_WORKER` | `state` | No connected worker is registered for this action in the bound namespace. |
| `ActionTimeoutError` | `ACTION_TIMEOUT` | `server` | Worker failed to reply before the server deadline. The action may still execute. |
| `WorkerDisconnectedError` | `WORKER_DISCONNECTED` | `server` | Worker disconnected while processing a sync action. The action may have partially executed. |
| `ActionValidationError` | `SCHEMA_VALIDATION_FAILED` | `validation` | Input params or worker return payload violated schema constraints. |
| `ActionExecutionError` | Custom (e.g. `INSUFFICIENT_FUNDS`) | `server` | Worker threw an application-level `ActionError`. |
| — | `PERMISSION_DENIED` | `authorization` | The `invoke` rule denied the call. |

### Timeout Semantics

- Client-side cancellation is not supported. A pending sync call settles when the worker replies, the server deadline expires (`ACTION_TIMEOUT`), the worker disconnects (`WORKER_DISCONNECTED`), the bound scope changes (`REQUEST_SUPERSEDED`), or the connection drops (`CONNECTION_FAILED`).
- The server owns the deadline: 10000ms default; `timeoutMs` may only shorten it. On expiry the caller rejects with `ACTION_TIMEOUT` and the pending entry is removed. The worker may still be executing; timeout means no response arrived, not that the action did not run.
- The SDK-local `TIMEOUT` applies only when the transport stalls before any server response arrives.
- See [Error Handling → Retry Policy](./errors.md#retry-policy) for action call retry behavior.

### Raising Worker Errors

Workers throw `ActionError` to send structured, typed errors back to the caller:

```typescript
throw new ActionError('INSUFFICIENT_FUNDS', 'User does not have enough coins');
```

The client catches this as an `ActionExecutionError`:

```typescript
try {
  await client.actions.call('checkout', { cart_id: 'c1' });
} catch (err) {
  if (err instanceof ActionExecutionError) {
    console.error(err.code);    // "INSUFFICIENT_FUNDS"
    console.error(err.message); // "User does not have enough coins"
  }
}
```

An unhandled handler exception surfaces to the caller as `INTERNAL_ERROR` with a generic message; the original exception stays worker-local so internal details are not leaked to callers. A worker return payload that fails schema validation rejects the call with `SCHEMA_VALIDATION_FAILED`.

---

React action hooks are documented in [React API](./react.md).
Solid action hooks are documented in [Solid API](./solid.md). For worker pools, conflict-safe batch handlers, and idempotency patterns, see [Action Workers Guide](../guides/action-workers.md) and [Backend & Dev API](./backend.md).

## Limits

- Every action message is subject to the per-connection rate limit (`security.maxMessagesPerSecond`), like all other messages. Sustained high-frequency streams must stay within it.
- `maxMessageSize` applies to encoded params and returns.
- Async actions are at-most-once: no persistence, no redelivery, no failure feedback.
- Each `params` and `returns` schema supports up to 500 flat fields.
