---
title: ZyncBase Documentation
description: "The self-hosted backend for live, collaborative web apps. Typed live queries, presence, backend actions, and Yjs collaboration in one ~7 MB Zig server backed by SQLite WAL."
---

# ZyncBase Documentation

The self-hosted backend for live, collaborative web apps.

Build B2B workspaces, team tools, and human+AI live apps with live database queries, online presence, backend actions, and shared document editing, all running over one integer-routed MessagePack WebSocket on one ~7 MB Zig server and SQLite WAL. Self-host on a flat-fee VPS with no per-message, per-connection, or MAU fees; you operate the server and pay your hosting provider's infrastructure costs.

| Binary Size | Reference Burst Scale | Resource Footprint | Per-Message / MAU Platform Fee |
| :---: | :---: | :---: | :---: |
| `~7 MB` | `50,000` clients · 5 namespaces | `~1.3 GB` RAM · ~3 cores | `$0` |
| Zig + SQLite WAL + LibreSSL | 5.4–5.9M logical fanout msgs/s | Measured on a 12-CPU host | Self-hosted on your infrastructure |

Steady-state single-row commits settle in low single-digit milliseconds; burst throughput and sizing across 10k, 50k, and 100k concurrent clients are detailed in [Benchmarks & Sizing](./operations/benchmarks.md).

## Why ZyncBase

- **Fewer services to integrate and operate:** run typed live queries, presence, backend actions, and Yjs collaboration on one server instead of combining a database, realtime relay, presence service, CRDT server, and worker API.
- **One authorization model:** apply session, namespace, document, presence, and service-worker rules across store, actions, and collaboration.
- **Session security that holds after login:** verify OIDC tokens from Clerk, Auth0, or Keycloak against your configured keys, algorithm, issuer, and audience. Keys are fetched only from your configured JWKS URL. Live connections refresh after the server's expiry signal or disconnect once the grace window closes, changed projected claims close the connection with `SESSION_CLAIMS_CHANGED` (`4007`) so the client reconnects and re-authorizes, and service identities use separate non-spoofable keys.
- **Real-server validation:** test persistence, authorization, reconnects, and live queries locally and in CI without mocks, Docker, or a shared cloud environment. With the binary already available, a warm ephemeral runtime typically starts in under 500 ms, so each JSON or authorization change can be checked against the real server in the same iteration. Initial binary download or compilation is separate.
- **Less schema drift:** use strict JSON contracts, typed SQLite tables, generated TypeScript types, and checked migrations.
- **One collaboration data lifecycle:** keep Yjs updates, snapshots, and relational application rows in SQLite, including foreign-key cascade behavior.
- **Long-lived backend logic:** run privileged actions in outbound Bun/Node workers without exposing another public HTTP service.
- **A portable exit path:** keep application data in standard SQLite files and use Apache-licensed SDKs. The server is FSL source-available.
- **Agent-operable workflows:** configure, test, and verify through files, CLI commands, version-locked local documentation, and real-server tests instead of dashboard-only setup.

See the [feature map and operating boundaries](./reference/features.md) for the full capability set.

## What You Can Build

Two collaborative web apps and one 20 Hz engine stress test run together on one VM alongside static CDN assets:

| Example | Live Demo | What It Proves | Primitives | Walkthrough |
|---|---|---|---|---|
| Verso | [verso.zyncbase.dev](https://verso.zyncbase.dev) | Notion-style B2B workspace keeping LWW titles, nested `ON DELETE CASCADE` page trees, and chunked Yjs CRDT bodies on one SQLite row, with ProseMirror carets and replayable history | `Store` · `Yjs CRDT` · `Awareness` · `Compactor` · `Solid` | [Architecture](./examples/verso.md) |
| Quorum | [quorum.zyncbase.dev](https://quorum.zyncbase.dev) | Live team decision room with zero app HTTP server, on-demand `room:*` action dispatchers, private vote budgets, and a transactional compare-and-swap reveal | `Store` · `Presence` · `Action Dispatcher` · `React` | [Architecture](./examples/quorum.md) |
| Annex *(20 Hz Stress Test)* | [annex.zyncbase.dev](https://annex.zyncbase.dev) | An authoritative 20 Hz simulation over 661k pixels using the same Store (`bytes`), Actions, and Presence primitives | `Store (bytes)` · `Sync & Async Actions` · `Presence Liveness` | [Architecture](./examples/annex.md) |

## Four Primitives, One Connection

| Primitive | Replaces | Key Guarantee | Guide & Reference |
|---|---|---|---|
| Store | Postgres + pub/sub relay | Typed SQLite `STRICT` tables, server-filtered live queries (`PredicateTrie`), conditional `if` writes, atomic increments, 500-op batches, optimistic UI | [Store API](./reference/store.md) · [Query Language](./reference/query-language.md) |
| Presence | Hosted presence vendor | Schema-validated user & shared room state in RAM, ~60fps client throttling, zero SQLite writes, auto-cleanup on disconnect | [Presence API](./reference/presence.md) |
| Actions | Custom REST API / worker queues | 12-byte schema-typed sync RPCs & async streams to outbound backend workers (`@zyncbase/backend`) with `room:*` dispatchers and `retryOnConflict` | [Action Workers](./guides/action-workers.md) · [Actions API](./reference/actions.md) |
| Yjs CRDT | Hocuspocus / hosted CRDT server | Chunked snapshots & append-only updates in `ON DELETE CASCADE` SQLite tables, ProseMirror cursor bridge, background CAS compactor | [Yjs Collaboration](./guides/yjs-collaboration.md) |

## Architecture & Typed SQLite Storage

```mermaid
flowchart TD
    Clients["Browser & App Clients (@zyncbase/client · React · Solid · Yjs)"]
    Workers["Your Backend Workers (@zyncbase/backend · Actions · Yjs Compactor)"]
    Wire["MessagePack Binary WebSocket (1 connection · JWT / service auth)"]

    subgraph Server["ZyncBase Server (~7 MB Zig)"]
        Gate["uWebSockets Reactors (up to 4) · Auth (Google/JWT/JWKS) · Schema & JSON Rules"]
        Store["Store (1 Writer + N Readers · PredicateTrie Fanout)"]
        Presence["Presence Worker (In-Memory · ~60fps · User & Shared)"]
        Actions["Actions Router (In-Memory · Sync RPC & Async Streams)"]
        SQL["SQLite WAL (STRICT tables · Online backup · Litestream)"]
    end

    Clients --> Wire
    Workers --> Wire
    Wire --> Gate
    Gate --> Store
    Gate --> Presence
    Gate --> Actions
    Store --> SQL
```

Collections declared in `schema.json` compile directly to typed SQLite `STRICT` tables with 16-byte binary `BLOB` IDs, managed indexes, and native foreign-key actions (`cascade`, `restrict`, `set_null`), evolved transactionally at startup via [Schema Migrations](./reference/migrations.md).

## Built for AI-Assisted Development

ZyncBase gives coding agents (Claude Code, Cursor, Codex, Copilot, Antigravity) deterministic contracts and a real server to verify against:

```sh
bunx zyncbase init my-app --react   # or --solid
```

| Capability | How it works |
|---|---|
| Version-locked `AGENTS.md` & offline docs | `zyncbase init` generates `AGENTS.md` pointing straight to `node_modules/zyncbase/docs/`, bundled with the exact installed version. |
| LLM-native web docs | `https://docs.zyncbase.dev/llms.txt` summarizes architecture, decision criteria, and every doc URL, and every page serves a verbatim `.md` mirror. |
| Strict contracts & compile-time checks | Three strict JSON files (`zyncbase-config.json`, `schema.json`, `authorization.json`), fail-closed rules, `zyncbase-generate --check`, and `zyncbase migrate check`. |
| Mock-free real-server tests | `@zyncbase/testing` boots the real server on an isolated port with an ephemeral database. With the binary already available, warm runtimes typically start in under 500 ms; initial binary download or compilation is separate. |

See the [AI-Assisted Development Guide](./guides/ai-assisted-development.md) for `AGENTS.md` / `CLAUDE.md` snippets, the four-command verification loop, and reference architecture prompts.

## Packages & Distribution

All four npm packages release at the exact same version. Install them with `--exact` and upgrade them together.

| Package / Artifact | Runtime | License | Purpose |
|---|---|---|---|
| `zyncbase` | Bun 1.3.13+ / Node 22+ | FSL-1.1-ALv2 | Server CLI launcher (`zyncbase`, `zyncbase dev`, `zyncbase deploy`) and programmatic `zyncbase/dev` runtime; downloads and verifies the native binary on first run. |
| `@zyncbase/client` | Browser, Bun, Node | Apache-2.0 | Browser-safe TypeScript client, built-in Google Login (`createGoogleAuth`), `zyncbase-generate` typegen CLI, React hooks (`/react`), Solid bindings (`/solid`), and Yjs provider (`/yjs`, `/yjs/react`, `/yjs/solid`). |
| `@zyncbase/backend` | Bun / Node 22+ | Apache-2.0 | Server-only helpers: `mintToken`, `serviceAuth`, `createActionWorker`, `createActionDispatcher`, `retryOnConflict`, HTTP origin helpers, and `/yjs` compactor. |
| `@zyncbase/testing` | Bun / Node 22+ (dev) | Apache-2.0 | Ephemeral test runtime (`createTestRuntime`), tracked clients, auth minting, live-query/presence waiters, and WebSocket fault injection. |
| `ghcr.io/mstdokumaci/zyncbase` | Linux containers (`>= 2` vCPUs) | FSL-1.1-ALv2 | Multi-arch distroless Docker image with non-root user and built-in `HEALTHCHECK`. |

## Start by Goal

| Goal | Guide |
|---|---|
| Run my first live query & React app in 5 minutes | [Quickstart](./getting-started/quickstart.md) |
| Build with an AI coding agent (Claude Code, Cursor, Codex…) | [AI-Assisted Development](./guides/ai-assisted-development.md) |
| Supervise server, workers, and codegen in local dev | [Local Development](./getting-started/local-development.md) |
| Generate strict TypeScript types & React and Solid bindings | [Type Generation](./guides/type-generation.md) |
| Add Google Login, JWTs/JWKS, `serviceAuth`, and multi-tenant rules | [Authentication & Multi-Tenancy](./guides/auth-and-multitenancy.md) |
| Build conflict-safe backend action workers & `room:*` dispatchers | [Action Workers](./guides/action-workers.md) |
| Add collaborative Yjs editing & ProseMirror carets | [Yjs Collaboration](./guides/yjs-collaboration.md) |
| Write fast integration tests against a real server | [Testing Applications](./guides/testing.md) |
| Explore production architectures & live demos | [Verso](./examples/verso.md) · [Quorum](./examples/quorum.md) · [Annex](./examples/annex.md) |
| Check single-node capacity, latency & sizing | [Benchmarks & Sizing](./operations/benchmarks.md) |
| Deploy, configure Litestream replication, and migrate schemas | [Going to Production](./getting-started/going-to-production.md) · [Deploy to Fly.io](./operations/deploy-fly.md) · [Deployment](./operations/deployment.md) |

## Frequently Asked Questions

### What is ZyncBase?

ZyncBase is a self-hosted collaborative and realtime backend shipped as one ~7 MB Zig server backed by SQLite WAL. It unifies server-filtered live queries (`Store`), 60fps ephemeral `Presence`, typed backend `Action` workers, and persisted `Yjs` CRDT collaboration over one MessagePack WebSocket, configured through declarative JSON schemas and fail-closed authorization rules.

### Does ZyncBase store JSON blobs or typed SQLite columns?

ZyncBase compiles every `schema.json` collection into a typed SQLite `STRICT` table with 16-byte `BLOB` primary keys, managed unique and field indexes, and native `FOREIGN KEY ... ON DELETE CASCADE` (or `RESTRICT` / `SET NULL`) constraints. Structural changes and developer-owned SQL data transformations run transactionally at server startup or via `zyncbase migrate apply`, with a pre-migration `VACUUM INTO` safety snapshot written by default when a pending developer migration runs (see [Schema Migrations](./reference/migrations.md)).

### How does ZyncBase differ from Convex, Liveblocks, Hocuspocus, or Firebase?

Instead of combining a hosted reactive database (Convex/Firebase) with separate presence and CRDT services (Liveblocks/Hocuspocus) billed per message or MAU, ZyncBase runs all four primitives in one self-hosted binary against one SQLite file with no per-message, per-connection, or MAU platform fees, letting relational metadata and Yjs CRDT chunks share the same foreign-key cascade lifecycle. Operators pay their hosting provider's infrastructure costs and run the server themselves.

### Which frameworks, languages, and platforms are supported?

The TypeScript SDK (`@zyncbase/client`) runs in browsers, Bun, and Node 22+, with React (`/react`), Solid (`/solid`), and Yjs (`/yjs`, `/yjs/react`, `/yjs/solid`) bindings. Backend workers (`@zyncbase/backend`) run on Bun or Node 22+. Native server binaries are published for Linux (`x86_64`, `arm64`) and macOS (`arm64`, `x64`), and Windows runs the server via WSL 2 or Docker (see [Deployment](./operations/deployment.md)).

### How does ZyncBase scale and handle backups?

ZyncBase scales vertically on a single node, benchmarked at 50,000 concurrent clients in ~1.3 GB RAM on ~3 cores sustaining 5.4–5.9M fanout messages/sec (see [Benchmarks & Sizing](./operations/benchmarks.md)), and supports online `VACUUM INTO` snapshots plus continuous Litestream WAL replication to S3-compatible storage (see [Backups and Restore](./operations/backups-and-restore.md)).

### What license does ZyncBase use?

The server (`zyncbase` binary, CLI launcher, and Docker image) is licensed under FSL-1.1-ALv2: free to use, modify, and self-host for commercial SaaS, client work, and internal apps. The only restriction is reselling ZyncBase itself as a competing managed database or backend service, and every release converts automatically to Apache-2.0 two years after publication. All client, backend, and testing SDKs (`@zyncbase/*`) are licensed under Apache-2.0 from day one.

## Full Documentation Index

### Getting Started

- [Quickstart](./getting-started/quickstart.md): Install ZyncBase, declare a schema, subscribe to live data, track presence, and wire React hooks.
- [Local Development](./getting-started/local-development.md): Daily workflow with `zyncbase dev --watch --run`, automatic dev secrets, `zyncbase-generate --watch`, and `zyncbase/dev`.
- [Going to Production](./getting-started/going-to-production.md): Production readiness checklist: secrets, origins, authorization, CI checks, and edge rate limiting.

### Examples

- [Verso: Collaborative Workspace](./examples/verso.md): LWW metadata + Yjs CRDT bodies, ProseMirror awareness carets, cascade deletes, and replayable history ([live](https://verso.zyncbase.dev)).
- [Quorum: Live Decision Room](./examples/quorum.md): Zero-HTTP-server React app with `room:*` action dispatchers, private ballots, and a transactional reveal ([live](https://quorum.zyncbase.dev)).
- [Annex: Multiplayer Territory Game](./examples/annex.md): Authoritative 20 Hz simulation with binary `bytes` chunks, viewport subscriptions, and async input actions ([live](https://annex.zyncbase.dev)).

### Guides

- [AI-Assisted Development](./guides/ai-assisted-development.md): Version-locked `AGENTS.md`, `node_modules/zyncbase/docs/`, `llms.txt`, strict typegen, and real-server agent verification loops.
- [Type Generation](./guides/type-generation.md): `zyncbase-generate`, `createAppClient`, row aliases, UI `enums`/`limits`, and `schemaVersion` checks.
- [Authentication & Multi-Tenancy](./guides/auth-and-multitenancy.md): Built-in Google Login (`createGoogleAuth`), external JWKS/JWT vs. `mintToken`, `tokenProvider`, `serviceAuth`, and `$namespace` isolation.
- [Action Workers](./guides/action-workers.md): `createActionWorker`, pools, `createActionDispatcher`, guarded `store.batch`, `retryOnConflict`, and idempotency ledgers.
- [Yjs Collaboration](./guides/yjs-collaboration.md): `yjsStoreSchema`, `ZyncBaseYjsProvider`, `watchYjsDocument`, React `useYjsDocument`, Solid `createYjsDocument`, ProseMirror/Tiptap awareness, and `startYjsCompactor`.
- [Testing Applications](./guides/testing.md): Real-server integration tests with `@zyncbase/testing`.

### Operations

- [Deploy to Fly.io](./operations/deploy-fly.md): One-command single-container Fly.io scaffolding (`nginx-light`, ZyncBase, optional action worker, optional Litestream, and CDN offloading).
- [Deployment](./operations/deployment.md): Native binaries, distroless Docker, Compose with Litestream, TLS, and security notes.
- [Backups and Restore](./operations/backups-and-restore.md): `storage.synchronous`, online snapshots, cron/systemd scheduling, Litestream, and restore drills.
- [Monitoring and Upgrades](./operations/monitoring-and-upgrades.md): `/health`, `/stats`, `/metrics`, Prometheus alerts, and schema migration release/rollback runbooks.
- [Benchmarks & Sizing](./operations/benchmarks.md): Single-node 10k, 50k, and 100k-client fanout, latency, memory footprint, and sizing guidance.

### Reference

- [Feature Map & Limits](./reference/features.md) · [CLI Reference](./reference/cli.md) · [Server Configuration](./reference/configuration.md) · [Schema](./reference/schema.md) · [Authorization](./reference/authorization.md) · [Schema Migrations](./reference/migrations.md)
- [Connection Management](./reference/connection.md) · [Store API](./reference/store.md) · [Query Language](./reference/query-language.md) · [Presence API](./reference/presence.md) · [Actions API](./reference/actions.md)
- [React API](./reference/react.md) · [Solid API](./reference/solid.md) · [Backend & Dev API](./reference/backend.md) · [Testing API](./reference/testing.md) · [Error Handling](./reference/errors.md)
