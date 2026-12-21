<div align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/brand/lockup-on-dark.svg">
    <img alt="ZyncBase" src="assets/brand/lockup-on-light.svg" height="56">
  </picture>

  <h3>One ~7 MB Zig server. One SQLite database. Realtime apps you can self-host.</h3>

  <p>
ZyncBase brings server-filtered live queries, 60fps presence, typed backend actions, and Yjs collaboration together in one Zig server. Its TypeScript SDK connects over one MessagePack WebSocket, with no per-message billing.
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
    <a href="#examples">Examples</a> ·
    <a href="#how-it-works">How It Works</a> ·
    <a href="#performance">Benchmarks</a> ·
    <a href="#packages--production">Packages</a>
  </p>
</div>

| Binary Size | Burst Scale | Resource Footprint | Per-message Fee |
| :---: | :---: | :---: | :---: |
| **`~7 MB`** | **`50,000` clients** | **`~1.3 GB` RAM · ~3 cores** | **`$0`** |
| Single Zig binary + SQLite WAL | Single-node run across five namespaces | Reference run on a 12-logical-CPU host | Self-hosted; infrastructure costs apply |

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/brand/stack-collapse-on-dark.svg">
    <img alt="ZyncBase collapses database, WebSocket relay, presence service, and CRDT server into one binary and one SQLite file" src="assets/brand/stack-collapse-on-light.svg" width="100%">
  </picture>
</p>

## Quickstart

Create `zyncbase-config.json`. Anonymous access is disabled by default; this local config enables it for a `tasks` collection:

```json
{
  "authentication": { "anonymous": { "enabled": true } },
  "schema": {
    "version": "0.1.0",
    "store": {
      "tasks": {
        "fields": {
          "status": { "type": "string" }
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

On first run, `zyncbase` downloads and checksum-verifies the native binary for your platform, applies development defaults (like `localhost` origins), and starts listening on `ws://localhost:3000`.

### Subscribe to live queries & presence

```ts
import { createClient } from "@zyncbase/client";

const client = createClient({
  url: "ws://localhost:3000",
  auth: { anonymous: true },
});

await client.connect();

// Filtered live subscription — updates optimistically, then settles on commit
client.store.subscribe(
  "tasks",
  { where: { status: { eq: "active" } }, orderBy: [{ created_at: "desc" }], limit: 50 },
  (tasks, { pending }) => renderTaskList(tasks, pending),
);

await client.store.set("tasks.t1.status", "active");

// Ephemeral presence over the same WebSocket
await client.presence.set({ status: "active" });
await client.presence.subscribe((users) => renderOnlineUsers(users));
```

### Use React 19 hooks

```tsx
import { createClient } from "@zyncbase/client";
import { ZyncBaseProvider, useListen, usePresence, useQuery } from "@zyncbase/client/react";

const client = createClient({ url: "ws://localhost:3000", auth: { anonymous: true } });
await client.connect(); // Connect before rendering <ZyncBaseProvider>

function Tasks() {
  const { data, isLoading } = useQuery("tasks", { where: { status: { eq: "active" } } });
  const { value: status } = useListen("tasks.t1.status");
  const { peers } = usePresence({ status: "viewing" });
  // ...
}

root.render(
  <ZyncBaseProvider client={client}>
    <Tasks />
  </ZyncBaseProvider>,
);
```

### Next steps

| Goal | Read |
|---|---|
| Build with an AI coding agent (`AGENTS.md` + version-locked docs) | [AI-Assisted Development Guide](https://docs.zyncbase.dev/guides/ai-assisted-development/) · [llms.txt](https://docs.zyncbase.dev/llms.txt) |
| Generate strict TypeScript types & typed React hooks (`zyncbase-generate`) | [Type Generation Guide](https://docs.zyncbase.dev/guides/type-generation/) |
| Add built-in Google Login, JWTs/JWKS, and `authorization.json` rules | [Authentication & Multi-Tenancy](https://docs.zyncbase.dev/guides/auth-and-multitenancy/) |
| Run conflict-safe backend Action Workers (`@zyncbase/backend`) | [Action Workers Guide](https://docs.zyncbase.dev/guides/action-workers/) |
| Add collaborative Yjs rich-text docs & cursors (`@zyncbase/client/yjs`) | [Yjs Collaboration Guide](https://docs.zyncbase.dev/guides/yjs-collaboration/) |
| Deploy to Fly.io in one container (`zyncbase deploy init --fly`) | [Deploy to Fly.io](https://docs.zyncbase.dev/operations/deploy-fly/) |

## Examples

Complete applications demonstrating ZyncBase end-to-end (build from source via [BUILD.md](BUILD.md#run-the-demos)):

| App | What it demonstrates | Primitives used |
|---|---|---|
| **[Annex](examples/annex/README.md)** | Multiplayer territory game with a Bun simulation loop and independently sized chunk-table subscriptions | `Store` · `Actions` · `Service Workers` |
| **[Quorum](examples/quorum/README.md)** | Live decision room with private vote budgets and an atomic reveal | `Store` · `Presence` · `Actions` · `React 19` |
| **[Verso](examples/verso/README.md)** | Notion-style collaborative workspace with page history and live editor carets | `Store` · `Yjs` · `Awareness` · `Compactor` · `Solid 2` |

## Built for AI-assisted development

`bunx zyncbase init my-app --react` (or `--solid`) scaffolds strict JSON config files, lockstep packages, and an **`AGENTS.md`** pointing coding agents (Claude Code, Cursor, Codex, Copilot, Antigravity) straight to the version-locked docs bundled in `node_modules/zyncbase/docs/`. Combined with [llms.txt](https://docs.zyncbase.dev/llms.txt) + raw `.md` mirrors, strict `zyncbase-generate --check` types, and mock-free real-server tests in `@zyncbase/testing`, agents build and verify realtime apps without fighting multi-service glue or stale API guesses.

See the [AI-Assisted Development Guide](https://docs.zyncbase.dev/guides/ai-assisted-development/).

## Deployment model

ZyncBase is pre-release and runs as a single-node service with no automatic failover. See [Deploy to Fly.io](https://docs.zyncbase.dev/operations/deploy-fly/), [Deployment](https://docs.zyncbase.dev/operations/deployment/), [Backups and Restore](https://docs.zyncbase.dev/operations/backups-and-restore/), and [Monitoring and Upgrades](https://docs.zyncbase.dev/operations/monitoring-and-upgrades/) for operating guidance.

## How it works

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/brand/architecture-on-dark.svg">
    <img alt="ZyncBase 3-lane architecture diagram" src="assets/brand/architecture-on-light.svg" width="100%">
  </picture>
</p>

| Primitive / Layer | What you get |
|---|---|
| **Store** | Path-based documents, server-filtered live subscriptions, conditional `if` writes, atomic increments, batches up to 500 ops |
| **Presence** | In-memory user and shared namespace state, schema-validated, ~60fps client throttling, automatic disconnect cleanup |
| **Actions** | In-memory sync RPCs and async streams to trusted backend workers (`@zyncbase/backend`), schema-typed params/returns, round-robin routing |
| **Yjs CRDT** | Chunked snapshot + update persistence in SQLite, awareness ↔ presence cursor mirroring, background compactor (`@zyncbase/backend/yjs`) |
| **Auth & Authz** | Built-in Google Login (OIDC), JWT validation (HMAC, RSA, ECDSA, JWKS), short-lived WebSocket tickets, declarative JSON rules (`$session`, `$doc`, `$value`, `$namespace`) |
| **Schema & Migrations** | Strict validation, foreign keys (`cascade`/`restrict`/`set_null`), unique constraints, generated TypeScript types, transactional startup migrations |
| **Transport & Ops** | MessagePack over uWebSockets, integer-routed fields, online `backup` / `verify` / `restore`, Litestream WAL replication, `/health`, `/stats`, `/metrics` |

## Performance

A single modern VPS handles tens of thousands of active connections vertically without cluster coordination. Reference run measured 2026-12-16 on a 12-logical-CPU host at commit `fea42e0`:

| Scenario | CPU | Memory | Store fanout rate | Store create p99 |
|---|---|---|---|---|
| **50k clients, 5 namespaces** | ~3.0–3.1 cores | ~1.24–1.33 GB | ~5.4–5.9M msg/s | 0.84–0.86 s |
| **100k clients, 10 namespaces** | ~3.35–3.44 cores | ~2.23–2.45 GB | ~4.3–4.5M msg/s | 1.99–2.12 s |

The reference runs measure synchronized bursts. The 100k-client run uses ten namespaces of 10k clients. CPU, memory, and store throughput were measured without latency probes; create latency was measured separately with `BENCH_LATENCY=1`. Methodology, sizing guidance, and isolation checks: [Benchmarks & Sizing](https://docs.zyncbase.dev/operations/benchmarks/) (harness in [benchmark/](benchmark/)).

## Packages & production

All npm packages release at the exact same version. Upgrade them together with `--exact`:

| Package / Image | Runtime | License | Role |
|---|---|---|---|
| [`zyncbase`](packages/zyncbase/README.md) | Bun 1.3.13+ / Node 22+ | FSL-1.1-ALv2 | Server CLI (`zyncbase`, `zyncbase dev`, `zyncbase deploy`) and `zyncbase/dev` runtime |
| [`@zyncbase/client`](sdk/typescript/client/README.md) | Browser, Bun, Node | Apache-2.0 | Client SDK, Google Login, `zyncbase-generate`, `/react`, `/solid`, `/yjs`, `/yjs/react`, `/yjs/solid` |
| [`@zyncbase/backend`](sdk/typescript/backend/README.md) | Bun / Node 22+ | Apache-2.0 | `mintToken`, `serviceAuth`, action workers, conflict helpers, `/yjs` compactor |
| [`@zyncbase/testing`](sdk/typescript/testing/README.md) | Bun / Node 22+ (dev) | Apache-2.0 | Ephemeral `createTestRuntime`, auth helpers, snapshot/presence waiters |
| `ghcr.io/mstdokumaci/zyncbase` | Linux (`>= 2` vCPUs) | FSL-1.1-ALv2 | Multi-arch distroless Docker image with built-in `HEALTHCHECK` |

Self-contained native binaries target Linux (glibc 2.28+, x64/arm64) and macOS (x64/arm64). On Windows, run the server in **WSL 2** (keeping `dataDir` on the Linux filesystem) or via **Docker**; the TypeScript SDKs work natively on Windows.

```sh
# Scaffold a single-container Fly.io deployment (nginx-light + ZyncBase + optional Litestream)
bunx zyncbase deploy init --fly --region fra --litestream

# With a Bun action worker entrypoint
bunx zyncbase deploy init --fly --region fra --worker src/worker.ts --litestream
```

See [Deploy to Fly.io](https://docs.zyncbase.dev/operations/deploy-fly/) for the full `flyctl` workflow, secrets, metrics, and Litestream replication, or run the distroless Docker image directly:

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

Mounting `/etc/zyncbase/zyncbase-config.json` replaces the image's default config rather than merging settings, so your mounted config must include `"dataDir": "/data"`. Omit the `./authorization.json` mount if your config does not set `"authorization": "./authorization.json"`. See [Deployment](https://docs.zyncbase.dev/operations/deployment/) and [Backups and Restore](https://docs.zyncbase.dev/operations/backups-and-restore/) for TLS, cron/systemd snapshots, Litestream WAL replication, and restore drills.

## Documentation

### For app developers

| I want to… | Read |
|---|---|
| Browse the full developer documentation | [docs.zyncbase.dev](https://docs.zyncbase.dev/) · [llms.txt](https://docs.zyncbase.dev/llms.txt) |
| Set up AI coding agents (`AGENTS.md`, local docs, verification loop) | [AI-Assisted Development](https://docs.zyncbase.dev/guides/ai-assisted-development/) |
| Follow the 5-minute quickstart & local dev guide | [Quickstart](https://docs.zyncbase.dev/getting-started/quickstart/) · [Local Dev](https://docs.zyncbase.dev/getting-started/local-development/) |
| Configure server, schema, authorization, or migrations | [Config](https://docs.zyncbase.dev/reference/configuration/) · [Schema](https://docs.zyncbase.dev/reference/schema/) · [Authz](https://docs.zyncbase.dev/reference/authorization/) · [Migrations](https://docs.zyncbase.dev/reference/migrations/) |
| Look up SDK, CLI, or error references | [Store](https://docs.zyncbase.dev/reference/store/) · [Presence](https://docs.zyncbase.dev/reference/presence/) · [Actions](https://docs.zyncbase.dev/reference/actions/) · [React](https://docs.zyncbase.dev/reference/react/) · [Solid](https://docs.zyncbase.dev/reference/solid/) · [CLI](https://docs.zyncbase.dev/reference/cli/) · [Errors](https://docs.zyncbase.dev/reference/errors/) |
| Deploy, back up, monitor, and upgrade | [Deploy to Fly.io](https://docs.zyncbase.dev/operations/deploy-fly/) · [Deployment](https://docs.zyncbase.dev/operations/deployment/) · [Backups](https://docs.zyncbase.dev/operations/backups-and-restore/) · [Monitoring](https://docs.zyncbase.dev/operations/monitoring-and-upgrades/) |

### For contributors & internals

| I want to… | Read |
|---|---|
| Build from source and run demos | [BUILD.md](BUILD.md) |
| Understand engine internals & ADRs | [specs/README.md](specs/README.md) |
| Inspect benchmark methodology & sizing | [Benchmarks & Sizing](https://docs.zyncbase.dev/operations/benchmarks/) (harness in [benchmark/](benchmark/)) |
| Contribute, cut a release, or use brand assets | [CONTRIBUTING.md](CONTRIBUTING.md) · [RELEASING.md](RELEASING.md) · [assets/brand/README.md](assets/brand/README.md) |

## License

ZyncBase is licensed under the
**[Functional Source License, Version 1.1, ALv2 Future License](https://fsl.software/)**
(FSL-1.1-ALv2).

- **Use, modify, and self-host it for any purpose except a Competing Use:**
  offering ZyncBase to others in a commercial product or service that
  substitutes for it or provides substantially similar functionality, such as a
  hosted ZyncBase service.
- **Every release becomes Apache 2.0** two years after it is published.
- The `zyncbase` npm launcher and release binaries ship under the same terms.
- **TypeScript SDKs** (`sdk/typescript/client/`, `sdk/typescript/backend/`, and `sdk/typescript/testing/`): **Apache License 2.0**. See [sdk/typescript/client/LICENSE](sdk/typescript/client/LICENSE).

For full terms, see [LICENSE](LICENSE).
