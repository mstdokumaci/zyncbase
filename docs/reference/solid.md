---
title: Solid API
description: Solid 2 reactive bindings, ZyncBaseProvider, and typed binding factories for @zyncbase/client/solid, plus createYjsDocument for @zyncbase/client/yjs/solid.
---

# Solid API (`@zyncbase/client/solid`)

The Solid entry point provides reactive bindings for the ZyncBase client in [SolidJS 2](https://www.solidjs.com) applications. Each binding is a view over a core SDK primitive, whose reference defines its behavior; this page covers what the bindings add.

Related contracts: [Store API](./store.md), [Presence API](./presence.md), [Actions API](./actions.md), [Connection Management](./connection.md), and [Error Handling](./errors.md). For React, see [React API](./react.md).

## Package

Import the Solid bindings from `@zyncbase/client/solid`. Solid `^2.0.0` is an optional peer dependency, so applications that use only the core client do not need Solid. The bindings target Solid 2's reactivity API (two-phase effects, accessor inputs) and do not support Solid 1.x.

## Provider

```tsx
import { ZyncBaseProvider } from "@zyncbase/client/solid";

<ZyncBaseProvider client={client}>
  <App />
</ZyncBaseProvider>
```

The provider makes a client available to descendant bindings. It does not connect for you; call `await client.connect()` when your application is ready to start the session.

It also accepts `onError`, which subscribes to the client's `error` event while the provider is mounted:

```tsx
<ZyncBaseProvider client={client} onError={(error) => report(error)}>
  <App />
</ZyncBaseProvider>
```

Omit it and no listener is attached. All providers and binding factories share one context, so a provider returned by `createZyncBaseSolid` also serves the default bindings from `@zyncbase/client/solid`.

A context value is read once, when a binding is created, so the client is fixed for the provider subtree's lifetime. To swap clients, remount the subtree (for example with a changing `key`ed parent or `<Show>`); unlike the React bindings there is no in-place client swap.

## Bindings

Reactive inputs are accessors. When a signal an accessor reads changes, the binding tears down its old registration, resets to its loading state, and registers again. The surrounding component or root owns the subscription and disposes it when it unmounts.

### `createQuery(collection, options)`

Subscribes to matching records in a collection and returns an accessor for the query state.

```tsx
const tasks = createQuery("tasks", () => ({
  where: { done: false },
  orderBy: [{ created_at: "desc" }],
}));

<Show when={!tasks().isLoading} fallback={<p>Loading…</p>}>
  <For each={tasks().data}>{(task) => <li>{task.title}</li>}</For>
</Show>
```

- `tasks().data` contains the current matching records. It is empty before the first result and while skipped.
- `tasks().pending` contains the IDs of records showing [uncommitted writes](./store.md#optimistic-writes).
- `tasks().isLoading` is true until the first result arrives. It is false while skipped.
- `tasks().error` is a `ZyncBaseError` when the subscription could not be created or was dropped ([Loading and Errors](#loading-and-errors)); otherwise it is `null`.
- Returning `undefined` from the options accessor skips the query while keeping the call unconditional, so a conditional query needs no branching around the binding:

```tsx
const tasks = createQuery("tasks", () =>
  userId() === undefined ? undefined : { where: { owner: userId() } },
);
```

The binding does not expose pagination. Use the client API for `loadMore` and `hasMore`.

### `createListen(path)`

Subscribes to a value at a store path and returns an accessor for the listen state.

```tsx
const status = createListen(() => "users.alice.status");
// status().value, status().isPending, status().isLoading, status().error
```

- `status().value` is `undefined` until the first result arrives.
- `status().isPending` is true when the value shows an [uncommitted write](./store.md#optimistic-writes).
- `isLoading` and `error` follow the same rules as `createQuery`.
- When the path accessor's value changes, the binding listens to the new path.

### `createAction(name, options?)`

Returns a typed function that calls a server action. Call it during component setup; the returned function is a plain async function, not a reactive computation.

```tsx
const join = createAction("player_join");
await join({ name: "Alice", country_id: 1 });
```

`options` is an [action call options](./actions.md) value or an accessor for one; an accessor is read untracked at call time, so it always reflects the latest flags. Options passed to the returned function override both. The function returns the action result and rejects when the call fails. Handle loading and errors in the component that calls it. Its parameter and result types come from the generated `ZyncBaseActions` type.

### `createPresence(state?)`

Reads peer presence and declares the current user's presence. The returned accessor holds `{ mine, peers }`.

```tsx
const presence = createPresence(() => ({ status: typing() ? "typing" : "online" }));
// presence().mine, presence().peers
```

- `mine` is the current user's `PresenceEntry`, or `undefined` before presence is available.
- `peers` contains other users' presence entries.
- The state accessor is declarative: each call owns one [`presence.layer()`](./presence.md#presencelayerinitial), so later-mounted components win per key and disposing clears what the component declared. Changing the accessor's value keeps the component's precedence.

### `createSyncStatus()`

Returns an accessor for the client's [`syncStatus`](./connection.md#events): `{ status, synced }`.

```tsx
const sync = createSyncStatus();
// sync().status, sync().synced
```

### `useClient()`

Returns the client supplied to `ZyncBaseProvider`. Use it for typed writes and client features without a dedicated binding.

```tsx
const client = useClient();
await client.store.set("users.u1.name", "Alice");
await client.store.create("tasks", { title: "New" });
```

`useOptionalClient()` returns the nearest client or `null` outside a provider, for bindings that can also accept an explicit `client` option.

## Yjs Document (`@zyncbase/client/yjs/solid`)

`createYjsDocument(documentId, options?)` takes accessors for the id and options and returns an accessor for a [`watchYjsDocument`](../guides/yjs-collaboration.md#3-document-lifecycle-watchyjsdocument) state. Phases, pausing, error routing, and `editorDocOf` are defined there; schema setup, awareness, and compaction are in the rest of that guide.

```tsx
import { editorDocOf } from "@zyncbase/client/yjs";
import { createYjsDocument } from "@zyncbase/client/yjs/solid";

const yjs = createYjsDocument(
  () => pageId() ?? null,
  () => ({
    collections: {
      documents: "pages",
      snapshots: "page_snapshots",
      updates: "page_changes",
    },
    awareness: { namespace: pageNamespace(pageId()), preset: "prosemirror" },
  }),
);
const editorDoc = () => editorDocOf(yjs().phase, yjs().doc);
```

- The client comes from `options.client` when set, otherwise from `<ZyncBaseProvider>`. A `null`, empty, or missing id keeps the binding idle and requires no provider; an id with `enabled` on outside a provider throws the same error as the other bindings at creation. If the id, `enabled`, or `options.client` later requires a missing client, the state becomes `failed` with a `ZyncBaseError`.
- `enabled: false` returns `idle` and pauses the document; turning it back on resumes the same document.
- The watch is recreated only when a structural field changes (the id, a collection name, a numeric option, the awareness namespace, preset, client id field, or instance). It never returns the previous document after that change. Inline option objects whose fields do not change keep the same document.
- `onError`, `toPresence`, and `fromPresence` are captured when the watch is created. Close over signals inside them to read the latest values when events fire; changing their identity does not recreate the document.
- The document is destroyed when the owner disposes and when it is recreated.

## Generated Types

The bindings can use generated schema, action, and presence types through `createZyncBaseSolid`:

```tsx
const z = createZyncBaseSolid<ZyncBaseSchema, ZyncBaseActions, ZyncBasePresence>();

<z.ZyncBaseProvider client={client}>
  <App />
</z.ZyncBaseProvider>

const tasks = z.createQuery("tasks", () => ({ where: { done: false } }));
const join = z.createAction("player_join");
```

The factory provides typed versions of the same provider and bindings.

`zyncbase-generate --schema ... --out ... --solid <path>` writes that factory call to a module for you. The base schema-types file stays framework-free, so workers and non-Solid apps can import it; only the `--solid` output imports `@zyncbase/client/solid`. The generated module exports the bindings the schema types: the provider, client, query, listen, and sync-status bindings always, `createAction` when the schema declares actions, and `createPresence` when it declares presence. See [Type Generation Guide](../guides/type-generation.md) for the full codegen workflow.

## Loading and Errors

`createQuery` and `createListen` report initial loading and subscription errors in their state. They do not suspend or throw those errors during rendering. See [Error Handling](./errors.md) for error types and codes.

- An error that ends the subscription, such as a registration failure or a [replay drop](./store.md#handles-and-ready) after reconnect, clears `data` to `[]` and `value` to `undefined` along with setting `error`, so a component never keeps showing data the user may no longer read.

## Available bindings

The Solid entry point provides the provider and bindings listed above, plus the Yjs document binding from `@zyncbase/client/yjs/solid`.

See [Verso: Collaborative Workspace](../examples/verso.md) ([live demo](https://verso.zyncbase.dev)) for a complete Solid 2 app built with generated typed bindings and `createYjsDocument`.
