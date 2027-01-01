---
title: Connection Management
description: SDK client lifecycle, connect/disconnect semantics, liveness detection, namespace switching, events, reconnection, and token refresh.
---

# Connection Management

SDK client lifecycle: creating clients, connecting, namespace switching, reconnection, and event handling.

---

## Creating a Client

```typescript
import { createClient } from '@zyncbase/client'

const client = createClient({
  url: 'ws://localhost:3000',
  auth: { token: userJWT },
  storeNamespace: 'tenant:acme',
  presenceNamespace: 'tenant:acme:document:doc-123',
  reconnect: true,
  reconnectDelay: 1000,
  maxReconnectDelay: 30000,
  maxReconnectAttempts: Infinity,
  reconnectJitter: true,
  liveness: { enabled: true, intervalMs: 15000, timeoutMs: 10000 }
})
```

### Options Reference

| Option | Type | Default | Description |
|--------|------|---------|-------------|
| `url` | string | *(required)* | WebSocket server URL. In a browser it may be relative (`'/ws'`) when a dev server or proxy forwards `/ws`, `/auth/ticket`, and `/auth/google` to ZyncBase |
| `auth` | `{ token }` \| `{ tokenProvider, token? }` \| `{ anonymous: true }` | `{ anonymous: true }` | External JWT, a [token provider](#token-providers), or an SDK-generated anonymous subject |
| `storeNamespace` | string \| `null` | `'public'` | Namespace for store operations. Can also be derived from JWT on the server. `null` skips the store scope, for a service connection that only registers pattern handlers and makes no store calls. |
| `presenceNamespace` | string \| `null` | same as `storeNamespace` | Namespace for presence. Usually more specific (e.g., document-scoped). `null` skips the presence scope. |
| `reconnect` | boolean | `true` | Auto-reconnect on unexpected disconnect |
| `reconnectDelay` | number | `1000` | Base delay (ms) between reconnect attempts |
| `maxReconnectDelay` | number | `30000` | Maximum delay cap (ms) for exponential backoff |
| `maxReconnectAttempts` | number | `Infinity` | Max retry attempts before giving up |
| `reconnectJitter` | boolean | `true` | Add ±10% randomness to retry timing (prevents thundering herd) |
| `liveness.enabled` | boolean | `true` | Probe a silent connection to detect a broken path that never delivered a close |
| `liveness.intervalMs` | number | `15000` | Maximum silence after a correlated response to a client request before probing. The first probe phase is randomized within this interval to spread reconnect bursts; this is fixed SDK behavior independent of `reconnectJitter`. Must be an integer of at least `1000` ms. |
| `liveness.timeoutMs` | number | `10000` | Maximum wait for a correlated response after a probe before declaring the connection dead. Must be a positive integer no greater than `2147483647` ms. |
| `writeTimeoutMs` | number | `30000` | Maximum wait for a store write's outcome before its promise rejects with `TIMEOUT`; the write may still commit. Must be a positive integer no greater than `2147483647` ms. |
| `retryRateLimits` | boolean | `true` | Retry a request automatically when the server returns `RATE_LIMITED`. Set `false` to reject the request immediately. |
| `retryServerErrors` | boolean | `true` | Retry a request automatically on `INTERNAL_ERROR` and `ENGINE_UNHEALTHY`. Set `false` to reject the request immediately. |
| `maxServerRetries` | number | `3` | Maximum number of automatic retries for server errors. This limit applies only when `retryServerErrors` is `true`. |
| `debug` | boolean | `false` | Write SDK debug diagnostics. Set `true` only to collect diagnostics. Do not leave it enabled in production. |

### Namespace Examples

```typescript
// Simple app (defaults to public namespace)
const client = createClient({
  url: 'ws://localhost:3000',
  auth: { token }
})
// storeNamespace: 'public', presenceNamespace: 'public'

// Multi-tenant (JWT-derived on server)
const client = createClient({
  url: 'ws://localhost:3000',
  auth: { token }  // JWT contains tenantId; server derives namespace
})

// Explicit namespaces
const client = createClient({
  url: 'ws://localhost:3000',
  auth: { token },
  storeNamespace: 'tenant:acme:workspace:ws-1',
  presenceNamespace: 'tenant:acme:workspace:ws-1:document:doc-123'
})
```

---

## Connection Lifecycle

### `client.connect()`

`connect()` authenticates the client, opens the connection, loads the schema, enters the store namespace, and restores subscriptions and action handlers. The promise resolves after that state is ready. Presence access is requested when the application first uses presence or registers a presence-scoped action, so store-only applications do not need presence permissions.

```typescript
await client.connect()
// Connection is synced; subscriptions and registrations are restored.
```

The promise resolves at `synced`, so the ordinary `await client.connect()` followed by a request is safe: subscriptions and registrations are already in place when it settles. The intermediate `connected` event still fires, for applications that need to observe the transport coming up before the replay finishes.

`connect()` is single-flight. A call while an attempt is in flight joins it; a call when the client is already synced resolves immediately. Call `disconnect()` before `connect()` to start a fresh session. There is at most one socket and one reconnect loop per client.

While the server is unreachable, `connect()` keeps retrying. Pass options to give up instead:

```typescript
await client.connect({ timeoutMs: 15_000 }) // rejects with TIMEOUT
await client.connect({ signal })            // rejects with signal.reason
```

Giving up disconnects the client, so no reconnect loop continues behind the rejected promise. An already-aborted signal rejects without starting an attempt or changing an existing connection. A `disconnect()` while the ticket request is in flight cancels the attempt before a socket opens.

All callers joined to one attempt share its outcome. If one caller times out or aborts, it disconnects the client; that caller rejects with `TIMEOUT` or its signal reason, while the others reject with `CLIENT_DISCONNECT`.

A terminal failure disconnects the failed session and rejects the pending `connect()` **before** the terminal `error` event is emitted. Calling `connect()` from a terminal error handler therefore starts a fresh session; no `disconnect()` is required. A retryable failure is recovered automatically: `connect()` joins the recovery, and `disconnect()` is only for stopping it or forcing a restart.

Failures scoped to one subscription or action registration are reported as errors but do not terminate the session.

**Parameters:** `options?: { timeoutMs?: number; signal?: AbortSignal }`  
**Returns:** `Promise<void>`  
**Throws:** `ZyncBaseError` with the terminal failure's code (for example `AUTH_FAILED`, `CONNECTION_FAILED`, `TIMEOUT`, `CLIENT_DISCONNECT`, or `RETRIES_EXHAUSTED`); the signal's reason on abort

### `client.disconnect()`

Gracefully closes the connection. Automatically clears presence in the active namespace. Emits `disconnected` with code `CLIENT_DISCONNECT` and stops the reconnect loop; pending requests are rejected as non-retryable.

```typescript
client.disconnect()
```

### `client.signOut()`

Disconnects exactly like `disconnect()` (emits `disconnected` with code `CLIENT_DISCONNECT`) and forgets the SDK-generated anonymous subject from memory and `localStorage`, so the next `connect()` uses a fresh anonymous identity. Safe to call while idle. App-owned tokens are not cleared: clear a `token` or the session behind a `tokenProvider` yourself.

```typescript
client.signOut()
```

---

## Connection Lifecycle Model (normative)

The connection lifecycle has exactly two public moves: `connect()` and `disconnect()`. Everything else is an internal transition.

### States

| State | Meaning |
|---|---|
| `IDLE` | No attempt, socket, reconnect timer, or restore timer. |
| `CONNECTING` | Ticket/socket/handshake attempt alive. |
| `RECONNECTING` | Retryable failure; backoff timer armed; no live socket. |
| `CONNECTED` | Socket and namespace ready; restore in progress; `synced` is false. |
| `SYNCED` | Restore complete; `synced` is true. |

A terminal failure ends in `IDLE` with a rejected connect lifecycle.

### Public moves

| From | `connect()` | `disconnect()` |
|---|---|---|
| `IDLE` | start one attempt → `CONNECTING` | no-op |
| `CONNECTING` | join the existing lifecycle | cancel attempt → `IDLE` |
| `RECONNECTING` | join the existing lifecycle; do not start another attempt | clear retry timer → `IDLE` |
| `CONNECTED` | join the existing lifecycle; wait for `synced` | cancel restore/socket → `IDLE` |
| `SYNCED` | resolve immediately | close → `IDLE` |

`connect()` never replaces an active attempt. Only `disconnect()` followed by `connect()` restarts. An already-aborted signal rejects without a state change. Timeout/abort wrappers decide when to call `disconnect()`; they add no state.

### Internal transitions

| From | Event | To | Action |
|---|---|---|---|
| `IDLE` | attempt starts | `CONNECTING` | status `connecting` |
| `CONNECTING` | namespace handshake succeeds | `CONNECTED` | readiness reset, public `connected`, start restore |
| `CONNECTED` | restore succeeds | `SYNCED` | internal lifecycle success, public `synced` |
| `CONNECTING` / `CONNECTED` / `SYNCED` | retryable failure | `RECONNECTING` | attempt-owned backoff timer |
| `RECONNECTING` | backoff fires | `CONNECTING` | only if the attempt is still current |
| any | terminal failure | `IDLE` | reject lifecycle, public `error`/`disconnected` |
| `CONNECTED` | fatal store-restore failure | `IDLE` | reject lifecycle with the restore error, disconnect |
| any | `disconnect()` | `IDLE` | cancel attempt, timers, pending work, lifecycle |

### Deferred-work ownership

Every deferred continuation carries an owner and is inert when that owner is stale.

| Work | Owner | Cancel / guard |
|---|---|---|
| Connect setup before ticket | attempt id | stale check after `connecting` callbacks |
| Ticket fetch and its continuation | attempt id | `isStale(attempt)` before use |
| Socket open/handshake/error/close | socket + attempt id | current-socket check; handlers cleared on disconnect |
| Inbound frame dispatch | connection generation at frame start | stops before the next message after a replacement |
| Schema apply | connection generation | stale success/failure ignored |
| Reconnect timer | attempt id | `scheduleReconnect(error, attempt)` checks `isStale` at entry, after status, after `reconnecting`, and at fire; `disconnect()` clears it |
| Restore run | restore generation + connected status | generation/status checks on completion |
| Restore retry timer | restore generation | cleared/reset on a new `connected` and on `disconnect()`; fire checks generation/status |
| Connect timeout/abort wrapper | per-caller wrapper | settles once; giving up calls `disconnect()` |
| Liveness ping | current socket | stopped on close/disconnect |
| Write timeout | pending request entry | removed on settle/reject; pending cleared on close |
| Server send retry sleep | session generation | generation rechecked after sleep |
| Presence scope | connection generation | existing generation checks |

### Emission and exception rules

1. Internal state is final before public callbacks: terminal lifecycle rejection, `synced` success, and the readiness reset happen before `error`/`disconnected`, `synced`, and `connected` callbacks respectively.
2. After a public callback that can invoke a move, internal code revalidates the attempt/status before scheduling or mutating anything.
3. Lifecycle handlers run synchronously and must return promptly. A handler that throws is logged and cannot change the connection state or re-enter the error event. Blocking the event loop is outside the SDK's control.

---

## Liveness Detection

A connection can be **closed** or merely **broken**. A closed one receives a FIN or RST and reaches a terminal state. A broken one (a NAT timeout, a dropped mobile network, or a server that died) stays `OPEN` at the socket layer while carrying nothing, because a send on a dead path buffers locally and resolves. No client-side signal distinguishes them: `readyState` says `OPEN`, sends succeed, and outstanding promises never settle.

The SDK treats any correlated response (`ok`, `error`, `WriteCommitted`, or `WriteError`) to a client-originated request as proof that the round trip is working. If no such response arrives within `liveness.intervalMs`, it probes; server pushes and successful local sends do not reset the interval. Any correlated response during the probe wait satisfies the check and restarts the interval. If no response arrives within `liveness.timeoutMs`, the SDK closes the socket and enters the ordinary reconnect path.

Client liveness starts after WebSocket open, before store or presence scopes are ready. These options configure only client-side detection; they do not tune the server's separate idle timeout policy.

Applications do not implement a keepalive on top of this. A *domain* liveness need, such as expiring a user who stops sending or re-admitting a participant whose tab slept, is application policy built on these signals, not a substitute for them.

---

## Recovery Complete

Restoring a client spans several events. The transport comes up, then the required scopes resolve, and only then can the SDK replay the subscriptions and action registrations the application asked for. A single event at the first step leaves every application racing its own SDK.

The SDK therefore emits three ordered events:

| Event | Fires when |
|-------|-----------|
| `connected` | The WebSocket is open and the store scope is resolved. |
| `reconnected` | The same, but a connection existed earlier in this process. Does not fire on a first connect. |
| `synced` | Store subscriptions, presence subscriptions, and action registrations have all been replayed. The client is fully restored. |

**`synced` is the only point at which it is safe to issue data requests.** It fires on every successful recovery, including a first connect, so an application writes one handler rather than branching on cold versus warm:

```typescript
client.on('synced', () => {
  // Subscriptions are live and registrations are advertised.
})
```

Subscription registrations issued before `synced` queue and dispatch when recovery completes. The exact queueing rules live under [Store API → Readiness queue](./store.md#readiness-queue). Writes and one-shot reads never queue: they fail fast while the store scope is unresolved. Once resolved (from a `connected` handler or during replay after a drop), the client sends them and returns the response, even if subscriptions are not yet restored. Applications that must survive a gap do their writes and action registrations in `synced` and treat a connection failure as retryable from the last confirmed point.

`reconnected` exists for where the two must differ: an application resuming an interrupted workflow resets state there, while one wanting a clean slate resets on `connected`. Without it, every application guesses with its own flag.

---

## Namespace Switching

### `client.setStoreNamespace(namespace)`

Switch the active store namespace at runtime. The returned promise resolves after the server resolves both the namespace ID and store-scoped internal user ID, and after the client has automatically re-established active store subscriptions against the new namespace. Consumers keep their callbacks and snapshots resume from the new namespace with no application code. Presence subscriptions and action registrations are unaffected by a store switch.

```typescript
await client.setStoreNamespace('tenant:acme:workspace:ws-2')
```

**Parameters:** `namespace` (string)  
**Returns:** `Promise<void>`  
**Throws:** `ZyncBaseError` with code `NAMESPACE_UNAUTHORIZED` if not permitted, or `NAMESPACE_SWITCH_REJECTED` if `users.namespaced` is enabled

### `client.setPresenceNamespace(namespace)`

Switch the active presence namespace. The returned promise resolves after the server resolves both the namespace ID and presence-scoped internal user ID. Automatically clears your presence in the old namespace and joins the new one.

```typescript
await client.setPresenceNamespace('tenant:acme:document:doc-456')
```

**Parameters:** `namespace` (string)  
**Returns:** `Promise<void>`

---

## Event Listeners

### `client.on(event, callback)`

Listen to connection lifecycle events.

```typescript
client.on('connected', () => {
  console.log('Connected to server')
})

client.on('synced', () => {
  // Subscriptions and registrations are restored. Safe to use the client.
})

client.on('disconnected', (detail) => {
  console.log('Disconnected:', detail.code, '-', detail.reason)
})

client.on('reconnecting', (attempt, delayMs) => {
  console.log(`Reconnecting (attempt ${attempt} in ${delayMs}ms)`)
})

client.on('error', (error: ZyncBaseError) => {
  console.error('Error:', error.code, error.message)
})

client.on('tokenExpired', async () => {
  const newToken = await refreshAuthToken()
  await client.authRefresh(newToken)
})
```

### Events

| Event | Callback Signature | Description |
|-------|-------------------|-------------|
| `connected` | `() => void` | WebSocket established and initial required scopes are ready |
| `reconnected` | `() => void` | The same, after a previous connection in this process. Does not fire on a first connect |
| `synced` | `() => void` | Subscriptions and action registrations fully replayed; the client is safe to use |
| `syncStatus` | `(status: SyncStatus) => void` | `{ status, synced }` changed: the values of `client.status` and `client.synced`, one listener for both. `client.syncStatus` returns the latest object, replaced only on change. A reconnect emits `{ status: 'connected', synced: false }`, then `synced: true` at [Recovery Complete](#recovery-complete) |
| `disconnected` | `(detail: DisconnectDetail) => void` | Connection closed. `detail` says why and whether reconnecting is worthwhile |
| `reconnecting` | `(attempt: number, delayMs: number) => void` | Attempting to reconnect after unexpected disconnect |
| `schemaChange` | `(detail: SchemaChangeDetail) => void` | The server schema changed while the client was connected. Subscriptions and requests continue with the new schema. `detail` is `{ previousVersion, version }`; reload the app when the major version changes. |
| `error` | `(error: ZyncBaseError) => void` | Connection, subscription, systemic writer/storage, or tracked write error |
| `tokenExpired` | `() => void` | Session token expired. Emitted while the connection is still open, so the token can be refreshed in place. Rejects no pending request |
| `statusChange` | `(status, detail) => void` | Fired on any state transition (see below) |

These signatures are the exported `ClientEvents` type. `client.on` and `client.off` are typed against it, so every event's callback is fully typed without casts or `unknown[]` payloads.

### `disconnected` Detail

A connection can end for different reasons (refresh a token, back off, or give up), so the reason is data rather than a bare notification.

```typescript
client.on('disconnected', (detail) => {
  // detail.code:      'AUTH_FAILED' | 'TOKEN_EXPIRED' | 'SERVER_SHUTDOWN'
  //                  | 'BACKPRESSURE_LIMIT' | 'MAX_CONNECTIONS'
  //                  | 'CLIENT_DISCONNECT' | 'RETRIES_EXHAUSTED' | 'CONNECTION_FAILED'
  // detail.reason:    human-readable text from the server, when it sent one
  // detail.category:  ZyncBaseError category, for existing retry logic
  // detail.retryable: whether the SDK retries on normal backoff
  // detail.attempt:   reconnect attempts made before giving up
})
```

`code` is always set.

`MAX_CONNECTIONS` is reported when either the global `security.maxConnections` cap or the per-subject `security.maxConnectionsPerSubject` cap rejects the connection.

After `BACKPRESSURE_LIMIT`, the SDK reconnects with the active subscriptions. Reduce subscription fan-out if the close recurs. See [Error Handling](./errors.md#disconnect-codes) for the retry behavior of each disconnect code.

Two behaviors follow:

- **`retryable: false`:** reconnecting fails until something changes, and the SDK stops. `AUTH_FAILED` is terminal, because nothing it can do produces different credentials. `TOKEN_EXPIRED` is also terminal here, because this disconnect arrives only after the refresh window already closed without a replacement; the same-connection refresh described under [Token Refresh](#token-refresh) belongs to the earlier `tokenExpired` notification. `CLIENT_DISCONNECT` and `RETRIES_EXHAUSTED` are terminal for the obvious reasons.
- **`retryable: true`:** the SDK reconnects on the normal backoff. The application need not react, though it may need to change something to stop the close recurring.

`disconnected` fires for a client-initiated `disconnect()` and after retries are exhausted as well, so teardown handlers are registered once instead of per exit path.

### `statusChange` Detail

```typescript
client.on('statusChange', (status, detail) => {
  // status: current ConnectionStatus (see `client.status` below)
  // detail.previousStatus: the state before this transition
  // detail.retryCount: current attempt number (0 when first connecting)
  // detail.retryIn: ms until next attempt (null if not reconnecting)
  // detail.error: last error, if any
})
```

### `client.status`

The current connection status, readable synchronously at any time:

```typescript
client.status // 'connecting' | 'connected' | 'reconnecting' | 'disconnected'
```

`status` is the value; `statusChange` is the transition. Reading `client.status` on first render produces an accurate connection indicator before any event has fired, without inventing an initial state, and `statusChange` keeps it current from there.

**Type:** `ConnectionStatus` (exported), also used by `StatusDetail.previousStatus`.

### `client.schemaVersion`

The active server schema version, or `null` before the first connection:

```typescript
import { schemaVersion } from "./zyncbase-schema"; // generated

// Stable and unique per application; scopes the marker on a shared origin.
const appId = "my-zyncbase-app";
const reloadKey = `zyncbase-schema-major:${appId}`;

function readMarker(): { available: boolean; value: string | null } {
  try {
    return { available: true, value: sessionStorage.getItem(reloadKey) };
  } catch {
    return { available: false, value: null };
  }
}

function writeMarker(major: string): boolean {
  try {
    sessionStorage.setItem(reloadKey, major);
    return true;
  } catch {
    return false;
  }
}

function clearMarker(): void {
  try {
    sessionStorage.removeItem(reloadKey);
  } catch {
    // Storage is unavailable; nothing to clear.
  }
}

function showDeploymentMessage(): void {
  document.body.textContent =
    "This app build does not match the server schema. Deploy the matching build.";
}

function handleMajorMismatch(major: string | undefined): void {
  if (!major) return;
  if (major === schemaVersion.split(".")[0]) {
    clearMarker();
    return;
  }
  const marker = readMarker();
  if (!marker.available) {
    // Without readable storage, a reload could loop.
    showDeploymentMessage();
    return;
  }
  if (marker.value !== major) {
    if (!writeMarker(major)) {
      showDeploymentMessage();
      return;
    }
    location.reload();
    return;
  }
  showDeploymentMessage();
}

await client.connect();
client.on("schemaChange", ({ version }) => {
  handleMajorMismatch(version.split(".")[0]);
});
handleMajorMismatch(client.schemaVersion?.split(".")[0]);
```

Generated type files export the `schemaVersion` they were built from, so an app can compare it with `client.schemaVersion` to detect a server that has moved to a new major version.

**Type:** `string | null`. The event detail type `SchemaChangeDetail` is exported.

---

## Reconnection Strategy

When a connection is lost unexpectedly, the SDK uses exponential backoff with optional jitter:

```
delay = min(reconnectDelay × 2^attempt + jitter, maxReconnectDelay)
```

Where `jitter = delay × 0.1 × random(-1, 1)` (±10% randomness).

**Sequence example** (with defaults):
```
Attempt 1: ~1s
Attempt 2: ~2s
Attempt 3: ~4s
Attempt 4: ~8s
Attempt 5: ~16s
Attempt 6+: ~30s (capped)
```

The SDK should continue retrying up to `maxReconnectAttempts`. If exhausted, emit `disconnected` with code `RETRIES_EXHAUSTED` and stop.

Each attempt that reaches a fully restored client emits `connected`/`reconnected` and then `synced`; an attempt that fails during the handshake emits no `synced`, and the next begins from nothing. Reconnect attempts are also subject to [Liveness Detection](#liveness-detection). A connection that stops responding fails its probe and restarts the backoff schedule rather than counting as healthy.

---

## Token Refresh

### `client.authRefresh(token)`

Refresh the connection's session with a new external JWT. The server re-validates the token and updates the token expiry and projected claims.

- **Unchanged claims** keep the connection: active store and presence scopes continue without interruption, and the promise resolves on the server's `ok`.
- **Changed claims** resolve the same `ok`, then close with `ServerDisconnect` code `SESSION_CLAIMS_CHANGED` and `4007`. The SDK reconnects automatically with the refreshed token (a configured `tokenProvider` stays authoritative) and replays every registration, so all authorization runs against the new claims. The `disconnected` event carries a retryable `SESSION_CLAIMS_CHANGED` error; the application does not need to call `connect()`.

The token submitted through `authRefresh` is remembered for the next ticket when the client uses a static `auth.token`; otherwise the reconnect would present the stale token and be closed again.

`tokenExpired` is emitted **before** the connection closes, so `authRefresh()` is sent on a live socket and a valid refresh with unchanged claims completes without a reconnect. The window is bounded by the server's configured [`session.tokenGracePeriodSeconds`](./configuration.md). If no replacement is submitted (because there is no `auth.tokenProvider`, the provider throws, or the window times out), the server closes with `TOKEN_EXPIRED`/`4006`. With an `auth.tokenProvider`, that close is retryable: the SDK reconnects and asks the provider for a fresh token. Without one, an application supplying tokens itself has until the window closes to call `authRefresh()`; once `disconnected` has fired the socket is gone and reconnecting with a fresh ticket via `connect()` is the only remaining option.

If a submitted JWT is invalid, expired, or has a different subject, the server immediately sends `ServerDisconnect` with code `AUTH_FAILED`, closes with code `4001`, and the SDK emits `disconnected` with `retryable: false`. A rejected token is distinct from no submitted replacement: the former is an authentication failure; the latter reaches the end of the grace window and becomes `TOKEN_EXPIRED`/`4006`.

```typescript
client.on('tokenExpired', async () => {
  const newToken = await myAuthService.refresh()
  await client.authRefresh(newToken)
})
```

**Parameters:** `token` (string): new external JWT
**Returns:** `Promise<void>`

### Token Providers

`auth.tokenProvider` returns `Promise<string | null>`. The SDK calls it for every ticket and for each automatic refresh after `tokenExpired`. Its result decides what happens next:

| Provider result | Connect or reconnect | Refresh after `tokenExpired` |
|---|---|---|
| A token | Used for the ticket | Submitted through `authRefresh()` |
| `null` | Stops with `AuthRequiredError` (`AUTH_FAILED`), not retryable | Disconnects at once with `AuthRequiredError` (`AUTH_FAILED`), not retryable |
| Throws | Plain errors become `CONNECTION_FAILED`, retried on the normal backoff; a thrown `AuthRequiredError` stops the client | `tokenExpired` is emitted; when the window closes, the SDK reconnects and calls the provider again |

Resolve `null` when the user has no session (for example, the app's backend answered 401). Throw for transient failures. During ticket acquisition, a thrown `ZyncBaseError` is used as-is, so a non-retryable one also stops the client. During an automatic refresh, any thrown error emits `tokenExpired` and does not stop the client; the grace window then applies.

`auth.token` next to a provider covers the first ticket only. Use it when the app already holds a token before creating the client:

```typescript
const client = createClient({
  url,
  auth: {
    token: initialToken,
    tokenProvider: async () => {
      const res = await fetch('/session', { method: 'POST' })
      if (res.status === 401) return null // signed out: stop
      if (!res.ok) throw new Error('Session service unavailable') // retry
      return (await res.json()).token
    },
  },
})
```

---

## Google Auth (`createGoogleAuth`)

`createGoogleAuth` from `@zyncbase/client` handles Google Identity Services (GIS), exchanges the Google `id_token` at `POST /auth/google`, persists the resulting ZyncBase session in `localStorage`, and supplies an `auth.tokenProvider` for `createClient`.

```typescript
import { createClient, createGoogleAuth } from '@zyncbase/client'

// Relative '/ws' resolves /ws, /auth/ticket, and /auth/google against the frontend origin.
// Use the full server URL (e.g. 'wss://my-app.fly.dev/ws') when frontend and server are separate.
const url = '/ws'

const google = createGoogleAuth({
  url,
  clientId: import.meta.env.VITE_GOOGLE_CLIENT_ID,
  onSignIn: () => void client.connect(),
  onError: (err) => console.error('Google sign-in failed:', err),
})

const client = createClient({
  url,
  auth: google.auth,
})

const btn = document.getElementById('google-btn')!

google.onChange((session) => {
  renderUser(session?.user.name ?? null)
  if (!session) {
    client.disconnect()
    void google.renderButton(btn)
  }
})

// Reload path: onSignIn does not fire for a persisted session.
if (google.user) {
  renderUser(google.user.name ?? null)
  void client.connect()
} else {
  await google.renderButton(btn)
}
```

### `GoogleAuthOptions`

| Option | Type | Default | Description |
| --- | --- | --- | --- |
| `url` | `string` | *(required)* | ZyncBase server URL: `ws://`, `wss://`, `http://`, `https://`, or a relative browser path such as `'/ws'` (resolves `/ws`, `/auth/ticket`, and `/auth/google` against the frontend origin, so those paths must be proxied to ZyncBase; use the full server URL for separate deployments). |
| `clientId` | `string` | *(required)* | Public Google OAuth 2.0 Web Client ID (matches `authentication.google.clientId`). |
| `storageKey` | `string` | `'zyncbase_google_session'` | `localStorage` key used to persist the session. Falls back to in-memory storage when `localStorage` is unavailable or throws. |
| `onSignIn` | `(session: GoogleSession) => void` | unset | Called after a successful `signInWithIdToken` exchange (including GIS button and One Tap callbacks). Does **not** fire on page reload for a restored session. |
| `onError` | `(error: unknown) => void` | unset | Called when a GIS button or One Tap callback fails to receive or exchange a credential. Superseded exchanges (`REQUEST_SUPERSEDED`) are ignored. |

### `GoogleAuth` Members

| Member | Type | Description |
| --- | --- | --- |
| `auth` | `AuthConfig` | Pass directly to `createClient({ url, auth: google.auth, ... })`. Its `tokenProvider` resolves `google.session?.token ?? null`. |
| `session` | `GoogleSession \| null` | Currently active non-expired session, or `null`. Reading it checks expiry (see below). |
| `user` | `GoogleUser \| null` | Currently signed-in user profile (`session?.user ?? null`). |
| `signInWithIdToken(idToken)` | `Promise<GoogleSession>` | Exchanges a Google OIDC `id_token` at `POST /auth/google` for a ZyncBase Google session token. Throws `ZyncBaseError` on failure or `REQUEST_SUPERSEDED` if superseded by a newer sign-in or `signOut()`. |
| `signOut()` | `void` | Invalidates any in-flight exchange, clears stored session, notifies `onChange(null)`, and calls `google.accounts.id.disableAutoSelect()` if GIS is loaded. Does not disconnect `client`; call `client.disconnect()` yourself. |
| `onChange(listener)` | `(listener: (session: GoogleSession \| null) => void) => () => void` | Subscribes to sign-in, sign-out, and read-detected expiry transitions. Returns an unsubscribe function. Does not fire for the initial session restored on construction, and expiry does not notify on a timer: `onChange(null)` fires only when a later read of `session`, `user`, or `auth.tokenProvider()` detects expiry (without such a read, UI may keep showing the previous user). |
| `renderButton(element, options?)` | `Promise<void>` | Lazily loads Google Identity Services and renders the Sign in with Google button into `element`. |
| `prompt()` | `Promise<void>` | Lazily loads Google Identity Services and triggers the One Tap / FedCM prompt. |

### Session and User Shapes

```typescript
interface GoogleUser {
  externalId: string // stable subject, e.g. "google:<sub>"
  email?: string
  name?: string
  picture?: string
  hd?: string
}

interface GoogleSession {
  token: string
  expiresAt: number // Unix timestamp in seconds
  user: GoogleUser
}
```

### Lifecycle, Persistence, and Ordering

- **Reload restore:** `createGoogleAuth` synchronously reads `storageKey` from `localStorage` during construction. If a valid, non-expired session is present, `google.session` and `google.user` are immediately readable. Neither `onSignIn` nor `onChange` fires for the restored session, so check `google.user` on startup and call `client.connect()` yourself.
- **Sign-in callback ordering:** When `signInWithIdToken` succeeds (including via GIS button or One Tap), ZyncBase updates `google.session` / `google.user` and writes `localStorage` first, then runs `onChange(session)` listeners, then calls `onSignIn(session)`, and finally resolves the `signInWithIdToken` promise. Reading `google.user` or calling `client.connect()` inside either callback sees the new session.
- **Expiry:** Sessions are treated as expired 30 seconds before `session.expiresAt`. Expiry is checked on construction and whenever `google.session`, `google.user`, or `google.auth.tokenProvider()` is read; reading an expired session clears `localStorage` and emits `onChange(null)`.
- **GIS singleton constraint:** Google Identity Services (`google.accounts.id`) is a page-global singleton. Only one active `GoogleAuth` instance should drive `renderButton` or `prompt` per page; calling either on another instance re-binds the global callback to that instance.

---

## Related Reference Docs

- [Store API](./store.md): Persistent state operations
- [Presence API](./presence.md): Ephemeral user awareness
- [Error Handling](./errors.md): Error types and retry behavior
