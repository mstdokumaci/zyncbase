# Verso

A small Notion-like workspace on ZyncBase. Pages nest, bodies are rich text,
two people type into the same paragraph, and every page can be replayed from its
change log.

```sh
bun run demo:verso        # build ZyncBase + Vite dev server at http://localhost:5173
bun run demo:verso:dev    # same, without rebuilding ZyncBase
bun run test:verso
```

The dev server is Vite with HMR (port 5173, like Quorum); the app server and
ZyncBase run behind its proxy on 8080 and 3001. Quorum and Verso dev servers
both pin 5173, so run only one at a time.

To open the demo from another machine on your network, serve the production
bundle instead of the Vite dev server:

```sh
bun run demo:verso:build
HOST=0.0.0.0 bun run demo:verso:start
```

`HOST` is the bind address for both the app server and ZyncBase; without it
ZyncBase binds the `127.0.0.1` from `zyncbase-config.json`, so nothing is
exposed unless you ask. A wildcard host adds `http://<LAN address>:8080` for
each IPv4 network interface to the app's origins, which ZyncBase also adds to
its `allowedOrigins`. The app server enforces exactly its origin list. ZyncBase
also allows `localhost`, `127.0.0.1`, and `[::1]` origins on any port in
development, so the two listeners enforce slightly different browser-origin
policies. Two ports are exposed: the app on `8080` and ZyncBase on `3001`, so
open `http://<LAN address>:8080` and allow both through the firewall. Identity
is claimed, so anyone who can reach the URL can edit every page.

For IPv6 access too, bind with `HOST=::`, which listens on IPv4 and IPv6, and
add the IPv6 origin. `ORIGINS` replaces the default, so keep `localhost` in it:

```sh
HOST=:: ORIGINS="http://localhost:8080,http://[<LAN IPv6 address>]:8080" bun run demo:verso:start
```

ZyncBase runs [`zyncbase-config.json`](./zyncbase-config.json); data lives in
`examples/verso/data/`. Runtime settings use the shared `PORT`, `HOST`,
`ORIGINS`, and `ZYNCBASE_*` variables; see [the shared README](../shared/README.md).
For production deployment with Cloudflare Workers Static Assets + Nginx and
the scheduled daily reset, follow [the shared deployment guide](../DEPLOYMENT.md):
build static assets with `bun run demo:verso:build` and run `bun run demo:verso:start`
with `VERSO_SAME_ORIGIN_WS=1` and `VERSO_DAILY_RESET_UTC_HOUR=4` (plus optional
`VERSO_ASSETS_DIR`, `VERSO_DEPLOY`, and `CLOUDFLARE_ACCOUNT_ID`/`CLOUDFLARE_API_TOKEN`).

The demo uses one workspace (`verso:main`) and one claimed identity per browser:
the identity persists in `localStorage`, so reopening the browser restores it.
For a second person with their own caret, use a second browser profile, a
private window, or another browser. Same email in two windows is the same
person, and the two carets collapse into one — that is the presence semantics,
not a bug.

## What to try

1. Type in the welcome page from two windows at once (two browser profiles, if
   you want two people). The text merges; the titles do not (last write wins,
   on purpose).
2. Select a word: a floating toolbar appears with bold, italic, underline,
   strikethrough, and inline code. `⌘/Ctrl+B` and `**bold**` do the same thing.
3. Put the caret at the start of a line and type `/` for headings, lists,
   to-dos, quotes, code, dividers, and a link to another page.
4. Use the `⋯` menu in the sidebar to nest, reorder, and delete pages.
5. Press **History** and drag the slider: each step is the document as it
   existed after one committed change, labelled with who wrote it.
6. Leave and re-enter with a different name in one browser profile: another
   profile's window sees its creator/editor line under the title update without
   a reload, because the profile lives in a users row.
7. Go offline (DevTools → Network → Offline), keep typing, come back. The body
   merges on reconnect.

## How it is put together

A page is one row. Its body is a Yjs document; its metadata is columns on the
same row:

```
users            id, external_id, name (global: one row per person)
pages            id, title, icon, parent_id → pages (cascade), position,
                 compaction_version, current_snapshot_id
page_changes     append-only Yjs updates, chunked, written by the provider
                 (compacted: false) and marked by the compactor
page_snapshots   compacted Yjs state, written by the compactor
```

Every row also carries system columns: `owner_id` (the writer's `users.id`,
stamped on creation and never rewritten), `created_at`, and `updated_at`. The
creator line under the title reads `owner_id`; the editor line reads the newest
`page_changes.owner_id`. Both are looked up in `users`, so no name is copied
onto a page.

Three consequences:

- **Deleting a page is one write.** `pages.parent_id` references `pages` with
  `onDelete: "cascade"`, and the chunk rows reference `pages` the same way, so a
  single `remove` deletes the subtree, every update, and every snapshot.
- **The title is last-write-wins; the body is a CRDT.** Renaming a page is a
  plain store write (`store.set(['pages', id, 'title'], …)`), because a name
  does not need merging. The body goes through Yjs, because prose does. The
  example shows both halves of ZyncBase in one screen.
- **The UI is Solid 2.** `bindings.ts` is generated with `--solid` and the
  components consume store, presence, and Yjs state as accessors
  (`createQuery`, `createPresence`, `createYjsDocument`); Tiptap is used
  through its core packages only, with no framework binding — the editor is
  mounted by hand and the selection toolbar is Tiptap's core BubbleMenu
  extension. Vite serves development; the production bundle is built by
  `build.ts` with `Bun.build` plus the same Solid Babel transform, because
  Vite/Rolldown has no FreeBSD arm64 binding to build with on the deployment
  VM (see [the shared deployment guide](../DEPLOYMENT.md)).
- **Presence carries the carets.** Tiptap writes `{user, cursor}` into a Yjs
  awareness instance; the provider mirrors it into `presence.user`, and the
  other client rebuilds the awareness state from presence. Cursors are plain
  relative-position JSON, not bytes — `type` and `item` are `{client, clock}`
  IDs, which is why the presence schema declares them as objects.

### Renamed collections

The SDK names its Yjs tables after the mechanism: `yjs_documents`,
`yjs_updates`, `yjs_snapshots`. Verso names them after its domain: `pages`,
`page_changes`, `page_snapshots`. The root `metadata.zyncbase.yjs` config in
`schema.json` maps each role to Verso's table, so the generated `collections`
constant and the schema validation are SDK behavior, not Verso code; see [the
client README](../../sdk/typescript/client/README.md) for the config format and
what the generator checks. The same object's `awarenessPreset` covers the
presence cursor schema and feeds `yjsAwarenessPreset`.

### History

`page_changes` is an append-only log, so history is a replay: assemble the
chunks in order, apply them to an empty `Y.Doc`, and render that document
read-only. No extra tables. The panel loads at most the 200 newest changes, so
the replay starts at the oldest loaded change, not at page creation; updates
that depend on earlier, now-absent content render without it. The compactor
deletes updates after `updateRetentionMs` (set to 7 days here), so both the
window and compaction can truncate the past. The panel shows its notice when it
hit the 200-change limit, or when the oldest loaded change is more than five
seconds (5,000,000 microseconds of `created_at`) after the page's creation.

## Identity is claimed, not verified

`POST /session` mints a JWT for whatever email the form contains. That is fine
for a demo and useless for a product. To make it real, verify the subject before
minting (passwordless link, OAuth, whatever) and keep the rest: ZyncBase only
cares that `$session.workspace` matches the namespace, so `authorization.json`
does not change. Anyone who can reach this demo can also rewrite any page.

Profile rows are the one exception: `users` writes are guarded by
`$doc.owner_id == $session.userId`, so a client can only edit its own row. That
is defence in depth rather than a boundary — claiming someone's email gives you
their `users.id` and the guard passes. Pages stay open to everyone on purpose.

## Limits this example accepts

- Offline covers the document body. Page titles, page creation, and deletes are
  store writes, and store writes are never retried: they fail while offline.
- One awareness-enabled document per tab, because presence is scoped per
  connection. Switching pages switches the presence namespace and rebuilds the
  provider.
- Images and file uploads are out; there is no upload endpoint.
- The selection toolbar covers inline marks only. Adding or editing a link is
  not wired; pasted URLs autolink through StarterKit's Link extension.
- Delete is immediate and cascades. There is no trash.
- Tiptap is pinned to one caret extension and the free starter kit; no paid
  Tiptap features are used.
- The Vite dev server needs a platform with Rolldown bindings (macOS/Linux).
  On FreeBSD arm64, use the production build above; it needs no native
  bindings.
- The user directory holds only a display name; your email stays in the browser
  you typed it into. It is the global `users` table, so a database shared by
  several workspaces pools profiles across them. Caret color is not stored at
  all: it is dealt from the palette to whoever is present on the page, and
  freed when they leave.
- "Edited by" comes from the change log, so it tracks body edits. Renaming a
  page or changing its icon writes the row and does not create a change row.
  The seeded welcome page was written by the service account, which has no
  profile, so it shows a time with no name.

## Files

| File | Purpose |
|---|---|
| `server.ts` | ZyncBase runtime, compactor, `/session`, static assets, and the welcome seed |
| `vite.config.mts` | Vite Solid plugin and the dev/preview proxy |
| `build.ts` | Production browser bundle via `Bun.build` + the Solid Babel transform |
| `schema.json` | `users` profiles + `pages` tree + `page_changes`/`page_snapshots` + presence fields |
| `authorization.json` | Workspace namespace and collection rules |
| `workspace.tsx` | Sidebar tree, routing (`#/<pageId>`), empty states |
| `page.tsx` | Provider lifecycle per page, title editing, avatars, icons, creator/editor line |
| `editor/` | Vanilla Tiptap setup, slash menu, sub-page node, cursor ↔ presence mapping |
| `history.tsx` | Replay panel and read-only preview |
| `seed.ts` | Deterministic welcome document, written server-side |
| `smoke.ts` | Two clients, cascade delete, caret round-trip, history replay |
