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
        Gate["uWebSockets Reactors (up to 4) · Auth (JWT/JWKS) · Schema & JSON Rules"]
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
> ZyncBase is pre-release and runs as a single-node service with no automatic failover. See [Deployment](./operations/deployment.md), [Backups and Restore](./operations/backups-and-restore.md), and [Monitoring and Upgrades](./operations/monitoring-and-upgrades.md) for operating guidance.

## Packages & Distribution

All four npm packages release at the exact same version. Install them with `--exact` and upgrade them together.

| Package / Artifact | Runtime | License | Purpose |
|---|---|---|---|
| `zyncbase` | Bun 1.3.13+ / Node 22+ | FSL-1.1-ALv2 | Server CLI launcher (`zyncbase`, `zyncbase dev`) and programmatic `zyncbase/dev` runtime; downloads and verifies the native binary on first run. |
| `@zyncbase/client` | Browser, Bun, Node | Apache-2.0 | Browser-safe TypeScript client, `zyncbase-generate` typegen CLI, React 19 hooks (`/react`), Solid bindings (`/solid`), and Yjs provider (`/yjs`, `/yjs/react`, `/yjs/solid`). |
| `@zyncbase/backend` | Bun / Node 22+ | Apache-2.0 | Server-only helpers: `mintToken`, `serviceAuth`, `createActionWorker`, `createActionWorkerPool`, `retryOnConflict`, HTTP origin helpers, and `/yjs` compactor. |
| `@zyncbase/testing` | Bun / Node 22+ (dev) | Apache-2.0 | Ephemeral test runtime (`createTestRuntime`), tracked clients, auth minting, live-query/presence waiters, and WebSocket fault injection. |
| `ghcr.io/mstdokumaci/zyncbase` | Linux containers (`>= 2` vCPUs) | FSL-1.1-ALv2 | Multi-arch distroless Docker image with non-root user and built-in `HEALTHCHECK`. |

## Start by Goal

| I want to… | Start here |
|---|---|
| Run my first live query & React app in 5 minutes | [Quickstart](./getting-started/quickstart.md) |
| Supervise server, workers, and codegen in local dev | [Local Development](./getting-started/local-development.md) |
| Generate strict TypeScript types & React and Solid bindings | [Type Generation](./guides/type-generation.md) |
| Set up JWTs, JWKS, `serviceAuth`, and multi-tenant rules | [Authentication & Multi-Tenancy](./guides/auth-and-multitenancy.md) |
| Build conflict-safe backend action workers | [Action Workers](./guides/action-workers.md) |
| Add collaborative Yjs editing & ProseMirror carets | [Yjs Collaboration](./guides/yjs-collaboration.md) |
| Write fast integration tests against a real server | [Testing Applications](./guides/testing.md) |
| Deploy, configure Litestream backups, and migrate schemas | [Going to Production](./getting-started/going-to-production.md) · [Deployment](./operations/deployment.md) |

## Full Documentation Index

### Getting Started

- [Quickstart](./getting-started/quickstart.md): Install ZyncBase, declare a schema, subscribe to live data, track presence, and wire React 19 hooks.
- [Local Development](./getting-started/local-development.md): Daily workflow with `zyncbase dev --watch --run`, automatic dev secrets, `zyncbase-generate --watch`, and `zyncbase/dev`.
- [Going to Production](./getting-started/going-to-production.md): Production readiness checklist: secrets, origins, authorization, CI checks, and edge rate limiting.

### Guides

- [Type Generation](./guides/type-generation.md): `zyncbase-generate`, `createAppClient`, row aliases, UI `enums`/`limits`, and `schemaVersion` checks.
- [Authentication & Multi-Tenancy](./guides/auth-and-multitenancy.md): External JWKS/JWT vs. `mintToken`, `tokenProvider`, `serviceAuth`, and `$namespace` isolation.
- [Action Workers](./guides/action-workers.md): `createActionWorker`, pools, guarded `store.batch`, `retryOnConflict`, and idempotency ledgers.
- [Yjs Collaboration](./guides/yjs-collaboration.md): `yjsStoreSchema`, `ZyncBaseYjsProvider`, `watchYjsDocument`, React `useYjsDocument`, Solid `createYjsDocument`, ProseMirror/Tiptap awareness, and `startYjsCompactor`.
- [Testing Applications](./guides/testing.md): Real-server integration tests with `@zyncbase/testing`.

### Operations

- [Deployment](./operations/deployment.md): Native binaries, distroless Docker, Compose with Litestream, TLS, and security notes.
- [Backups and Restore](./operations/backups-and-restore.md): `storage.synchronous`, online snapshots, cron/systemd scheduling, Litestream, and restore drills.
- [Monitoring and Upgrades](./operations/monitoring-and-upgrades.md): `/health`, `/stats`, `/metrics`, Prometheus alerts, and schema migration release/rollback runbooks.

### Reference

- [CLI Reference](./reference/cli.md) · [Server Configuration](./reference/configuration.md) · [Schema](./reference/schema.md) · [Authorization](./reference/authorization.md) · [Schema Migrations](./reference/migrations.md)
- [Connection Management](./reference/connection.md) · [Store API](./reference/store.md) · [Query Language](./reference/query-language.md) · [Presence API](./reference/presence.md) · [Actions API](./reference/actions.md)
- [React API](./reference/react.md) · [Solid API](./reference/solid.md) · [Backend & Dev API](./reference/backend.md) · [Testing API](./reference/testing.md) · [Error Handling](./reference/errors.md)
