---
title: ZyncBase Documentation
description: One ~7 MB Zig server and one SQLite database for server-filtered queries, presence, actions, and Yjs collaboration over one WebSocket.
---

# ZyncBase Documentation

**One ~7 MB Zig server. One SQLite database. Realtime apps you can self-host.**

ZyncBase brings server-filtered live queries, 60fps presence, typed backend action workers, and Yjs collaboration together in one Zig server. Its TypeScript SDK connects over one MessagePack WebSocket, with no per-message billing. Define your schema and authorization rules in JSON.

| Binary Size | Burst Scale | Resource Footprint | Per-message Fee |
| :---: | :---: | :---: | :---: |
| **`~7 MB`** | **`50,000` clients** | **`~1.3 GB` RAM · ~3 cores** | **`$0`** |
| Single Zig binary + SQLite WAL | Single-node run across five namespaces | Reference run on a 12-logical-CPU host | Self-hosted; infrastructure costs apply |

Measured on 10k, 50k, and 100k concurrent clients — see [Benchmarks & Sizing](./operations/benchmarks.md) for latency, memory, and reproduction steps.

## What You Can Build

ZyncBase powers full realtime applications. All three live demos below run on one VM alongside static CDN assets:

| Example | Live Demo | What It Proves | Primitives Used | Walkthrough |
|---|---|---|---|---|
| **Verso** | [verso.zyncbase.dev](https://verso.zyncbase.dev) | Notion-style collaborative workspace with nested pages, LWW titles + Yjs CRDT bodies on one row, live carets, cascade deletes, and replayable history | `Store` · `Yjs CRDT` · `Awareness` · `Compactor` · `Solid 2` | [Architecture](./examples/verso.md) |
| **Quorum** | [quorum.zyncbase.dev](https://quorum.zyncbase.dev) | Live decision room with **no app HTTP server**, on-demand `room:*` action dispatchers, private vote budgets, and a transactional reveal | `Store` · `Presence` · `Action Dispatcher` · `React 19` | [Architecture](./examples/quorum.md) |
| **Annex** | [annex.zyncbase.dev](https://annex.zyncbase.dev) | Authoritative 20 Hz multiplayer territory game with packed binary `bytes` chunks, viewport subscriptions, and fire-and-forget async input | `Store (bytes)` · `Sync & Async Actions` · `Presence Liveness` | [Architecture](./examples/annex.md) |

## Built for AI-Assisted Development

ZyncBase is designed so coding agents (Claude Code, Cursor, Codex, Copilot, Antigravity) stay accurate on the first pass instead of hallucinating APIs or fighting multi-service glue:

```sh
bunx zyncbase init my-app --react   # or --solid
```

| Advantage | How it works |
|---|---|
| **Version-locked `AGENTS.md` & local docs** | `zyncbase init` generates `AGENTS.md` pointing straight to `node_modules/zyncbase/docs/`, bundled with the exact installed version. |
| **LLM-native web docs** | `https://docs.zyncbase.dev/llms.txt` indexes every page, and every docs URL exposes a verbatim `.md` mirror. |
| **Strict contracts & compile-time checks** | Three strict JSON files (`zyncbase-config.json`, `schema.json`, `authorization.json`), fail-closed rules, `zyncbase-generate --check`, and `zyncbase migrate check`. |
| **Mock-free real-server tests** | `@zyncbase/testing` boots a real ephemeral binary inside `bun test` so agents verify permissions, actions, and reconnects without Docker or mocks. |

See the [AI-Assisted Development Guide](./guides/ai-assisted-development.md) for existing-repo `AGENTS.md` / `CLAUDE.md` snippets, the verification loop, and reference architecture prompts.

## Four Primitives, One Connection

| Primitive | Replaces | Key Guarantee | Guide & Reference |
|---|---|---|---|
| **Store** | Database + pub/sub fanout | Server-filtered live queries, conditional `if` writes, atomic increments, 500-op batches, optimistic UI | [Store API](./reference/store.md) · [Query Language](./reference/query-language.md) |
| **Presence** | Dedicated presence service | Schema-validated user & shared state, ~60fps client throttling, auto-cleanup on disconnect | [Presence API](./reference/presence.md) |
| **Actions** | Custom RPC / worker queues | Schema-typed sync RPCs & async streams to trusted backend workers with `retryOnConflict` | [Action Workers](./guides/action-workers.md) · [Actions API](./reference/actions.md) |
| **Yjs CRDT** | Hosted CRDT server | Chunked snapshots & incremental updates in SQLite, awareness cursor bridge, background compactor | [Yjs Collaboration](./guides/yjs-collaboration.md) |

## Architecture

```mermaid
flowchart TD
    Clients["Browser & App Clients (@zyncbase/client · React 19 · Solid · Yjs)"]
    Workers["Your Backend Workers (@zyncbase/backend · Actions · Yjs Compactor)"]
    Wire["MessagePack Binary WebSocket (1 connection · JWT / service auth)"]

    subgraph Server["ZyncBase Server (~7 MB Zig Binary)"]
        Gate["uWebSockets Reactors (up to 4) · Auth (Google/JWT/JWKS) · Schema & JSON Rules"]
        Store["Store (1 Writer + N Readers · Sharded Fanout)"]
        Presence["Presence Worker (In-Memory · ~60fps · User & Shared)"]
        Actions["Actions Router (In-Memory · Sync RPC & Async Streams)"]
        SQL["SQLite WAL (zyncbase.db · Online backup · Litestream)"]
    end

    Clients --> Wire
    Workers --> Wire
    Wire --> Gate
    Gate --> Store
    Gate --> Presence
    Gate --> Actions
    Store --> SQL
```

## Deployment model

> [!NOTE]
> ZyncBase is pre-release and runs as a single-node service with no automatic failover. See [Deploy to Fly.io](./operations/deploy-fly.md), [Deployment](./operations/deployment.md), [Backups and Restore](./operations/backups-and-restore.md), and [Monitoring and Upgrades](./operations/monitoring-and-upgrades.md) for operating guidance.

## Packages & Distribution

All four npm packages release at the exact same version. Install them with `--exact` and upgrade them together.

| Package / Artifact | Runtime | License | Purpose |
|---|---|---|---|
| `zyncbase` | Bun 1.3.13+ / Node 22+ | FSL-1.1-ALv2 | Server CLI launcher (`zyncbase`, `zyncbase dev`, `zyncbase deploy`) and programmatic `zyncbase/dev` runtime; downloads and verifies the native binary on first run. |
| `@zyncbase/client` | Browser, Bun, Node | Apache-2.0 | Browser-safe TypeScript client, built-in Google Login (`createGoogleAuth`), `zyncbase-generate` typegen CLI, React 19 hooks (`/react`), Solid bindings (`/solid`), and Yjs provider (`/yjs`, `/yjs/react`, `/yjs/solid`). |
| `@zyncbase/backend` | Bun / Node 22+ | Apache-2.0 | Server-only helpers: `mintToken`, `serviceAuth`, `createActionWorker`, `createActionDispatcher`, `retryOnConflict`, HTTP origin helpers, and `/yjs` compactor. |
| `@zyncbase/testing` | Bun / Node 22+ (dev) | Apache-2.0 | Ephemeral test runtime (`createTestRuntime`), tracked clients, auth minting, live-query/presence waiters, and WebSocket fault injection. |
| `ghcr.io/mstdokumaci/zyncbase` | Linux containers (`>= 2` vCPUs) | FSL-1.1-ALv2 | Multi-arch distroless Docker image with non-root user and built-in `HEALTHCHECK`. |

## Start by Goal

| I want to… | Start here |
|---|---|
| Run my first live query & React app in 5 minutes | [Quickstart](./getting-started/quickstart.md) |
| Build with an AI coding agent (Claude Code, Cursor, Codex…) | [AI-Assisted Development](./guides/ai-assisted-development.md) |
| Supervise server, workers, and codegen in local dev | [Local Development](./getting-started/local-development.md) |
| Generate strict TypeScript types & React and Solid bindings | [Type Generation](./guides/type-generation.md) |
| Add built-in Google Login, JWTs/JWKS, `serviceAuth`, and multi-tenant rules | [Authentication & Multi-Tenancy](./guides/auth-and-multitenancy.md) |
| Build conflict-safe backend action workers | [Action Workers](./guides/action-workers.md) |
| Add collaborative Yjs editing & ProseMirror carets | [Yjs Collaboration](./guides/yjs-collaboration.md) |
| Write fast integration tests against a real server | [Testing Applications](./guides/testing.md) |
| Explore real-world architectures & live demos | [Verso](./examples/verso.md) · [Quorum](./examples/quorum.md) · [Annex](./examples/annex.md) |
| Check single-node capacity, latency & sizing | [Benchmarks & Sizing](./operations/benchmarks.md) |
| Deploy, configure Litestream backups, and migrate schemas | [Going to Production](./getting-started/going-to-production.md) · [Deploy to Fly.io](./operations/deploy-fly.md) · [Deployment](./operations/deployment.md) |

## Frequently Asked Questions

### What is ZyncBase?

ZyncBase is a self-hosted realtime database server shipped as a single ~7 MB Zig binary backed by one SQLite WAL file. It provides server-filtered live queries (`Store`), 60fps ephemeral `Presence`, typed backend `Action` workers, and `Yjs` CRDT collaboration over one MessagePack WebSocket, with declarative JSON schemas and fail-closed authorization rules.

### How does ZyncBase differ from hosted realtime platforms like Convex, Liveblocks, or Firebase?

ZyncBase runs as a single self-hosted binary with SQLite WAL, `$0` per-message or MAU billing (only your own infrastructure costs apply), and all four realtime primitives (`Store`, `Presence`, `Actions`, and `Yjs`) over one WebSocket connection instead of separate hosted services.

### Which frameworks, languages, and platforms are supported?

The TypeScript SDK (`@zyncbase/client`) runs in browsers, Bun, and Node 22+, with first-class React 19 (`/react`), Solid 2 (`/solid`), and Yjs (`/yjs`, `/yjs/react`, `/yjs/solid`) bindings. Backend workers (`@zyncbase/backend`) run on Bun or Node 22+. Native server binaries are published for Linux (`x86_64`, `arm64`) and macOS (`arm64`, `x64`), and Windows runs the server via WSL 2 or Docker (see [Deployment](./operations/deployment.md)).

### How does ZyncBase scale and handle backups?

ZyncBase uses a single-node architecture benchmarked at 10k, 50k, and 100k concurrent clients (50,000 clients in ~1.3 GB RAM on ~3 cores; see [Benchmarks & Sizing](./operations/benchmarks.md)). It supports online SQLite WAL snapshots and Litestream replication (see [Backups and Restore](./operations/backups-and-restore.md)), and does not provide automatic multi-node failover.

### What license does ZyncBase use?

The server (`zyncbase` binary and Docker image) is licensed under FSL-1.1-ALv2, and all client, backend, and testing SDKs (`@zyncbase/*`) are licensed under Apache-2.0.

## Full Documentation Index

### Getting Started

- [Quickstart](./getting-started/quickstart.md): Install ZyncBase, declare a schema, subscribe to live data, track presence, and wire React 19 hooks.
- [Local Development](./getting-started/local-development.md): Daily workflow with `zyncbase dev --watch --run`, automatic dev secrets, `zyncbase-generate --watch`, and `zyncbase/dev`.
- [Going to Production](./getting-started/going-to-production.md): Production readiness checklist: secrets, origins, authorization, CI checks, and edge rate limiting.

### Examples

- [Verso: Collaborative Workspace](./examples/verso.md): LWW metadata + Yjs CRDT bodies, ProseMirror awareness carets, cascade deletes, and replayable history in Solid 2 ([live](https://verso.zyncbase.dev)).
- [Quorum: Live Decision Room](./examples/quorum.md): Zero-HTTP-server React 19 app with `room:*` action dispatchers, private ballots, and a transactional reveal ([live](https://quorum.zyncbase.dev)).
- [Annex: Multiplayer Territory Game](./examples/annex.md): Authoritative 20 Hz simulation with binary `bytes` chunks, viewport subscriptions, and async input actions ([live](https://annex.zyncbase.dev)).

### Guides

- [AI-Assisted Development](./guides/ai-assisted-development.md): Version-locked `AGENTS.md`, `node_modules/zyncbase/docs/`, `llms.txt`, strict typegen, and real-server agent verification loops.
- [Type Generation](./guides/type-generation.md): `zyncbase-generate`, `createAppClient`, row aliases, UI `enums`/`limits`, and `schemaVersion` checks.
- [Authentication & Multi-Tenancy](./guides/auth-and-multitenancy.md): Built-in Google Login (`createGoogleAuth`), external JWKS/JWT vs. `mintToken`, `tokenProvider`, `serviceAuth`, and `$namespace` isolation.
- [Action Workers](./guides/action-workers.md): `createActionWorker`, pools, guarded `store.batch`, `retryOnConflict`, and idempotency ledgers.
- [Yjs Collaboration](./guides/yjs-collaboration.md): `yjsStoreSchema`, `ZyncBaseYjsProvider`, `watchYjsDocument`, React `useYjsDocument`, Solid `createYjsDocument`, ProseMirror/Tiptap awareness, and `startYjsCompactor`.
- [Testing Applications](./guides/testing.md): Real-server integration tests with `@zyncbase/testing`.

### Operations

- [Deploy to Fly.io](./operations/deploy-fly.md): One-command single-container Fly.io scaffolding (`nginx-light`, ZyncBase, optional action worker, optional Litestream, and CDN offloading).
- [Deployment](./operations/deployment.md): Native binaries, distroless Docker, Compose with Litestream, TLS, and security notes.
- [Backups and Restore](./operations/backups-and-restore.md): `storage.synchronous`, online snapshots, cron/systemd scheduling, Litestream, and restore drills.
- [Monitoring and Upgrades](./operations/monitoring-and-upgrades.md): `/health`, `/stats`, `/metrics`, Prometheus alerts, and schema migration release/rollback runbooks.
- [Benchmarks & Sizing](./operations/benchmarks.md): Single-node 10k, 50k, and 100k-client fanout, latency, memory footprint, and sizing guidance.

### Reference

- [CLI Reference](./reference/cli.md) · [Server Configuration](./reference/configuration.md) · [Schema](./reference/schema.md) · [Authorization](./reference/authorization.md) · [Schema Migrations](./reference/migrations.md)
- [Connection Management](./reference/connection.md) · [Store API](./reference/store.md) · [Query Language](./reference/query-language.md) · [Presence API](./reference/presence.md) · [Actions API](./reference/actions.md)
- [React API](./reference/react.md) · [Solid API](./reference/solid.md) · [Backend & Dev API](./reference/backend.md) · [Testing API](./reference/testing.md) · [Error Handling](./reference/errors.md)
