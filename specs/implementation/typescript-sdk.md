# TypeScript SDK

**Drivers**: [Wire Protocol](./wire-protocol.md), [Error Taxonomy](./error-taxonomy.md), [ADR-017](../architecture/adrs.md#adr-017-strict-sdk-api-surface--store-vs-presence), [ADR-018](../architecture/adrs.md#adr-018-mutation-outcomes-and-optimistic-local-state)

The TypeScript SDK owns the browser/application API surface, connection lifecycle, wire translation, local subscription materialization, presence API, retry behavior, and client-side validation before requests reach the server.

## Source Files

| File | Responsibility |
|------|----------------|
| `sdk/typescript/client/src/client.ts` | Public `ZyncBaseClient` composition, recovery orchestration (`connect()` resolves at `synced`, after replay), and `createClient`. A replay rejected for good builds one error, passes it to `StoreImpl.dropRegistration(subId, error)`, and emits it once on `error`. Derives `syncStatus` (event and getter) from `statusChange` and restore completion, and calls `PresenceImpl.reapplyLayers()` on restore completion (before `connect()` settles and the `syncStatus`/`synced` callbacks run) and after a successful presence namespace switch. |
| `sdk/typescript/client/src/connection.ts` | WebSocket lifecycle, auth ticket acquisition, reconnect, namespace coordination, and outbound dispatch. |
| `sdk/typescript/client/src/connection_wire.ts` | MessagePack wire encoding/decoding, request ids, response demux, and server push handling. |
| `sdk/typescript/client/src/pending_requests.ts` | Pending request registry, timeout handling, and write-outcome correlation. |
| `sdk/typescript/client/src/store.ts` | Public store API, subscription registry (keyed sharing, readiness queue, grace teardown), synchronous `listen`/`subscribe` handles (per-consumer `ready`, `disposed`, `error`, `signal`, `onError`), and namespace-aware store connection wrapper. |
| `sdk/typescript/client/src/query_pages.ts` | Cursor pagination policy shared by `StoreImpl.queryAll` and the in-memory test fake: page-size halving on `RESPONSE_TOO_LARGE`, `maxRows`, and abort handling. |
| `sdk/typescript/client/src/store_wire.ts` | Store command construction for set/remove/create/get/query/batch/listen/subscribe/loadMore. |
| `sdk/typescript/client/src/subscriptions.ts` | Local materialized views, listen projections, sorting, pagination, delta application, and overlay delivery. A view's first snapshot (initial or replay) applies synchronously; later pages and deltas batch per tick. |
| `sdk/typescript/client/src/stable_stringify.ts` | Canonical, stateless `stableStringify` (sorted keys, `undefined` entries skipped, `Uint8Array` by content) for option keys and value comparison; safe to inline into separate bundles. |
| `sdk/typescript/client/src/optimistic.ts` | Pending local writes (`PendingWrites`): overlay ops built from sent write messages, apply and settle rules. |
| `sdk/typescript/client/src/filter_eval.ts` | Client filter evaluator deciding overlay membership in views; vectors in `filter_eval.vectors.ts`. |
| `sdk/typescript/client/src/value_order.ts` | Server value order: UTF-8 text, packed doc ids, sorted-set arrays. |
| `sdk/typescript/client/src/presence.ts` | Public presence API, user/shared subscriptions (kept registered while not connected or when the connection drops mid-subscribe, and established by the restore at `synced`), presence event delivery, and declarative layers (`layer()`): merge, leaf-null diff against the last settled state, single-flight writes, and `reapplyLayers()`. |
| `sdk/typescript/client/src/schema_dictionary.ts` | `SchemaSync` dictionary decoding and integer table/field lookup. |
| `sdk/typescript/client/src/errors.ts` | SDK `ErrorCodes`, `ZyncBaseError`, category derivation, retryability, and the `isConflict`/`isUniqueViolation` predicates. |
| `sdk/typescript/client/src/retry_policy.ts` | Reconnect/request retry policy. |
| `sdk/typescript/client/src/path.ts` | Path normalization plus flatten/unflatten helpers. |
| `sdk/typescript/client/src/doc_id.ts`, `sdk/typescript/client/src/uuid.ts` | Document id validation, packing/unpacking, and UUIDv7 generation. |
| `sdk/typescript/client/src/auth.ts`, `sdk/typescript/client/src/anonymous.ts` | Auth endpoint derivation and anonymous subject helpers. |
| `sdk/typescript/client/src/react/index.ts` | React provider (one shared context across factories, optional `onError`), hook factory, query/listen hooks over synchronous store handles, action binding, `usePresence` over `presence.subscribe` and `presence.layer`, and `useSyncStatus` over `syncStatus`. Public hook behavior is defined in [React API](../../docs/reference/react.md). |
| `sdk/typescript/client/src/react/hooks.test.ts` | React provider and hook-to-client wiring tests. |
| `sdk/typescript/client/src/solid/index.ts` | Solid 2 provider, binding factory, and reactive bindings; public contract in [Solid API](../../docs/reference/solid.md). |
| `sdk/typescript/client/src/solid/index.test.ts` | Solid provider and binding-to-client wiring tests. |
| `sdk/typescript/client/src/yjs/prosemirror.ts` | Tiptap/ProseMirror cursor mapping (`preset: "prosemirror"`), `cursorToPresence`/`cursorFromPresence`, and the `prosemirrorPresenceSchema` fragment. |
| `sdk/typescript/client/src/yjs/document_watch.ts` | `watchYjsDocument`: owns the `Y.Doc` and provider for one document, derives its phase, and routes load errors to state and errors while synced to `onError`; `editorDocOf`. |
| `sdk/typescript/client/src/yjs/react/index.ts` | `useYjsDocument` adapter: resolves the client from options or context, creates and disposes one `watchYjsDocument` per option identity (compared field by field), and tags its state with that identity. |
| `sdk/typescript/client/src/yjs/react/hooks.test.ts` | Yjs hook-to-watch wiring tests; document lifecycle is tested in `yjs/document_watch.test.ts`. |
| `sdk/typescript/client/src/yjs/solid/index.ts` | `createYjsDocument` adapter over `watchYjsDocument`; public contract in [Solid API](../../docs/reference/solid.md). |
| `sdk/typescript/client/src/yjs/solid/index.test.ts` | Yjs Solid binding-to-watch wiring tests; document lifecycle is tested in `yjs/document_watch.test.ts`. |
| `sdk/typescript/client/scripts/build.ts` | Package build: `tsc` declarations, split core/Yjs bundles, React entry with `"use client"`, Solid entry, the `yjs/react` and `yjs/solid` bundles with package-entry imports externalized, and the CLI. |
| `sdk/typescript/client/src/types.ts` | Public SDK types and interfaces. |
| `sdk/typescript/client/src/index.ts` | Public export barrel. |
| `sdk/typescript/client/cli/bin.ts` | Published `zyncbase-generate` executable entry (run as `bunx -p @zyncbase/client zyncbase-generate`). Sets `process.exitCode` from `generate(argv)` and has no main-module detection, so importing the generator library never runs the CLI. |
| `sdk/typescript/client/cli/generate.ts` | Side-effect-free generator library: schema validation, TypeScript type emission, and `generate(argv)` returning the CLI exit code. Supports `--check` (CI drift gate), `--watch` (dev loop), `--react <path>` (typed `"use client"` hook bindings), and `--solid <path>` (typed Solid factory bindings). Emits `AppRowOf`, one `<Collection>Row` alias per collection, and the `enums`/`limits` `as const` constants. The root `metadata.zyncbase.yjs` config is validated against the Yjs store and presence fragments and emits `yjsCollections`/`yjsAwarenessPreset`. |

## Important Types

| Type | Dependencies | Responsibility |
|------|--------------|----------------|
| `ZyncBaseClient` | `ConnectionManager`, `StoreImpl`, `PresenceImpl` | Public client facade. |
| `ConnectionManager` | WebSocket, fetch, `PendingRequests`, `ConnectionWireCodec`, `RetryPolicy` | Owns transport state, reconnect, auth ticket exchange, and request dispatch. |
| `ConnectionWireCodec` | MessagePack, schema dictionary, errors | Converts SDK commands to wire messages and server messages back to SDK events/errors. |
| `PendingRequests` | timers, request ids | Resolves/rejects request promises, including store writes by request id, and enforces the write timeout. |
| `StoreImpl` | `StoreCommand`, subscriptions, connection | Implements store reads (`query`, `queryOne`, cursor-paginated `queryAll`), writes, batches, listens, load-more behavior, and the keyed subscription registry. The registry shares one server subscription per key across consumers and sits above `SubscriptionTracker` (the subId→entry layer). |
| `PresenceImpl` | connection, schema dictionary | Implements user and shared presence APIs and declarative layers. |
| `SubscriptionTracker` | materialized view, comparator, cursor state, `PendingWrites` | Tracks local subscription state, applies `StoreDelta` pushes, and delivers committed state with pending writes applied. |
| `PendingWrites` | overlay ops | Pending writes per document in send order; applies them over committed records and settles them. |
| `SchemaDictionary` | `SchemaSync` payload | Maps names to integer table/field ids and decodes server records. |
| `ZyncBaseError` | `ErrorCodes` | Stable SDK error object and retry metadata. |
| `SubscriptionHandle`, `ListenHandle`, `SubscriptionOptions` | `StoreImpl` | Synchronous store handles and their per-consumer controls (`signal`, `onError`); contract: [Store API → Handles and `ready`](../../docs/reference/store.md#handles-and-ready). |
| `PresenceLayer` | `PresenceImpl` | One declarative presence layer; contract: [Presence API → `presence.layer`](../../docs/reference/presence.md#presencelayerinitial). |
| `SyncStatus` | `ZyncBaseClient` | `{ status, synced }` payload of the `syncStatus` event and `useSyncStatus`. |
| `QueryState`, `ListenState`, `PresenceState`, `BoundAction` | React and Solid bindings | State and callback types returned by the framework bindings (`PresenceState` is Solid-only). |

## Typed Client

`createClient<S, A, P>(...)` binds the client to aliases generated by `sdk/typescript/client/cli/generate.ts` from `schema.json`. The generated module contains `ZyncBaseSchema`, `ZyncBaseActions`, `ZyncBasePresence`, `AppClient`, `AppBatchOperation`, `AppRowOf`, one `<Collection>Row` alias per collection, `enums`, `limits`, and `schemaVersion`. `types.ts` derives path, query, batch, action, and presence types from those aliases. Public behavior is documented by the relevant [reference docs](../../docs/index.md#reference).

`AppRowOf<C>` and its per-collection aliases are `DocumentRowOf` types: schema fields plus `id`, `owner_id`, `created_at`, and `updated_at`. `enums` mirrors every declared `enum` (store, action params/returns, and presence) as `readonly` tuples; `limits` mirrors `minLength`, `maxLength`, `minimum`, `maximum`, `pattern`, and `format`. Both omit sections with nothing to report and are omitted entirely when the schema declares none. The aliases capitalize each `_`-separated segment (`country_chunks` -> `CountryChunksRow`); the generator rejects two collections that would collapse onto one alias.

- `SchemaLike` is the fallback for clients without generated aliases. It permits string paths, JSON values, and dynamic action and presence data.
- Generic helpers should use the same schema parameters as the client they accept, such as `Store<S>` or `ZyncBaseClient<S, A, P>`.
- Commit generated aliases with their schema. Run `bunx -p @zyncbase/client zyncbase-generate --check` in CI and `bunx -p @zyncbase/client zyncbase-generate --watch` during development. The server applies pending [schema migrations](./schema-migrations.md) when it starts with the new schema.

## Backend Package

`sdk/typescript/backend/` is the server-side companion package
(`@zyncbase/backend`). It stays Node/Bun-only and depends on the client package.

| File | Responsibility |
|------|----------------|
| `src/mint.ts` | `mintToken` (user tokens for apps that issue their own) and `mintServiceToken`/`serviceAuth` (service tokens with the reserved `kid`): HS256 signing; secrets of at least 32 bytes; subject namespaces checked before signing. |
| `src/worker.ts` | `createActionWorker` and `registerActionHandlers`: connect a worker and register a typed handler map with one `handleAll`; `stop()` drains before disconnecting. |
| `src/worker-pool.ts` | Lazy per-key workers with cap, idle sweep, eviction guard, and stop-all; a worker whose `closed` promise settles is dropped and stopped. |
| `src/dispatcher.ts` | `createActionDispatcher`: registers one wrapper per action for a pattern on the given client. A wrapper counts the call as in flight for `ctx.namespace`, acquires that namespace's entry from a worker pool (`start` on first use), and calls the entry's handler; a failed start, full pool, or missing handler throws `ActionError('NO_ACTION_WORKER')`. Eviction skips namespaces with calls in flight; an entry's client that stops reconnecting closes the entry. `stop()` drains the client, then stops the pool. |
| `src/env.ts` | `databaseUrlFromEnv` and `serviceAuthFromEnv` for worker processes (`ZYNCBASE_URL`, `ZYNCBASE_SERVICE_SECRET`). |
| `src/conflict.ts` | `retryOnConflict` and `isConflict`: rerun a guarded read-decide-write step on `PRECONDITION_FAILED`. |
| `src/http.ts` | `appUrl`, `databaseUrlFor`, and `isAllowedOrigin`: browser-facing app and ZyncBase URL derivation plus origin checks for app servers. |
| `src/yjs/index.ts`, `src/yjs/worker.ts` | `@zyncbase/backend/yjs`: the [Yjs compactor](./yjs-compactor.md). A separate entry so the package root never imports `yjs`. |

The backend package provides app-server URL and origin helpers, but does not
own process startup, config generation, HTTP serving, or static assets. Those
belong to `zyncbase/dev` and the application.

## React Bindings

Public contract: [React API](../../docs/reference/react.md).

- `ZyncBaseProvider` renders `<ClientContext>` directly and routes `onError` through `useEffectEvent`, keeping the client error listener scoped to `[client, hasOnError]`. `useClient` reads context via `use()`; `useOptionalClient(override?)` returns `override` when provided and reads `SharedClientContext` via `use()` otherwise.
- `useQuery` and `useListen` key their effect on `stableStringify` (`src/stable_stringify.ts`) and create the synchronous store handle inside it with a `disposed` guard. Delivery state is tagged by client and key and reset during render when either changes, keeping effect cleanup limited to `unsubscribe`/`unlisten` across unmounts and `<Activity>` transitions.
- `useAction` calls `client.actions.call(...)` inside `useCallback([client, name])` and syncs `options` in `useEffect([options])`. `usePresence` subscribes in an effect with a `disposed` guard, stores `mine` alongside `peers` in the subscription snapshot, clears `mine` on `disconnected`, registers one layer per client via `useEffectEvent`, and calls `layer.set` when `stateKey` changes; layer writes, reapply, and failure handling live in `PresenceImpl`.
- `useSyncStatus` is `useSyncExternalStore` over the `syncStatus` event and the `client.syncStatus` getter.
- `hooks.test.ts` covers provider usage, `<Activity>` visibility transitions, and adapter wiring; store, presence, and layer behavior live in core tests.

## Solid Bindings

Public contract: [Solid API](../../docs/reference/solid.md).

- `createQuery` and `createListen` keep their canonical `stableStringify` key in a `createMemo` and re-read the latest accessor value with `untrack` before attaching or re-binding the store handle.
- `createYjsDocument` keeps a field-wise option memo that excludes `enabled`, so enabled changes pause/resume through `watchYjsDocument.setEnabled` without recreating the watch.
- `solid/index.test.ts` and `yjs/solid/index.test.ts` cover provider and adapter wiring only; store, presence, and Yjs lifecycle behavior is tested with the core.

## Ownership Boundaries

- `client.ts` should compose modules; it should not know MessagePack field-level encoding.
- `connection.ts` owns transport and lifecycle state; store/presence modules should not open sockets directly.
- `connection_wire.ts` owns protocol translation; store/presence modules build semantic commands.
- `schema_dictionary.ts` is the only SDK module that should decode `SchemaSync` dictionaries.
- `subscriptions.ts` owns local materialization; server deltas remain record-level.
- `errors.ts` owns SDK categories and retryability; implementation specs should not duplicate category tables outside [Error Taxonomy](./error-taxonomy.md).

## Request Flow

1. Public store/presence method validates SDK inputs and builds a semantic command.
2. `ConnectionManager` ensures the connection and required namespace scope are ready. The connect handshake resolves only the store scope. `dispatch` and `dispatchNoRetry` hold a presence message, or an action message naming a presence-scoped action, until `PresenceSetNamespace` succeeds; the first such message on a socket sends it. A failed request clears it, so the next presence message asks again.
3. `ConnectionWireCodec` encodes the command using current schema dictionaries and replaces the logical `type` name with its numeric wire ID from the shared registry (`WireMessageType`); `decodeMessage` maps numeric IDs back to the logical `InboundMessage` type names, so the rest of the SDK never sees numeric wire IDs.
4. `PendingRequests` records the request id; store writes also get the `writeTimeoutMs` timer. Once a write is sent, `StoreImpl` adds it to the overlay and delivers it ([Optimistic Overlay](#optimistic-overlay)).
5. An `ok` or `error` response resolves/rejects the request. A store write gets no `ok`: `WriteCommitted` resolves it, `WriteError` or `error` rejects it, and writes are never retried.
6. Server pushes update subscription and presence listeners. While the subscription tracker is synced, a write's deltas arrive before `WriteCommitted` for subscriptions registered before the writer checks the active subscription count for that write; subscriptions registered after that check are not guaranteed delta-before-`WriteCommitted`. The SDK delivers pending subscription snapshots before the `StoreImpl.write` promise resolves for the deltas that were produced and delivered; a write that produces no delta fires no callback. A write made while the tracker is disconnected can resolve before its queued deltas are delivered on reconnect; `reconnect()` drains and applies them. `flushNow()` flushes only pending batched snapshots, not the disconnected queue.

Public methods that receive an `ok` response expose it through a promise. Subscriptions return their handle synchronously; its `ready` promise settles once *this consumer* is registered — settlement rules live in [Store API → Subscription Lifecycle](../../docs/reference/store.md#subscription-lifecycle). Callbacks deliver initial results and later updates independently. `Actions.handle()` resolves after the server accepts the registration.

Recovery orchestration lives in `client.ts` (resolve-at-`synced`, emit `synced`/`reconnected`) and `connection.ts` (attach `DisconnectDetail` to every `disconnected`). Event contract: [Connection Management → Recovery Complete](../../docs/reference/connection.md#recovery-complete).

## Liveness Implementation

`ConnectionManager` implements the public contract in [Connection Management](../../docs/reference/connection.md). It owns the probe timer, randomizes the first deadline within `liveness.intervalMs`, tracks a single in-flight Ping id, sends Ping through `ConnectionWireCodec` before scope readiness, resets the timer from the response-correlation path, and closes the socket on probe timeout to use the existing reconnect path.

## Complete Store Record Decoding

- `SchemaDictionary.decodeRecord` is the single authority for complete positional records from `StoreQuery`, `StoreSubscribe`, `StoreLoadMore`, and `StoreDelta` set operations. It validates the schema field count, decodes typed fields, and constructs the final nested SDK record in one pass.
- `ConnectionWireCodec` decodes correlated read rows before resolving their pending request. Query and subscribe requests provide the response table index directly; load-more keeps that index only in local pending-request context while the wire request contains just `subId` and `nextCursor`.
- `StoreImpl` and `SubscriptionTracker` receive final nested records. They must not reinterpret positional rows or unflatten complete records.
- A malformed correlated record rejects its pending request. A malformed delta push is dropped without preventing later complete messages in the same frame from being processed.

## Optimistic Overlay

Contract: [ADR-018](../architecture/adrs.md#adr-018-mutation-outcomes-and-optimistic-local-state) and [Store API → Optimistic Writes](../../docs/reference/store.md#optimistic-writes).

- `StoreImpl.write` sends the message first, then `showLocally` builds overlay ops from that sent message (`overlayOps`), so the overlay sees exactly the field paths and values the server does. Delivering after the send keeps a callback that writes from reordering writes on the wire.
- Shaping goes through `SchemaDictionary`: `expandNullNamespaces`, shared with `encodeValue`, clears object namespaces; arrays take the server's sorted-set form; a create gets every schema field plus provisional system fields from `tracker.provisionalTime()`, which stays above the largest `updated_at` the tracker has seen.
- `PendingWrites` holds each entry's ops per document in send order; `apply` replays them over the flattened committed record. Committed records stay untouched in `MaterializedView.records` and `SubscriptionEntry.serverRecord`.
- A document's committed base comes from the entry itself, else from any view or listen of the collection that holds it. Without one, only a pending create produces a row.
- A view admits an overlaid row when `MaterializedView.matches` holds; `compileWhere` builds it once per entry from the subscribe message.
- `refresh(keys)` updates delivered arrays incrementally: copy, find the row by id, replace it in place when the comparator ranks old and new equal, else remove it and binary-insert. Full sorts happen only for server delta flushes and initial snapshots, which apply the overlay too.
- `settle` drops the entry (`commit` or `fail`), calls `flushNow()` on commit, then `refresh`. `markNotReady` (disconnect, namespace commit) clears the overlay and refreshes.
- Each delivery stores `deliveredPending` (views: id set; listens: boolean) next to `deliveredValue`; callbacks receive it as `meta.pending` and handles read it through `pendingIds` / `isPending`.

## Subscription Delivery Contract

- `store.subscribe` callbacks receive the current full snapshot of matching records and fire **at most once per event-loop tick** while deltas arrive. Local writes add a synchronous delivery from the write call (and one when they settle). Deltas within a tick are applied to the local materialized view in arrival order, then one snapshot is delivered. A tick whose ops applied nothing (e.g. removes of absent records) fires no callback. The view state read inside a callback is always current; only the callback timing is batched (≈1 tick, sub-ms to a few ms under load). Unchanged records keep their object reference across snapshots.
- `store.listen` callbacks are synchronous per emitted committed delta within the message handling task (single-record projection, O(1) per delta). A field-path delta whose projected value is deep-equal to the last delivered value is not delivered; document-level listens deliver each updated record. A delta represents one record's transaction endpoints, not one write: repeated writes to a record in one writer transaction may yield one callback, and create-then-delete may yield none.
- **First snapshot.** `SubscriptionTracker.dispatchInitialSnapshot` applies a view's non-empty snapshot synchronously (`_applyToSubscription`) when the tracker is connected and the entry has no `deliveredValue` yet: inside `acceptAck`, so the callback has it before `ready` resolves, and inside `reconnect()`'s `beforeDrain`, so a replay snapshot lands before queued deltas drain. `loadMore` pages and disconnected-queue snapshots go through `dispatch` and keep the per-tick batching. Empty views (`[]`) and absent listens (`null`) are also delivered synchronously.
- Both preserve per-subscription arrival order; there is no cross-subscription ordering contract.
- Delivery is per server subscription, not per consumer: all consumers of a shared key observe the same snapshots at the same times, without per-consumer buffering or divergence. `_deliver` iterates a copy of the key's callbacks and skips any detached during the loop, so a consumer that detaches inside its callback neither fires again nor makes the next consumer miss the delivery.

## Subscription Registration Lifecycle

- **Readiness queue.** `listen`/`subscribe` issued before session readiness are held in a pending queue and dispatched when readiness is reached. Readiness must be awaited by re-checking after each connection cycle: `awaitSchemaSync()` rejects on mid-session drops, so a bare single await is wrong — the flush loop catches rejection and waits for the next cycle. Contract (flush points, disconnect disposal, writes excluded): [Store API → Readiness queue](../../docs/reference/store.md#readiness-queue).
- **Keyed sharing.** One server subscription per key (key definition: [Store API → Keyed sharing](../../docs/reference/store.md#keyed-sharing)). `StoreImpl`'s keyed registry owns key→subId, refcounts, per-key pagination state (`nextCursor`, `hasMore`), and grace timers. Establishment races use the presence generation-guard pattern (`presence.ts` establish loop): detach-during-establishment re-checks the refcount when the wire response lands and unsubscribes immediately if it is zero.
- **Deltas before the ack.** The server registers a subscription before it reads the snapshot, so deltas can arrive before the `ok` that reveals their subId, and the snapshot may predate them. While any subscribe is in flight, `SubscriptionTracker` holds deltas for unknown subIds. `acceptAck` registers the entry, delivers the snapshot, then replays that subId's held deltas in arrival order into the same flush. When no subscribe is in flight the held deltas are discarded; deltas for unknown subIds are then dropped with a warning.
- **Handles.** Contract: [Store API → Handles and `ready`](../../docs/reference/store.md#handles-and-ready). `listen`/`subscribe` validate input, then return an inert disposed handle for an already-aborted `signal` (no key, no wire). Otherwise `attach` wraps the callback in a fresh `deliver` closure and records a `ConsumerState` in `state.consumers`, so one callback passed twice is two consumers. `ready` is created with an internal `.catch(() => {})`.
- **Settlement.** Attaching to an established key resolves `ready` at once and delivers the retained value on a microtask guarded by `state.callbacks.includes(deliver)`, skipped when a newer delivery (`deliveryRevision`) already reached the consumer. Otherwise `ready` follows the key's establishment: interim retries in `establishLoop`/`afterEstablishFailure` (stale `scopeGen`, `!sessionReady`, `switchPending > 0`) keep it pending; a definitive failure disposes each live unsettled consumer, emits `error` once per consumer, calls its `onError` (isolated with `reportListenerError`), and rejects `ready`. Detach (`unsubscribe`/`unlisten`/abort) is idempotent, resolves a pending `ready`, and never calls `onError`.
- **Disconnect and replay drop.** `rejectPending` (`client.disconnect()`) disposes unsettled consumers with `CONNECTION_FAILED`, calls `onError`, and rejects `ready` without emitting `error`. `dropRegistration(subId, error)` drops the key and disposes every live consumer with the client's error, calling `onError`; the client emits that error once.
- **`loadMore`.** A disposed handle resolves at once. Before the ack, it awaits `ready` (propagating its rejection), re-checks `disposed`, then pages the key.
- **Grace teardown.** Last-consumer detach schedules the wire unsubscribe after the contract's grace window via a single `setTimeout` per key, cancelled on re-attach.
- **Snapshots.** `getSnapshot()` returns the entry's `deliveredValue`: for collections the sorted `materializedView.records` with the overlay applied, for listens the last projected value.
- **Namespace switch.** `setStoreNamespace` flushes every live store key against the new namespace through the registry before resolving; registry refcounts are preserved across re-dispatch. Presence and action replay is scoped to `setPresenceNamespace`.

## Error And Retry Rules

- Public server codes mirror [Error Taxonomy](./error-taxonomy.md).
- SDK-local `CONNECTION_FAILED`, `TIMEOUT`, and `INVALID_PATH` are created client-side.
- Retry behavior is driven by error category plus `retryAfter` when supplied by the server. A `RATE_LIMITED` read waits `retryAfter` and is resent; a write is never resent.
- Auth refresh/token failure must not silently retry an unauthorized operation under stale identity.
- Every SDK-produced `AUTH_FAILED` is an `AuthRequiredError` (via `ZyncBaseError.fromServerResponse` and `auth.ts`); construct auth failures through that class, never a bare `ZyncBaseError`. `signOut()` contract: [Connection Management → client.signOut()](../../docs/reference/connection.md#clientsignout).

## Maintenance Rules

- A wire message change must update `connection_wire.ts` (registry + encode/decode), server `src/wire/*`, [Wire Protocol](./wire-protocol.md), and relevant tests together.
- A public API type change must update `types.ts` and `index.ts` exports together.
- SDK distribution changes must keep `sdk/typescript/client/src/index.ts`, emitted declarations, and the CLI build entry aligned.
- Store and presence APIs stay separate; do not reintroduce presence through store paths.
- SDK docs should name modules/types and responsibilities, not mirror implementation code.
