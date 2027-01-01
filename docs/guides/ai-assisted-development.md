---
title: AI-Assisted Development
description: Build ZyncBase apps with AI coding agents using version-locked AGENTS.md, offline node_modules docs, llms.txt, strict schema typegen, and real-server tests.
---

# AI-Assisted Development

AI coding agents working on realtime apps face stale API knowledge, too many services to wire together, and slow feedback loops built on mocked databases. ZyncBase addresses each with version-locked docs, one server, and real-server tests:

- **One server, three strict JSON files:** Instead of wiring Postgres, Redis, a WebSocket relay, and a CRDT server, your agent edits `zyncbase-config.json`, `schema.json`, and `authorization.json`, and unknown keys fail immediately at startup.
- **Version-locked offline docs (`node_modules/zyncbase/docs/`):** Every release of the `zyncbase` npm package ships the exact Markdown docs matching that server and SDK version.
- **LLM-native web docs:** `https://docs.zyncbase.dev/llms.txt` indexes every page, and every URL on the docs site serves a verbatim `.md` mirror advertised via `<link rel="alternate" type="text/markdown">`.
- **Hard compile-time & startup guardrails:** `authorization.json` fails closed, `zyncbase-generate --check` turns `schema.json` into strict TypeScript paths/enums/limits/hooks, and `zyncbase migrate check` validates migrations before anything runs.
- **Fast real-server tests (`@zyncbase/testing`):** Agents verify queries, permissions, actions, and reconnects against a real ephemeral ZyncBase server inside `bun test`, without mocks or Docker Compose.

## New Projects (`zyncbase init`)

Scaffold a project with `zyncbase init`:

```sh
bunx zyncbase init my-app --react   # or --solid
cd my-app
bun install
```

Along with `zyncbase-config.json`, bare `schema.json` and `authorization.json`, and lockstep package versions, `zyncbase init` generates **`AGENTS.md`** automatically. It gives Claude Code, Cursor, Codex, Copilot, and Antigravity:

- A complete directory of version-locked docs under `node_modules/zyncbase/docs/` (including guides, references, operations runbooks, and example architectures).
- Project scripts (`dev`, `types`, `types:check`, `typecheck`, `migrate:check`, `test`).
- ZyncBase invariants and sharp edges (strict JSON, fail-closed authz, `${ZYNCBASE_*}` placeholders, service-only writes, guarded `store.batch`, and `retryOnConflict`).

Because the docs live inside `node_modules/zyncbase/docs/`, upgrading `zyncbase` upgrades the docs your agent reads in the same commit.

## Existing Projects (`AGENTS.md` / `CLAUDE.md` / Cursor Rules)

If you added ZyncBase to an existing repo without `zyncbase init`, drop this block into your `AGENTS.md`, `CLAUDE.md`, or editor rules file:

```markdown
## ZyncBase

- Read `node_modules/zyncbase/docs/index.md` and `node_modules/zyncbase/docs/nav.json`
  first so APIs, flags, and config grammar match the installed package version.
- Web index for tools without local file access: `https://docs.zyncbase.dev/llms.txt`
  (every page has a verbatim `.md` mirror).
- `zyncbase-config.json`, `schema.json`, and `authorization.json` are strict JSON
  and fail closed; anonymous access is disabled by default.
- After editing `schema.json`, regenerate types and verify against a real server:
  `bunx zyncbase-generate --schema schema.json --out src/zyncbase-schema.ts && bunx tsc --noEmit && bunx zyncbase migrate check --config zyncbase-config.json && bun test`.
```

## The Agent Verification Loop

Ask your agent to run these four commands after every schema, authorization, or backend change:

```sh
bun run types          # regenerate strict TS types & framework bindings
bun run typecheck      # catch bad paths, operators, action params, enums
bun run migrate:check  # validate migration chain & SQL allowlist
bun test               # real-server integration & authz matrix tests (@zyncbase/testing)
```

In existing repos without `zyncbase init`'s scripts, run the equivalent direct commands (or add them to `package.json`): `bunx zyncbase-generate --schema schema.json --out src/zyncbase-schema.ts`, `bunx tsc --noEmit`, `bunx zyncbase migrate check --config zyncbase-config.json`, and `bun test`.

- **Typecheck catches hallucinated APIs:** `createAppClient` rejects undeclared collection names, invalid dot/tuple paths, mismatched field types, bad `where` operators, wrong action params, and invalid presence enums.
- **Real-server tests catch rule bugs:** `createTestRuntime` from `@zyncbase/testing` boots the real server on a free port with an ephemeral data directory, so `expect(member.store.create(...)).rejects.toMatchObject({ code: "PERMISSION_DENIED" })` tests actual server enforcement. See [Testing Applications](./testing.md).

## Point Agents at Reference Architectures

When starting a non-trivial feature, point your agent at the example walkthrough that matches your app's shape so it copies proven patterns instead of inventing ad-hoc plumbing:

| Building… | Point your agent to… | Key pattern to copy |
| --- | --- | --- |
| Collaborative editor, nested pages, CRDT, history | [Verso](../examples/verso.md) (`node_modules/zyncbase/docs/examples/verso.md`) | LWW metadata + Yjs CRDT body on one row, cascade deletes, `awarenessPreset: "prosemirror"`, `ChunkAssembler` replay |
| Multi-user rooms, voting, live workflows, zero HTTP server | [Quorum](../examples/quorum.md) (`node_modules/zyncbase/docs/examples/quorum.md`) | `createActionDispatcher` on `room:*`, service-only writes, private ballot reads, `votes_version`-guarded reveal |
| Games, live maps, high-frequency simulations | [Annex](../examples/annex.md) (`node_modules/zyncbase/docs/examples/annex.md`) | Native `bytes` chunk tables, viewport subscriptions, async `returns: null` input actions, presence liveness |

## Related Documentation

- [Quickstart](../getting-started/quickstart.md): Zero to live queries, presence, and React 19 hooks in five minutes.
- [Type Generation](./type-generation.md): `zyncbase-generate`, `--check` CI drift gating, and React/Solid bindings.
- [Testing Applications](./testing.md): Real-server integration tests, authz matrices, and WebSocket fault injection.
- [Deploy to Fly.io](../operations/deploy-fly.md): Scaffold and deploy a single-container production app with `zyncbase deploy init --fly`.
- [CLI Reference](../reference/cli.md): `zyncbase init`, `zyncbase deploy init`, `zyncbase dev`, and `zyncbase migrate`.
