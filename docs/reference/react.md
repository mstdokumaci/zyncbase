---
title: React API
description: React 19 hooks, ZyncBaseProvider, typed hook factories, and useYjsDocument for @zyncbase/client/react.
---

# React API (`@zyncbase/client/react`)

The React entry point provides hooks for the ZyncBase client in React 19 applications. Each hook is a view over a core SDK primitive, whose reference defines its behavior; this page covers what the hooks add.

Related contracts: [Store API](./store.md), [Presence API](./presence.md), [Actions API](./actions.md), [Connection Management](./connection.md), and [Error Handling](./errors.md).

## Package

Import the React bindings from `@zyncbase/client/react`. React `^19.2.0` is an optional peer dependency, so applications that use only the core client do not need React.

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
  orderBy: [{ created_at: "desc" }],
});

const skipped = useQuery("tasks", "skip");
```

- `data` contains the current matching records. It is empty before the first result and while skipped.
- `pending` contains the IDs of records showing [uncommitted writes](./store.md#optimistic-writes).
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
- `isPending` is true when `value` shows an [uncommitted write](./store.md#optimistic-writes).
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

Reads peer presence and declares the current user's presence.

```tsx
const { mine, peers } = usePresence({ status: "typing" });
```

- `mine` is the current user's `PresenceEntry`, or `undefined` before presence is available.
- `peers` contains other users' presence entries.
- `state` is declarative: each mounted component owns one [`presence.layer()`](./presence.md#presencelayerinitial), so later-mounted components win per key and unmounting clears what the component declared. Changing `state` keeps the component's precedence.

### `useSyncStatus()`

Returns the client's [`syncStatus`](./connection.md#events): `{ status, synced }`.

```tsx
const { status, synced } = useSyncStatus();
```

### `useClient()`

Returns the client supplied to `ZyncBaseProvider`. Use it for typed writes and client features without a dedicated hook.

`useOptionalClient(override?)` returns `override` when provided; otherwise it reads the nearest `<ZyncBaseProvider>` client via `use()` (or returns `null` outside a provider), for hooks that accept an explicit `client` option.

```tsx
const client = useClient();
await client.store.set("users.u1.name", "Alice");
await client.store.create("tasks", { title: "New" });
```

## Yjs Hook (`@zyncbase/client/yjs/react`)

`useYjsDocument(documentId, options?)` runs a [`watchYjsDocument`](../guides/yjs-collaboration.md#3-document-lifecycle-watchyjsdocument) for the mounted component and returns its state. Phases, pausing, error routing, and `editorDocOf` are defined there; schema setup, awareness, and compaction are in the rest of that guide.

```tsx
import { editorDocOf } from "@zyncbase/client/yjs";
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
const editorDoc = editorDocOf(phase, doc);
```

- The client comes from `options.client` when set, otherwise from `<ZyncBaseProvider>`. A `null`, empty, or missing `documentId` keeps the hook idle and requires no provider; an id with `enabled` on outside a provider throws the same error as the other hooks.
- `enabled: false` returns `idle` and pauses the document; turning it back on resumes the same document from the first render.
- Options are compared field by field, so inline `collections` and `awareness` objects do not recreate the document. Changing the id, a collection name, a numeric option, or the awareness namespace, preset, client id field, or instance does, and the previous document is never returned after that change.
- `onError`, `toPresence`, and `fromPresence` are React Effect Events, so updated callbacks take effect on the existing document.
- The document is destroyed on unmount and when it is recreated.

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

`useQuery` and `useListen` report initial loading and subscription errors in their return values. They do not suspend or throw those errors during rendering. See [Error Handling](./errors.md) for error types and codes.

- An error that ends the subscription — a registration failure or a [replay drop](./store.md#handles-and-ready) after reconnect — clears `data` to `[]` and `value` to `undefined` along with setting `error`, so a component never keeps showing data the user may no longer read.

## Available bindings

The React entry point provides the provider and hooks listed above, plus the Yjs document hook from `@zyncbase/client/yjs/react`.

See [Quorum: Live Decision Room](../examples/quorum.md) ([live demo](https://quorum.zyncbase.dev)) for a complete React 19 app built with generated typed hooks.
