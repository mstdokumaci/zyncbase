---
title: ZyncBase Documentation
description: One binary, one SQLite file, and every realtime primitive your app needs — overview, packages, guides, operations, and references.
---

# ZyncBase Documentation

**One binary. One SQLite file. Every realtime primitive your app needs.**

ZyncBase replaces a separate database, WebSocket relay, presence service, and CRDT server with a single self-hosted process backed by SQLite WAL. Declare your schema and authorization rules in JSON, and get filtered live queries, presence, schema-validated server actions, and Yjs collaboration over one MessagePack WebSocket connection.

> [!NOTE]
> **Status:** pre-release — single-node, no automatic failover. The core primitives are tested across unit, E2E, stress, crash-recovery, and sanitizer suites while the API stabilizes. Validate against your workload before production use.

## Architecture

```text
┌──────────────────────────────────────────────────────────┐
│  TypeScript SDK          React Hooks       Yjs Provider  │
│  store · presence · actions · subscribe · listen         │
└──────────────────────────┬───────────────────────────────┘
                           │ MessagePack over WebSocket
┌──────────────────────────▼───────────────────────────────┐
│  ZyncBase Server (Zig)                                   │
│  ┌────────────┐ ┌──────────────┐ ┌────────────────────┐  │
│  │ uWebSockets│ │ Subscription │ │ Auth / Authz       │  │
│  │ reactors   │ │ engine       │ │ (JWT + JSON rules) │  │
│  └────────────┘ └──────────────┘ └────────────────────┘  │
│  ┌────────────────────────────────────────────────────┐  │
│  │ SQLite WAL — single-writer, concurrent readers     │  │
│  └────────────────────────────────────────────────────┘  │
└──────────────────────────────────────────────────────────┘
```

## Packages & Distribution

All four npm packages are released at the exact same version. Install them with `--exact` and upgrade them together.

| Package / Artifact | Runtime | License | Purpose |
|---|---|---|---|
| `zyncbase` | Bun 1.3.13+ / Node 22+ | FSL-1.1-ALv2 | Server CLI launcher (`zyncbase`, `zyncbase dev`) and programmatic `zyncbase/dev` runtime; downloads and verifies the native binary on first run. |
| `@zyncbase/client` | Browser, Bun, Node | Apache-2.0 | Browser-safe TypeScript client, `zyncbase-generate` typegen CLI, React 19 hooks (`/react`), and Yjs provider (`/yjs`, `/yjs/react`). |
| `@zyncbase/backend` | Bun / Node 22+ | Apache-2.0 | Server-only helpers: `mintToken`, `serviceAuth`, `createActionWorker`, `createActionWorkerPool`, `retryOnConflict`, HTTP origin helpers, and `/yjs` compactor. |
| `@zyncbase/testing` | Bun / Node 22+ (dev) | Apache-2.0 | Ephemeral test runtime (`createTestRuntime`), tracked clients, auth minting, live-query/presence waiters, and WebSocket fault injection. |
| `ghcr.io/mstdokumaci/zyncbase` | Linux containers (`>= 2` vCPUs) | FSL-1.1-ALv2 | Multi-arch distroless Docker image with non-root user and built-in `HEALTHCHECK`. |

## When to Use ZyncBase

**Good fit**

- Internal tools, multiplayer games, live decision rooms, collaborative editors, and presence-heavy apps.
- Self-hosted SaaS, community apps, and on-prem deployments where data ownership and predictable cost matter.
- Workloads up to roughly 50k concurrent clients per single node.

**Use a managed service instead when you need**

- Global multi-region replication or automatic failover.
- Zero-ops with no server to maintain.
- Offline-first local synchronization.

## Navigate the Docs

### Getting Started

Follow the end-to-end development path from first run to production:

- [Quickstart](./getting-started/quickstart.md) — Install ZyncBase, declare a schema, subscribe to live data, track presence, and wire React 19 hooks.
- [Local Development](./getting-started/local-development.md) — Daily workflow with `zyncbase dev --watch --run`, automatic dev secrets, `zyncbase-generate --watch`, and `zyncbase/dev`.
- [Going to Production](./getting-started/going-to-production.md) — Production readiness checklist: secrets, origins, authorization, CI checks, and edge rate limiting.

### Guides

- [Type Generation](./guides/type-generation.md) — `zyncbase-generate`, `createAppClient`, row aliases, UI `enums`/`limits`, and `schemaVersion` checks.
- [Authentication & Multi-Tenancy](./guides/auth-and-multitenancy.md) — External JWKS/JWT vs. `mintToken`, `tokenProvider`, `serviceAuth`, and `$namespace` isolation.
- [Action Workers](./guides/action-workers.md) — `createActionWorker`, pools, guarded `store.batch`, `retryOnConflict`, and idempotency ledgers.
- [Yjs Collaboration](./guides/yjs-collaboration.md) — `yjsStoreSchema`, `ZyncBaseYjsProvider`, React `useYjsDocument`, ProseMirror/Tiptap awareness, and `startYjsCompactor`.
- [Testing Applications](./guides/testing.md) — Real-server integration tests with `@zyncbase/testing`.

### Operations

- [Deployment](./operations/deployment.md) — Native binaries, distroless Docker, Compose with Litestream, TLS, and security notes.
- [Backups and Restore](./operations/backups-and-restore.md) — `storage.synchronous`, online snapshots, cron/systemd scheduling, Litestream, and restore drills.
- [Monitoring and Upgrades](./operations/monitoring-and-upgrades.md) — `/health`, `/stats`, `/metrics`, Prometheus alerts, and schema migration release/rollback runbooks.

### Reference

- [CLI Reference](./reference/cli.md) · [Server Configuration](./reference/configuration.md) · [Schema](./reference/schema.md) · [Authorization](./reference/authorization.md) · [Schema Migrations](./reference/migrations.md)
- [Connection Management](./reference/connection.md) · [Store API](./reference/store.md) · [Query Language](./reference/query-language.md) · [Presence API](./reference/presence.md) · [Actions API](./reference/actions.md)
- [React API](./reference/react.md) · [Backend & Dev API](./reference/backend.md) · [Testing API](./reference/testing.md) · [Error Handling](./reference/errors.md)
