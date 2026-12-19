---
title: Quickstart
description: Start a local ZyncBase server and subscribe to live store queries, presence, and React hooks in five minutes.
---

# Quickstart

This guide takes you from zero to a live filtered subscription, presence updates, and React 19 hooks running against a local ZyncBase server.

## 1. Initialize or Install the Packages

Scaffold a new project with bare config, schema, authorization, lockstep packages (`zyncbase` and `@zyncbase/testing` in `devDependencies`, with version-locked docs bundled under `node_modules/zyncbase/docs/`), and `AGENTS.md`:

```sh
bunx zyncbase init my-app
cd my-app
bun install
```

> [!TIP]
> Building with Claude Code, Cursor, Codex, or another coding agent? `zyncbase init` automatically generates `AGENTS.md` pointing to the version-locked docs in `node_modules/zyncbase/docs/` — see [AI-Assisted Development](../guides/ai-assisted-development.md) for the agent verification loop and reference architecture tips.

Or install into an existing project at the exact same version:

```sh
bun add --exact @zyncbase/client @zyncbase/backend
bun add -D --exact zyncbase @zyncbase/testing
```

## 2. Create `zyncbase-config.json`

Anonymous access is disabled by default. For this local quickstart, enable anonymous auth and declare an inline `tasks` collection:

```json
{
  "authentication": {
    "anonymous": { "enabled": true }
  },
  "schema": {
    "version": "0.1.0",
    "store": {
      "tasks": {
        "fields": {
          "status": { "type": "string" },
          "title": { "type": "string" }
        }
      }
    }
  }
}
```

> [!NOTE]
> When `authorization` is omitted, ZyncBase applies built-in playground rules: reads are open, writes are allowed on rows owned by the current user, and presence is open in the `public` namespace. Add an explicit [Authorization](../reference/authorization.md) file before deploying to production.

## 3. Start the Dev Server

`bunx zyncbase` uses the installed launcher, downloads and verifies the native binary for your platform on first run, and starts ZyncBase with local development defaults (`localhost` origins allowed, dev secrets generated when needed):

```sh
bunx zyncbase dev --config zyncbase-config.json --ephemeral
```

The `--ephemeral` flag uses a temporary data directory that is deleted on exit. Without `--ephemeral`, data persists in `./data`.

## 4. Subscribe and Write Live Data

Connect a client with `@zyncbase/client`, subscribe to a filtered query, and write a row:

```ts
import { createClient } from "@zyncbase/client";

const client = createClient({
  url: "ws://localhost:3000",
  auth: { anonymous: true },
});

await client.connect();

// Live subscription: callback fires with the initial rows and on every matching change.
// `subscribe` returns its handle at once; `ready` resolves when the initial rows are in.
await client.store.subscribe(
  "tasks",
  {
    where: { status: { eq: "active" } },
    orderBy: [{ created_at: "desc" }],
    limit: 50,
  },
  (tasks, { pending }) => {
    console.log("Active tasks:", tasks, "Pending IDs:", pending);
  },
).ready;

// Atomic write: matching local subscriptions update optimistically, then settle on commit
await client.store.set("tasks.t1", {
  title: "Ship realtime app",
  status: "active",
});
```

See [Store API](../reference/store.md) and [Query Language](../reference/query-language.md) for all CRUD, batching, conditional `if`, and filtering options.

## 5. Track Who Is Online

Without a `presence` block in your schema, every user gets a built-in `status` string field:

```ts
await client.presence.set({ status: "active" });

await client.presence.subscribe((users) => {
  for (const user of users) {
    console.log(user.userId, user.data.status);
  }
});
```

Declare richer presence fields (such as cursors, typing indicators, or shared namespace state) in [Schema → Presence](../reference/schema.md#presence-schema-presence).

## 6. Wire React 19 Hooks

`@zyncbase/client/react` provides hooks over the same connected client. `<ZyncBaseProvider>` shares the client instance with descendant components. It does **not** call `client.connect()`, so connect the client in your app bootstrap:

```tsx
import { createClient } from "@zyncbase/client";
import {
  ZyncBaseProvider,
  useListen,
  usePresence,
  useQuery,
} from "@zyncbase/client/react";

const client = createClient({
  url: "ws://localhost:3000",
  auth: { anonymous: true },
});
await client.connect();

function Tasks() {
  const { data, isLoading, error } = useQuery("tasks", {
    where: { status: { eq: "active" } },
  });
  const { value: status } = useListen("tasks.t1.status");
  const { peers } = usePresence({ status: "viewing" });

  if (error) return <p>Error: {error.message}</p>;
  if (isLoading) return <p>Loading...</p>;
  return (
    <div>
      <p>t1 status: {status} ({peers.length} peers online)</p>
      <ul>
        {data.map((task) => (
          <li key={task.id}>{String(task.title)}</li>
        ))}
      </ul>
    </div>
  );
}

export function App() {
  return (
    <ZyncBaseProvider client={client}>
      <Tasks />
    </ZyncBaseProvider>
  );
}
```

Using Solid 2 instead? `@zyncbase/client/solid` provides the same provider and typed bindings as accessors (`createQuery`, `createListen`, `createPresence`, `createSyncStatus`) over the same connected client. See the [Solid API](../reference/solid.md).

## Next Steps

- [Local Development](./local-development.md): Watch mode, `--run` process supervision, and dev secrets.
- [Type Generation](../guides/type-generation.md): Generate strict TypeScript types and typed React hooks from `schema.json`.
- [Authentication & Multi-Tenancy](../guides/auth-and-multitenancy.md): Replace anonymous playground rules with JWTs and `authorization.json`.
- [Action Workers](../guides/action-workers.md): Run trusted backend workers with `@zyncbase/backend`.
