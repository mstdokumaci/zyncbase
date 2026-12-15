---
title: Type Generation
description: Generate end-to-end TypeScript types, typed React hooks, row aliases, and UI enum/limit constants from schema.json.
---

# Type Generation

`zyncbase-generate` reads the same [schema.json](../reference/schema.md) that the server boots with and emits a self-contained TypeScript module with schema types, `createAppClient`, row aliases, and constraint constants.

## Generate Types & React Bindings

```sh
bunx -p @zyncbase/client zyncbase-generate --schema schema.json --out src/zyncbase-schema.ts
```

With `@zyncbase/client` installed, `bunx` runs your local version so generated types stay aligned with the SDK you ship. In `package.json` scripts, invoke `zyncbase-generate` directly:

```json
{
  "scripts": {
    "types": "zyncbase-generate --schema schema.json --out src/zyncbase-schema.ts --react src/zyncbase-bindings.ts",
    "types:check": "zyncbase-generate --schema schema.json --out src/zyncbase-schema.ts --react src/zyncbase-bindings.ts --check"
  }
}
```

Passing `--react <path>` emits a `"use client"` hooks module bound via `createZyncBaseReact`, keeping the core `zyncbase-schema.ts` file React-free so backend workers and non-React code can import it safely.

Passing `--solid <path>` instead emits a Solid bindings module bound via `createZyncBaseSolid` (see [Solid API](../reference/solid.md)), with the same guarantee for the base types file. Use only one of the two flags per generated bindings module.

## Using `createAppClient` and `AppClient`

The generated file exports `AppClient` (your client type bound to `ZyncBaseSchema`, `ZyncBaseActions`, and `ZyncBasePresence`) and `createAppClient` (a `createClient` wrapper with the type arguments pre-filled):

```ts
import { type AppClient, createAppClient } from "./zyncbase-schema";

const client: AppClient = createAppClient({
  url: "ws://localhost:3000",
});

await client.store.set("users.alice.age", 30); // value type checked
await client.store.get("users.alice.age"); // Promise<number | undefined>
await client.store.query("countries", {
  where: { count: { gte: 10 } },
  orderBy: [{ count: "desc" }],
}); // rows include id, owner_id, created_at, updated_at

const joined = await client.actions.call("player_join", {
  name: "Alice",
  country_id: 1,
  session_id: "...",
}); // joined.user_id is typed
await client.presence.set({ status: "active" }); // enum checked when declared
```

### What Is Checked at Compile Time

- Collection names, dot-path and 3-segment tuple-path fields.
- `get`, `set`, `create`, and `listen` value types.
- `query`, `queryOne`, `queryAll`, `subscribe` rows, and `getSnapshot()`.
- `where` field paths and operators; single-field `orderBy` clauses.
- `batch` operations (schema-checked paths, values, and `if` clauses).
- `increment` numeric leaf fields.
- Action names, params, `enum` unions, and sync return shapes.
- User and shared presence payloads.

Reads include server-issued `id`, `owner_id`, `created_at`, and `updated_at` (timestamps in Unix microseconds); writes accept schema fields only.

> [!NOTE]
> Annotating an array as `AppBatchOperation[]` checks each operation's shape and value, but widens dot-string paths. Inline the array inside `store.batch([...])` (or use tuple paths like `["tasks", id, "status"]`) when you also want the strict 3-segment path check.

## Row Aliases, `enums`, and `limits`

The generated file exports `AppRowOf<C>`, one `<Collection>Row` alias per collection, and `as const` `enums` and `limits` objects so application code and UI validation stay tied to `schema.json`:

```ts
import {
  type AppRowOf,
  type RoomsRow,
  enums,
  limits,
} from "./zyncbase-schema";

const row: AppRowOf<"rooms"> = /* a stored row */;
const typed: RoomsRow = row;
const nameMax = limits.store.members.name.maxLength;
const templates = enums.store.rooms.template; // readonly ["retro", "list"]
```

- Aliases capitalize each `_`-separated segment and never singularize (`country_chunks` → `CountryChunksRow`, `countries` → `CountriesRow`).
- `enums` and `limits` omit sections with no declared enums or limits, and are omitted completely when the schema declares none.

## Detecting Server Schema Major Changes

Generated files export `schemaVersion`, matching the `"version"` in `schema.json`. Compare it with `client.schemaVersion` and listen to the `"schemaChange"` event to detect when a deployed server advances to a new major version (`previousVersion` → `version`) and prompt or reload stale browser tabs. See [Connection Management → `client.schemaVersion`](../reference/connection.md#clientschemaversion).

## Writing Generic Helpers

Parameterize reusable helpers over the schema type (`Store<S>`, `ZyncBaseClient<S>`) instead of annotating them with the bare fallback `ZyncBaseClient` type: the typed and permissive surfaces are not mutually assignable, so `ZyncBaseClient<ZyncBaseSchema>` does not flow into a parameter typed as bare `ZyncBaseClient`.

## Regeneration Lifecycle

| When | Command |
|---|---|
| Schema changed | Run `zyncbase-generate --schema ... --out ...` and commit the generated file alongside `schema.json` and any migration folder (`zyncbase migrate new`). |
| Local development | Add `--watch` (for example as a `--run` command under `zyncbase dev`) to regenerate on save. |
| CI | Add `--check` to exit non-zero if committed generated files are stale. |

Generated files are the single source of truth for client TypeScript types — never edit them by hand.
