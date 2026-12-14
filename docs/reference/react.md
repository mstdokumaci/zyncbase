---
title: React API
description: React 19 hooks, ZyncBaseProvider, typed hook factories, and useYjsDocument for @zyncbase/client/react.
---

# React API (`@zyncbase/client/react`)

The React entry point provides hooks for the ZyncBase client in React 19 applications. It uses the same client and data model as the regular SDK.

Related contracts: [Store API](./store.md), [Presence API](./presence.md), [Actions API](./actions.md), [Connection Management](./connection.md), and [Error Handling](./errors.md).

## Package

Import the React bindings from `@zyncbase/client/react`. React `^19.0.0` is an optional peer dependency, so applications that use only the core client do not need React.

## Provider

```tsx
import { ZyncBaseProvider } from "@zyncbase/client/react";

<ZyncBaseProvider client={client}>
  <App />
</ZyncBaseProvider>
```

The provider makes a client available to hooks. It does not connect for you; call `await client.connect()` when your application is ready to start the session.

It also accepts `onError`, which subscribes to the client's `error` event while the provider is mounted:

```tsx
<ZyncBaseProvider client={client} onError={(error) => report(error)}>
  <App />
</ZyncBaseProvider>
```

Omit it and no listener is attached. All providers and hook factories share one React context, so a provider returned by `createZyncBaseReact` also serves the default hooks from `@zyncbase/client/react`.

## Hooks

### `useQuery(collection, options | "skip")`

Subscribes to matching records in a collection.

```tsx
const { data, pending, isLoading, error } = useQuery("tasks", {
  where: { done: false },
  orderBy: [{ createdAt: "desc" }],
});

const skipped = useQuery("tasks", "skip");
```

- `data` contains the current matching records. It is empty before the first result and while skipped.
- `pending` contains the IDs of records whose displayed values include uncommitted writes. It is empty before the first result and while skipped.
- `isLoading` is true until the first result arrives. It is false while skipped.
- `error` is a `ZyncBaseError` when the subscription could not be created or was dropped ([Loading and Errors](#loading-and-errors)); otherwise it is `null`.
- The `"skip"` argument disables the query while keeping the hook call unconditional.

The hook does not expose pagination. Use the client API for `loadMore` and `hasMore`.

### `useListen(path)`

Subscribes to a value at a store path.

```tsx
const { value, isPending, isLoading, error } = useListen("users.alice.status");
```

- `value` is `undefined` until the first result arrives.
- `isPending` is true when the displayed value includes an uncommitted write.
- `isLoading` and `error` follow the same rules as `useQuery`.
- When `path` changes, the hook listens to the new path.

### `useAction(name, options?)`

Returns a typed function that calls a server action.

```tsx
const join = useAction("player_join");
await join({ name: "Alice", country_id: 1 });
```

The function returns the action result and rejects when the call fails. Handle loading and errors in the component that calls it. Its parameter and result types come from the generated `ZyncBaseActions` type.

### `usePresence(state?)`

Reads peer presence, declares the current user's presence, and publishes ad-hoc updates.

```tsx
const { mine, peers, publish } = usePresence({ status: "typing" });
```

- `mine` is the current user's `PresenceEntry`, or `undefined` before presence is available.
- `peers` contains other users' presence entries.
- `state` is declarative. Each mounted component owns one layer; layers merge with later-mounted components winning. Removed keys are cleared leaf by leaf, and updates are coalesced in a microtask so StrictMode's mount/unmount/remount sends nothing extra. Layers re-apply after a reconnect and after `setPresenceNamespace`.
- Declarative writes are serialized: a change during an in-flight write is reconciled after it settles, so an older retry cannot overwrite newer state. Removed fields stay pending until their clear is delivered.
- A self-only presence broadcast also refreshes the hook, so `mine` updates without an unrelated render.
- A failed presence write is not retried on its own; the next flush (a change, reconnect, or forced reapply) reconciles it.
- `publish(data)` updates the current user's presence immediately using the merge behavior of `presence.set`. It resolves even when the write fails; the failure is reported through the client's `error` event, except a `REQUEST_SUPERSEDED` cancellation, which rejects. A published value can be overwritten when a declarative value changes or when a forced reapply occurs (reconnect or namespace switch); an idle flush leaves it alone. `publish` and `presence.remove()` bypass the declarative queue.

### `useSyncStatus()`

Returns the client's connection state and whether the session has synchronized.

```tsx
const { status, synced } = useSyncStatus();
```

`status` is one of `"connecting"`, `"connected"`, `"reconnecting"`, or `"disconnected"`. `synced` becomes true after synchronization and returns to false when the connection leaves the connected state. For disconnect details, listen to the client's `disconnected` event.

### `useClient()`

Returns the client supplied to `ZyncBaseProvider`. Use it for typed writes and client features without a dedicated hook.

`useOptionalClient()` returns the nearest client or `null` outside a provider, for hooks that can also accept an explicit `client` option.

```tsx
const client = useClient();
await client.store.set("users.u1.name", "Alice");
await client.store.create("tasks", { title: "New" });
```

## Yjs Hook (`@zyncbase/client/yjs/react`)

For schema setup, awareness cursor presets, and server-side compaction, see [Yjs Collaboration Guide](../guides/yjs-collaboration.md).

`useYjsDocument(documentId, options?)` owns the `Y.Doc` and `ZyncBaseYjsProvider` for one document:

```tsx
import { useYjsDocument } from "@zyncbase/client/yjs/react";

const { phase, doc, provider, error } = useYjsDocument(
  pageId || null,
  {
    collections: {
      documents: "pages",
      snapshots: "page_snapshots",
      updates: "page_changes",
    },
    awareness: { namespace: pageNamespace(pageId), preset: "prosemirror" },
  },
);
```

- Returned state is `{ phase, doc, provider, error }`. `phase` is the request lifecycle: `idle` (no id, paused, or not started), `loading` (the first load of this document is pending), `ready` (synced), `reconnecting` (synced before; the connection dropped or is resyncing), or `failed` (a load failure that cannot retry; `error` is set). `doc` and `provider` are `null` while idle or failed and in the pending commit before handles exist; they stay non-null through reconnects. `phase === "ready"` means synced; `phase === "loading"` is initial loading only: a reconnect is `reconnecting`, not loading. The raw connection status is `provider?.status`. A dropped connection leaves the provider active, so the document stays usable and resyncs on reconnect.
- The client comes from `options.client` when set, otherwise from `<ZyncBaseProvider>`.
- `enabled` defaults to `true`. A `null`, empty, or missing `documentId` keeps the hook idle and requires no provider. `enabled: false` pauses: it disconnects the provider, keeps buffered edits, and reuses the same document when re-enabled. A hook mounted disabled never connects, and stays idle when no client is available.
- Passing `enabled: true` with a document id outside a provider throws the same error as the other hooks.
- `error` reports document load and sync failures. A later successful sync clears it. Write and subscription failures while synced go to `options.onError` when set; they also surface through the provider's `error` event and `flush()`.
- `onError` is held in a ref, so changing its identity does not recreate the document.
- `editorDocOf(phase, doc)`, exported next to the hook, returns `doc` for `ready` and `reconnecting` and `null` otherwise: the editor gate that stays mounted through reconnects.
- Options are compared field by field. Inline `collections` and `awareness` objects do not recreate the document; changing the document id, a collection name, a numeric option, the awareness namespace or preset, or the awareness instance does.
- `toPresence` and `fromPresence` are held in refs, so changing the callback identity does not recreate the document. `preset` and custom transforms remain mutually exclusive.
- The hook connects the provider, forwards `status`, `sync`, and `error` events, and destroys the provider and the document on unmount or when the options change. Apps must not destroy the returned provider or document themselves; the hook owns their lifetime.

Awareness requires the document namespace to be the connection's presence namespace. `awareness.namespace` must be a non-empty string. `connect()` calls `client.setPresenceNamespace(awareness.namespace)` before the bridge starts.

## Generated Types

The hooks can use generated schema, action, and presence types through `createZyncBaseReact`:

```tsx
const z = createZyncBaseReact<ZyncBaseSchema, ZyncBaseActions, ZyncBasePresence>();

<z.ZyncBaseProvider client={client}>
  <App />
</z.ZyncBaseProvider>

const { data } = z.useQuery("tasks", { where: { done: false } });
const join = z.useAction("player_join");
```

The factory provides typed versions of the same provider and hooks.

`zyncbase-generate --schema ... --out ... --react <path>` writes that factory call to a `"use client"` module for you. The base schema-types file stays React-free, so workers and non-React apps can import it; only the `--react` output imports `@zyncbase/client/react`. The generated module exports the hooks the schema types: the provider, client, query, listen, and sync-status hooks always, `useAction` when the schema declares actions, and `usePresence` when it declares presence. See [Type Generation Guide](../guides/type-generation.md) for the full codegen workflow.

## Loading and Errors

`useQuery` and `useListen` report initial loading and subscription errors in their return values. They do not suspend or throw those errors during rendering. Action calls return promises and reject on failure. See [Error Handling](./errors.md) for error types and codes.

- Loading ends when the subscription is acknowledged, even if the server delivered nothing for it.
- An error that ends the subscription — a registration failure or a [replay drop](./store.md#handles-and-ready) after reconnect — clears `data` to `[]` and `value` to `undefined` along with setting `error`, so a component never keeps showing data the user may no longer read.

## Current Scope

The React entry point includes the provider and hooks listed above, plus the Yjs document hook in `@zyncbase/client/yjs/react`. It does not include Suspense hooks, a pagination hook, a TanStack Query adapter, React Native bindings, or devtools.
