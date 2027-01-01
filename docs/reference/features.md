---
title: Feature Map & Limits
description: "Complete inventory of ZyncBase data, collaboration, authentication, tooling, SDK, deployment, and operations capabilities, plus architectural limits."
---

# Feature Map & Limits

Use this page to evaluate the whole product surface. ZyncBase combines durable live data, ephemeral collaboration, backend execution, and Yjs document sync in one self-hosted server backed by SQLite WAL.

## Data and Live Queries

- Typed SQLite `STRICT` tables with 16-byte binary document IDs, managed indexes, native foreign keys (`cascade`, `restrict`, `set_null`), namespace-scoped uniqueness, typed arrays, and binary fields.
- Document and field CRUD, partial upserts, deep object merges, generated UUIDv7 IDs, custom short IDs, and global or namespace-scoped collections.
- Filtered queries with boolean composition, deterministic sorting, cursor pagination, and live subscription windows that can load older pages.
- Optimistic pending overlays and rollback, conditional compare-and-set writes, bounded integer increments, and atomic batches of up to 500 operations.
- Server-filtered subscription deltas with commit-before-ack ordering, bounded query/response sizes, and MessagePack messages over one WebSocket.

## Presence and Collaboration

- Schema-validated per-user and shared namespace presence held in RAM, with client-side throttling and automatic disconnect cleanup.
- Yjs providers with chunked updates and snapshots, awareness bridging, ProseMirror/Tiptap carets, configurable collection names, and background compare-and-swap compaction.
- React and Solid bindings for store queries, presence, actions, sync status, and Yjs documents.

## Authentication, Authorization, and Backend Logic

- OIDC login for external identity providers such as Clerk, Auth0, and Keycloak via JWT/JWKS with pinned `algorithm`, `issuer`, and `audience`; JWKS keys are cached from the configured `jwksUrl` and refreshed on rotation.
- Built-in Google Login, anonymous authentication, and service tokens with separate secrets and non-spoofable `$session.isService` / `$session.isAnonymous` flags; short-lived WebSocket tickets, live-session token refresh with enforced expiry, and projected session claims.
- Fail-closed JSON authorization for namespaces, store reads and writes, presence, and actions.
- Schema-typed synchronous RPCs and asynchronous streams to outbound Bun/Node workers, including exact registrations and `room:*` pattern dispatchers.
- Conflict retry and idempotency helpers for guarded backend mutations.

## Schema, Tooling, and Verification

- Strict server, schema, and authorization configuration with unknown-property rejection.
- Generated TypeScript types, row aliases, enums, limits, and React/Solid bindings with `zyncbase-generate --check` drift gates.
- Structural migrations, developer-owned SQL data migrations, transactional application, and pre-migration `VACUUM INTO` safety snapshots.
- `zyncbase init`, `zyncbase dev`, `zyncbase migrate`, `zyncbase deploy init --fly`, and `zyncbase-generate`.
- Ephemeral real-server tests with isolated ports and data directories, user/service auth helpers, query and presence waiters, and WebSocket fault injection.
- Version-locked documentation in `node_modules`, generated `AGENTS.md`, `llms.txt`, and raw Markdown documentation mirrors.

## Operations and Deployment

- Native Linux and macOS binaries, plus a multi-architecture distroless Docker image. Windows runs through WSL 2 or Docker.
- Direct TLS or reverse-proxy deployment, origin policy, rate and size limits, `/health`, `/stats`, Prometheus metrics, and a Grafana dashboard.
- Online `backup`, snapshot verification with `verify`, and offline `restore`, plus Litestream WAL replication to S3-compatible storage.
- Fly.io scaffolding with Nginx rate limiting, optional Bun workers, optional Litestream, private metrics, and supervised shutdown.

## Operating Boundaries

ZyncBase is a single-node, TypeScript-first system with these boundaries:

- Fully managed operations, an SLA, multi-region high availability, or automatic failover.
- Complex SQL, joins, aggregates, full-text search, vector search, or built-in object storage.
- Queued offline-first durable store writes. Yjs document bodies can merge after reconnect, but ordinary store writes are not an offline mutation queue.
- Primary SDKs outside TypeScript, or native Swift/Kotlin offline clients.
- Write ingestion beyond one serialized SQLite writer.
- An independently audited or OSI-approved server license today. The server is FSL-1.1-ALv2 source-available and converts to Apache-2.0 after two years; the SDKs are Apache-2.0.

For the intended workload and operating model, see [Benchmarks & Sizing](../operations/benchmarks.md), [Deployment](../operations/deployment.md), and [Security](../operations/security.md).
