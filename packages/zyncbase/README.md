<h1><img src="https://raw.githubusercontent.com/mstdokumaci/zyncbase/main/assets/brand/lockup-card.svg" alt="ZyncBase - zyncbase" height="72"></h1>

**The self-hosted backend for live, collaborative web apps.**

[ZyncBase](https://github.com/mstdokumaci/zyncbase) combines typed live queries, ephemeral presence, backend actions, and Yjs document collaboration in one ~7 MB Zig server backed by SQLite WAL. Self-host on a flat-fee VPS with no per-message, per-connection, or MAU fees; you operate the server and pay your hosting provider's infrastructure costs.

The `zyncbase` npm package is the CLI launcher (`zyncbase`, `zyncbase dev`, `zyncbase deploy`) and programmatic dev runtime (`zyncbase/dev`). On first run it downloads the native binary matching this package's version, verifies its checksum, caches it, and runs it without a `postinstall` script or build step. It also bundles version-locked docs under `node_modules/zyncbase/docs/`.

Docs: [docs.zyncbase.dev](https://docs.zyncbase.dev/) ([Quickstart](https://docs.zyncbase.dev/getting-started/quickstart/) · [Feature Map & Limits](https://docs.zyncbase.dev/reference/features/) · [AI-Assisted Dev](https://docs.zyncbase.dev/guides/ai-assisted-development/) · [Local Dev](https://docs.zyncbase.dev/getting-started/local-development/) · [CLI Reference](https://docs.zyncbase.dev/reference/cli/) · [Deployment](https://docs.zyncbase.dev/operations/deployment/) · [Deploy to Fly.io](https://docs.zyncbase.dev/operations/deploy-fly/) · [Benchmarks](https://docs.zyncbase.dev/operations/benchmarks/))

Live examples (all 3 running on one VM): [Verso](https://verso.zyncbase.dev) (Notion-style B2B workspace · [walkthrough](https://docs.zyncbase.dev/examples/verso/)) · [Quorum](https://quorum.zyncbase.dev) (zero-HTTP-server team decision room · [walkthrough](https://docs.zyncbase.dev/examples/quorum/)) · [Annex](https://annex.zyncbase.dev) (20 Hz engine stress test · [walkthrough](https://docs.zyncbase.dev/examples/annex/))

## Why ZyncBase

- **Fewer services to operate:** typed live queries, presence, backend actions, and Yjs collaboration in one server instead of a database, realtime relay, presence service, CRDT server, and worker API.
- **One authorization model:** session, namespace, document, presence, and service-worker rules across store, actions, and collaboration.
- **Session security that holds after login:** OIDC tokens from Clerk, Auth0, or Keycloak verify against your configured keys, algorithm, issuer, and audience; JWKS keys come only from your configured URL. Live connections refresh after the server's expiry signal or disconnect once the grace window closes, and service identities use separate non-spoofable keys.
- **Real-server validation:** test persistence, authorization, reconnects, and live queries without mocks, Docker, or a shared cloud environment. With the binary already available, warm runtimes typically start in under 500 ms; initial binary download or compilation is separate.
- **Less schema drift:** strict JSON contracts, typed SQLite tables, generated TypeScript types, and checked migrations.
- **One collaboration data lifecycle:** Yjs updates, snapshots, and relational rows share SQLite tables and foreign-key cascade behavior.
- **Long-lived backend logic:** privileged actions run in outbound Bun/Node workers without another public HTTP service.
- **A portable exit path:** standard SQLite files and Apache-licensed SDKs; the server is FSL source-available.
- **Agent-operable workflows:** version-locked local docs, `AGENTS.md`, strict contracts, CLI checks, and real-server tests.

See the [feature map and operating boundaries](https://docs.zyncbase.dev/reference/features/) for the full capability set.

## Install & Scaffold

All four ZyncBase packages release in lockstep. Install them together with `--exact`:

```sh
bun add --exact @zyncbase/client @zyncbase/backend
bun add -D --exact zyncbase @zyncbase/testing
```

Scaffold a new project with `zyncbase-config.json`, bare `schema.json` and `authorization.json`, lockstep dependencies, `.env.example`, `.gitignore`, and a version-locked `AGENTS.md` pointing AI coding agents (Claude Code, Cursor, Codex, Copilot, Antigravity) straight to `node_modules/zyncbase/docs/`:

```sh
bunx zyncbase init my-app
bunx zyncbase init my-app --react   # or --solid
```

See [Quickstart](https://docs.zyncbase.dev/getting-started/quickstart/), [AI-Assisted Development](https://docs.zyncbase.dev/guides/ai-assisted-development/) ([llms.txt](https://docs.zyncbase.dev/llms.txt)), [CLI → `zyncbase init`](https://docs.zyncbase.dev/reference/cli/#project-scaffolding-zyncbase-init), and [Type Generation](https://docs.zyncbase.dev/guides/type-generation/).

## Local Development (`zyncbase dev`)

`zyncbase dev` runs the exact same `zyncbase-config.json` you deploy to production, waits until ZyncBase is ready, starts your child commands, and shuts everything down cleanly on exit:

```sh
bunx zyncbase dev \
  --config zyncbase-config.json \
  --watch \
  --run "bun --watch server.ts" \
  --run "bunx zyncbase-generate --schema schema.json --out src/zyncbase-schema.ts --watch"
```

- Automatically allows `localhost` origins, generates random values for unset `${ZYNCBASE_*}` secret placeholders, and injects `ZYNCBASE_URL` into every `--run` process.
- `--watch` restarts ZyncBase when config, schema, authorization, migrations, or TLS files change while keeping `--run` commands running on a pinned port.
- `--ephemeral` uses a temporary data directory deleted on exit; `--reset` wipes `dataDir` once before first start.
- `--host 0.0.0.0` exposes the stack on your LAN and adds LAN origins automatically.

Full flags and environment variables: [Local Development](https://docs.zyncbase.dev/getting-started/local-development/) · [CLI → `zyncbase dev`](https://docs.zyncbase.dev/reference/cli/#dev-launcher-zyncbase-dev) · [Server Configuration](https://docs.zyncbase.dev/reference/configuration/) · [Schema Migrations](https://docs.zyncbase.dev/reference/migrations/).

## Programmatic Runtime (`zyncbase/dev`)

Embed ZyncBase directly in a Bun/Node entrypoint. When `ZYNCBASE_URL` is already set (for example inside `zyncbase dev --run`), `startZyncBase` connects to that instance instead of spawning a second server:

```ts
import { startZyncBase } from "zyncbase/dev";

const runtime = await startZyncBase({ config: "./zyncbase-config.json" });
runtime.onStop(() => workers.stop());
runtime.stopOnSignals();
```

For integration tests, prefer [`@zyncbase/testing`](https://docs.zyncbase.dev/guides/testing/) (`createTestRuntime`), which wraps `startZyncBase({ test: true })` with tracked clients, auth minting, and awaitable query/presence waiters. Full API: [Backend & Dev API → `zyncbase/dev`](https://docs.zyncbase.dev/reference/backend/#zyncbasedev).

## Production & Operations

Run the server directly in production with real environment secrets set:

```sh
bunx zyncbase --config zyncbase-config.json
```

Scaffold a single-container production deployment (`nginx-light` + ZyncBase + optional Bun action worker + optional Litestream) for Fly.io:

```sh
bunx zyncbase deploy init --fly
# [--app my-app] [--region fra] [--worker src/worker.ts] [--litestream]
```

Or use the official distroless Docker image (`ghcr.io/mstdokumaci/zyncbase`, requires `>= 2` vCPUs): [Deploy to Fly.io](https://docs.zyncbase.dev/operations/deploy-fly/) · [Deployment](https://docs.zyncbase.dev/operations/deployment/) · [Going to Production](https://docs.zyncbase.dev/getting-started/going-to-production/) · [Backups and Restore](https://docs.zyncbase.dev/operations/backups-and-restore/) · [Monitoring and Upgrades](https://docs.zyncbase.dev/operations/monitoring-and-upgrades/).

- Binary overrides & cache: `ZYNCBASE_BINARY` (air-gapped/CI/Docker), `ZYNCBASE_CACHE_DIR`, and `ZYNCBASE_RELEASE_BASE_URL` (see [CLI → Binary & Cache Environment Variables](https://docs.zyncbase.dev/reference/cli/#binary--cache-environment-variables)).
- Platforms: macOS (`arm64`, `x64`) and Linux (`arm64`, `x64`, glibc 2.28+; Alpine/musl unsupported). On Windows, run the server in WSL 2 or Docker; the TypeScript SDKs work natively on Windows.
- Runtimes: Bun 1.3.13+ or Node 22+.

## ZyncBase Packages

| Package | Role | License | Docs |
| --- | --- | --- | --- |
| **`zyncbase`** | Server CLI (`zyncbase`, `zyncbase dev`, `zyncbase deploy`) and `zyncbase/dev` runtime | FSL-1.1-ALv2 | [CLI Reference](https://docs.zyncbase.dev/reference/cli/) |
| [`@zyncbase/client`](https://www.npmjs.com/package/@zyncbase/client) | Browser-safe client, Google Login, `zyncbase-generate`, React 19, Solid 2, Yjs provider | Apache-2.0 | [Store API](https://docs.zyncbase.dev/reference/store/) |
| [`@zyncbase/backend`](https://www.npmjs.com/package/@zyncbase/backend) | `mintToken`, `serviceAuth`, action workers/dispatchers, Yjs compactor | Apache-2.0 | [Backend API](https://docs.zyncbase.dev/reference/backend/) |
| [`@zyncbase/testing`](https://www.npmjs.com/package/@zyncbase/testing) | Ephemeral test server, auth helpers, waiters, socket fault injection | Apache-2.0 | [Testing Guide](https://docs.zyncbase.dev/guides/testing/) |

## License

This launcher and the ZyncBase server binary it downloads are licensed under the [Functional Source License, Version 1.1, ALv2 Future License](https://fsl.software/) (FSL-1.1-ALv2). It is free to use, modify, and self-host for commercial SaaS, client work, and internal apps; the only restriction is reselling ZyncBase itself as a competing managed database or backend service. Every release becomes Apache 2.0 two years after publication. See [LICENSE](LICENSE).
