<div align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/brand/lockup-on-dark.svg">
    <img alt="ZyncBase" src="assets/brand/lockup-on-light.svg" height="56">
  </picture>

  <h3>The self-hosted backend for live, collaborative web apps.</h3>

  <p>
Build B2B workspaces, team tools, and human+AI apps with live database queries, online presence, backend actions, and shared document editing in one ~7 MB Zig server with SQLite WAL storage. Self-host on a flat-fee VPS with no per-message, per-connection, or MAU fees; you operate the server and pay your hosting provider's infrastructure costs.
  </p>

  <p>
    <a href="https://github.com/mstdokumaci/zyncbase/actions/workflows/ci.yml"><img src="https://github.com/mstdokumaci/zyncbase/actions/workflows/ci.yml/badge.svg" alt="CI"></a>
    <img src="https://img.shields.io/badge/Zig-0.17.1-F7A41D?style=flat&logo=zig&logoColor=white" alt="Zig 0.17.1">
    <img src="https://img.shields.io/badge/Server-FSL--1.1--ALv2-52668A?style=flat" alt="Server License: FSL-1.1-ALv2">
    <img src="https://img.shields.io/badge/SDKs-Apache--2.0-52668A?style=flat" alt="SDK License: Apache-2.0">
  </p>

  <p>
    <a href="https://docs.zyncbase.dev/">Documentation</a> ·
    <a href="#quickstart">Quickstart</a> ·
    <a href="#examples">Live Demos</a> ·
    <a href="#how-it-works">How It Works</a> ·
    <a href="#performance">Benchmarks</a> ·
    <a href="#packages--production">Packages</a>
  </p>
</div>

| Binary Size | Reference Burst Scale | Resource Footprint | Per-Message / MAU Platform Fee |
| :---: | :---: | :---: | :---: |
| `~7 MB` | `50,000` clients · 5 namespaces | `~1.3 GB` RAM · ~3 cores | `$0` |
| Static SQLite + LibreSSL | 5.4–5.9M logical fanout msgs/s | Measured on a 12-CPU host | Self-hosted on your infrastructure |

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/brand/stack-collapse-on-dark.svg">
    <img alt="ZyncBase collapses database, WebSocket relay, presence service, and CRDT server into one Zig server and one SQLite file" src="assets/brand/stack-collapse-on-light.svg" width="100%">
  </picture>
</p>

## Why ZyncBase

- **Fewer services to integrate and operate:** run typed live queries, presence, backend actions, and Yjs collaboration on one server instead of combining a database, realtime relay, presence service, CRDT server, and worker API.
- **One authorization model:** apply session, namespace, document, presence, and service-worker rules across store, actions, and collaboration.
- **Real-server validation:** test persistence, authorization, reconnects, and live queries locally and in CI without mocks, Docker, or a shared cloud environment. With the binary already available, a warm ephemeral runtime typically starts in under 500 ms, so each JSON or authorization change can be checked against the real server in the same iteration. Initial binary download or compilation is separate.
- **Less schema drift:** use strict JSON contracts, typed SQLite tables, generated TypeScript types, and checked migrations.
- **One collaboration data lifecycle:** keep Yjs updates, snapshots, and relational application rows in SQLite, including foreign-key cascade behavior.
- **Long-lived backend logic:** run privileged actions in outbound Bun/Node workers without exposing another public HTTP service.
- **A portable exit path:** keep application data in standard SQLite files and use Apache-licensed SDKs. The server is FSL source-available.
- **Agent-operable workflows:** configure, test, and verify through files, CLI commands, version-locked local documentation, and real-server tests instead of dashboard-only setup.

ZyncBase is pre-1.0 and single-node. It is not a fit for managed SLAs, multi-region high availability, complex SQL/joins/full-text search, queued offline store writes, or non-TypeScript-first stacks. See the [complete feature map and limits](https://docs.zyncbase.dev/reference/features/).

## Quickstart

Create `zyncbase-config.json`. Collections declared in `schema` compile directly to typed SQLite `STRICT` tables:

```json
{
  "authentication": { "anonymous": { "enabled": true } },
  "schema": {
    "version": "0.1.0",
    "store": {
      "pages": {
        "required": ["title", "archived"],
        "fields": {
          "title": { "type": "string", "maxLength": 120 },
          "archived": { "type": "boolean" }
        }
      }
    }
  }
}
```

Install the server launcher and TypeScript client at the same version (all `zyncbase` / `@zyncbase/*` packages release in lockstep), then start an ephemeral dev server:

```sh
bun add --exact zyncbase @zyncbase/client
bunx zyncbase dev --config zyncbase-config.json --ephemeral
```

On first run, `zyncbase` downloads and checksum-verifies the native binary for your platform, applies local development defaults, and listens on `ws://localhost:3000`.

### Subscribe to live queries & presence

```ts
import { createClient } from "@zyncbase/client";

const client = createClient({
  url: "ws://localhost:3000",
  auth: { anonymous: true },
});

await client.connect();

// Server-filtered live query (updates optimistically, then settles on WAL commit)
await client.store.subscribe(
  "pages",
  { where: { archived: { eq: false } }, orderBy: [{ created_at: "desc" }], limit: 50 },
  (pages, { pending }) => renderSidebar(pages, pending),
).ready;

await client.store.set(["pages", "roadmap"], { title: "Q1 Architecture", archived: false });

// Ephemeral presence over the same WebSocket (100% RAM, zero SQLite writes)
await client.presence.set({ status: "editing" });
await client.presence.subscribe((users) => renderOnlinePeers(users));
```

### Use React hooks

```tsx
import { createClient } from "@zyncbase/client";
import { ZyncBaseProvider, useListen, usePresence, useQuery } from "@zyncbase/client/react";

const client = createClient({ url: "ws://localhost:3000", auth: { anonymous: true } });
await client.connect(); // Connect before rendering <ZyncBaseProvider>

function Workspace() {
  const { data, isLoading } = useQuery("pages", { where: { archived: { eq: false } } });
  const { value: title } = useListen(["pages", "roadmap", "title"]);
  const { mine, peers } = usePresence({ status: "viewing" });
  // ...
}

root.render(
  <ZyncBaseProvider client={client}>
    <Workspace />
  </ZyncBaseProvider>,
);
```

## Examples

Two production collaborative web apps and one 20 Hz engine stress test running together on one VM alongside static CDN assets (build locally via [BUILD.md](BUILD.md#run-the-demos)):

| App | Live Demo | What it demonstrates | Primitives |
|---|---|---|---|
| [Verso](examples/verso/README.md) | [verso.zyncbase.dev](https://verso.zyncbase.dev) | Notion-style B2B workspace keeping LWW titles, nested `ON DELETE CASCADE` page trees, and chunked Yjs CRDT bodies on one SQLite row, with ProseMirror carets and replayable history | `Store` · `Yjs` · `Awareness` · `Compactor` · `Solid` |
| [Quorum](examples/quorum/README.md) | [quorum.zyncbase.dev](https://quorum.zyncbase.dev) | Live team voting & decision room with zero app HTTP server, on-demand `room:*` action dispatchers, private ballots, and a compare-and-swap reveal | `Store` · `Presence` · `Actions` · `React` |
| [Annex](examples/annex/README.md) *(20 Hz Stress Test)* | [annex.zyncbase.dev](https://annex.zyncbase.dev) | Engine headroom proof: an authoritative 20 Hz simulation over 661k pixels running on the exact same Store (`bytes`), Actions, and Presence primitives | `Store (bytes)` · `Actions` · `Presence` |

## How it works

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/brand/architecture-on-dark.svg">
    <img alt="ZyncBase 3-lane architecture diagram" src="assets/brand/architecture-on-light.svg" width="100%">
  </picture>
</p>

ZyncBase compiles `schema.json` into typed SQLite `STRICT` tables (not schemaless JSON blobs) with 16-byte binary primary keys, managed unique and field indexes, and native foreign keys:

```sql
CREATE TABLE "pages" (
  "id" BLOB NOT NULL CHECK(length("id") = 16),
  "namespace_id" INTEGER NOT NULL,
  "owner_id" BLOB NOT NULL CHECK(length("owner_id") = 16),
  "slug" TEXT,
  "title" TEXT NOT NULL,
  "compaction_version" INTEGER NOT NULL,
  "parent_id" BLOB CHECK(length("parent_id") = 16),
  "created_at" INTEGER NOT NULL,
  "updated_at" INTEGER NOT NULL,
  PRIMARY KEY ("id"),
  FOREIGN KEY ("parent_id") REFERENCES "pages"("id") ON DELETE CASCADE
) STRICT;
```

| Layer | Capabilities |
|---|---|
| Store | Typed SQLite `STRICT` tables, server-filtered live queries (`PredicateTrie`), conditional `if` writes, bounded integer increments, 500-op atomic batches |
| Presence | Two-tier in-memory user & shared namespace state, schema-validated, ~60fps client throttling, automatic disconnect teardown |
| Actions | In-memory 12-byte sync RPCs & async streams to outbound backend workers (`@zyncbase/backend`), exact or `room:*` pattern dispatchers |
| Yjs CRDT | Chunked snapshots & append-only updates in `ON DELETE CASCADE` SQLite tables, ProseMirror cursor bridge, background CAS compactor (`@zyncbase/backend/yjs`) |
| Auth & Authz | Google Login (OIDC), JWT/JWKS validation (HMAC, RSA, ECDSA), short-lived WebSocket tickets, fail-closed JSON rules (`$session`, `$doc`, `$value`, `$namespace`) |
| Schema & Migrations | Foreign keys (`cascade`/`restrict`/`set_null`), namespace-scoped unique constraints, generated TypeScript types, transactional `zyncbase migrate` runs, with a pre-migration `VACUUM INTO` snapshot by default before a pending developer migration |
| Transport & Ops | Integer-routed MessagePack tuples over uWebSockets, `OutcomeFence` delta-before-ack causality, online `backup` / `verify` / `restore`, Litestream WAL replication, `/health`, `/stats`, `/metrics` |

## Built for AI-assisted development

`bunx zyncbase init my-app --react` (or `--solid`) scaffolds strict JSON contracts (`zyncbase-config.json`, `schema.json`, `authorization.json`), lockstep packages, and an `AGENTS.md` pointing coding agents (Claude Code, Cursor, Codex, Copilot, Antigravity) straight to the version-locked docs bundled in `node_modules/zyncbase/docs/`.

Combined with [llms.txt](https://docs.zyncbase.dev/llms.txt) + raw `.md` mirrors, compile-time `zyncbase-generate --check` verification, `zyncbase migrate check`, and real ephemeral server tests in `@zyncbase/testing` (zero mocks or Docker), agents build and verify collaborative web apps on the first pass. See the [AI-Assisted Development Guide](https://docs.zyncbase.dev/guides/ai-assisted-development/).

## Performance

Steady-state single-row writes commit in low single-digit milliseconds. Under synchronized multi-room bursts, a single node sustains tens of thousands of active connections vertically without cluster coordination. Reference burst run measured 2026-12-16 on a 12-logical-CPU host at commit `736a09b400b34700c74bcc8bda56ec4ca913d087`:

| Scenario | Server CPU | Peak RSS | Store fanout rate | Burst drain p99 (3,375x fanout) |
|---|---|---|---|---|
| 50k clients, 5 namespaces | ~3.0–3.1 cores | ~1.24–1.33 GB | ~5.4–5.9M msg/s | 0.85–1.04 s (10.5M frames) |
| 100k clients, 10 namespaces | ~3.35–3.44 cores | ~2.23–2.45 GB | ~4.3–4.5M msg/s | 2.06–2.65 s (21.0M frames) |

Methodology, sizing formulas, and reproduction steps: [Benchmarks & Sizing](https://docs.zyncbase.dev/operations/benchmarks/) (harness in [benchmark/](benchmark/)).

**Verification in this repository:** [CI](.github/workflows/ci.yml) runs ReleaseSafe and ReleaseFast tests, ThreadSanitizer, SDK tests, real-server E2E tests, all three example suites, and a Docker smoke test. The [E2E suite](tests/e2e/src/e2e.test.ts) covers persistence and crash recovery, authorization, migrations, backup/restore, Yjs, observability, connection limits, and a 10,000-client stress scenario. The benchmark page documents the reference environment and reproduction commands.

## Packages & production

All npm packages release at the exact same version. Upgrade them together with `--exact`:

| Package / Image | Runtime | License | Role |
|---|---|---|---|
| [`zyncbase`](packages/zyncbase/README.md) | Bun 1.3.13+ / Node 22+ | FSL-1.1-ALv2 | Server CLI (`zyncbase`, `zyncbase dev`, `zyncbase deploy`) and `zyncbase/dev` runtime |
| [`@zyncbase/client`](sdk/typescript/client/README.md) | Browser, Bun, Node | Apache-2.0 | Client SDK, Google Login, `zyncbase-generate`, `/react`, `/solid`, `/yjs`, `/yjs/react`, `/yjs/solid` |
| [`@zyncbase/backend`](sdk/typescript/backend/README.md) | Bun / Node 22+ | Apache-2.0 | `mintToken`, `serviceAuth`, action workers & dispatchers, conflict helpers, `/yjs` compactor |
| [`@zyncbase/testing`](sdk/typescript/testing/README.md) | Bun / Node 22+ (dev) | Apache-2.0 | Ephemeral `createTestRuntime`, auth helpers, snapshot/presence waiters, fault injection |
| `ghcr.io/mstdokumaci/zyncbase` | Linux (`>= 2` vCPUs) | FSL-1.1-ALv2 | Multi-arch distroless Docker image with built-in `HEALTHCHECK` |

Self-contained native binaries target Linux (glibc 2.28+, x64/arm64) and macOS (x64/arm64). On Windows, run the server in WSL 2 (keeping `dataDir` on the Linux filesystem) or via Docker; the TypeScript SDKs run natively on Windows.

```sh
# Scaffold a single-container Fly.io deployment (nginx-light + ZyncBase + optional Litestream)
bunx zyncbase deploy init --fly --region fra --litestream

# With a Bun action worker entrypoint
bunx zyncbase deploy init --fly --region fra --worker src/worker.ts --litestream
```

See [Deploy to Fly.io](https://docs.zyncbase.dev/operations/deploy-fly/) for the `flyctl` workflow, secrets, metrics, and Litestream replication, or run the distroless Docker image directly:

```sh
docker run -d --name zyncbase \
  --cpus 2 \
  -p 3000:3000 \
  -v zyncbase-data:/data \
  -v ./zyncbase-config.json:/etc/zyncbase/zyncbase-config.json:ro \
  -v ./schema.json:/etc/zyncbase/schema.json:ro \
  -v ./authorization.json:/etc/zyncbase/authorization.json:ro \
  ghcr.io/mstdokumaci/zyncbase:latest
```

Mounting `/etc/zyncbase/zyncbase-config.json` replaces the image's default config, so your mounted config must include `"dataDir": "/data"`. Omit the `./authorization.json` mount if your config does not set `"authorization": "./authorization.json"`. See [Deployment](https://docs.zyncbase.dev/operations/deployment/) and [Backups and Restore](https://docs.zyncbase.dev/operations/backups-and-restore/) for TLS, snapshots, Litestream WAL replication, and restore drills.

## Documentation

### For app developers

| Topic | Documentation |
|---|---|
| Full developer docs & LLM index | [docs.zyncbase.dev](https://docs.zyncbase.dev/) · [llms.txt](https://docs.zyncbase.dev/llms.txt) |
| AI coding agents (`AGENTS.md`, bundled docs, test loop) | [AI-Assisted Development](https://docs.zyncbase.dev/guides/ai-assisted-development/) |
| 5-minute quickstart & local dev supervisor | [Quickstart](https://docs.zyncbase.dev/getting-started/quickstart/) · [Local Dev](https://docs.zyncbase.dev/getting-started/local-development/) |
| Type generation, auth/multi-tenancy, actions, Yjs | [Typegen](https://docs.zyncbase.dev/guides/type-generation/) · [Auth](https://docs.zyncbase.dev/guides/auth-and-multitenancy/) · [Action Workers](https://docs.zyncbase.dev/guides/action-workers/) · [Yjs Collaboration](https://docs.zyncbase.dev/guides/yjs-collaboration/) |
| Server config, schema, authorization, migrations | [Config](https://docs.zyncbase.dev/reference/configuration/) · [Schema](https://docs.zyncbase.dev/reference/schema/) · [Authz](https://docs.zyncbase.dev/reference/authorization/) · [Migrations](https://docs.zyncbase.dev/reference/migrations/) |
| SDK, framework, CLI, and error references | [Store](https://docs.zyncbase.dev/reference/store/) · [Presence](https://docs.zyncbase.dev/reference/presence/) · [Actions](https://docs.zyncbase.dev/reference/actions/) · [React](https://docs.zyncbase.dev/reference/react/) · [Solid](https://docs.zyncbase.dev/reference/solid/) · [CLI](https://docs.zyncbase.dev/reference/cli/) · [Errors](https://docs.zyncbase.dev/reference/errors/) |
| Deployment, backups, monitoring, upgrades | [Deploy to Fly.io](https://docs.zyncbase.dev/operations/deploy-fly/) · [Deployment](https://docs.zyncbase.dev/operations/deployment/) · [Backups](https://docs.zyncbase.dev/operations/backups-and-restore/) · [Monitoring](https://docs.zyncbase.dev/operations/monitoring-and-upgrades/) |

### For contributors & internals

| Topic | Reference |
|---|---|
| Build from source and run demos | [BUILD.md](BUILD.md) |
| Engine internals, threading & 25 ADRs | [specs/README.md](specs/README.md) |
| Benchmark methodology & sizing | [Benchmarks & Sizing](https://docs.zyncbase.dev/operations/benchmarks/) (harness in [benchmark/](benchmark/)) |
| Contributing, releases & brand assets | [CONTRIBUTING.md](CONTRIBUTING.md) · [RELEASING.md](RELEASING.md) · [assets/brand/README.md](assets/brand/README.md) |

## License

ZyncBase is licensed under the [Functional Source License, Version 1.1, ALv2 Future License](https://fsl.software/) (FSL-1.1-ALv2):

- Free to use, modify, and self-host for your own commercial SaaS, client work, or internal apps; the only restriction is offering ZyncBase itself as a competing managed database or backend service.
- Every release automatically becomes Apache 2.0 two years after publication.
- The `zyncbase` npm launcher and release binaries ship under the same terms.
- All TypeScript SDKs (`sdk/typescript/client/`, `sdk/typescript/backend/`, and `sdk/typescript/testing/`) are licensed under Apache License 2.0. See [sdk/typescript/client/LICENSE](sdk/typescript/client/LICENSE) and [LICENSE](LICENSE).

## Security

Report vulnerabilities privately through [GitHub Security Advisories](https://github.com/mstdokumaci/zyncbase/security/advisories/new). See [SECURITY.md](SECURITY.md). ZyncBase is pre-1.0 and has not had an independent security audit, so read the security and deployment documentation before exposing a deployment to the internet.
