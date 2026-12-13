# Shared example infrastructure

This folder is demo infrastructure, not part of `@zyncbase/client` or
`@zyncbase/backend`. The examples import it with relative paths, and
`examples/tsconfig.json` typechecks it.

ZyncBase process startup lives in `zyncbase/dev`; worker and deployment URL
helpers live in `@zyncbase/backend`; test helpers (`createTestRuntime`,
`isolatedRuntimeEnv`, `freePort`, `waitForHttp`, `eventually`,
`recordWebSockets`, `decodeJwt`) live in `@zyncbase/testing`. This folder keeps
only the response helpers and the edge's static serving.

## Modules

| File | Purpose |
|---|---|
| `deploy.ts` | Hash-gated Cloudflare Workers Static Assets publisher (`publishAssets`, `deployIfChanged`, `startAssetDeployer`). |
| `http.ts` | `Request`/`Response` helpers for the examples' `Bun.serve` app servers: JSON responses and request bodies, request paths, and TLS options. |
| `static.ts` | Serves prebuilt browser assets to the node-based local edge (annex) with an optional SPA fallback. |

A typical app boot uses the launcher and backend packages:

```ts
import { join } from "node:path";
import { startZyncBase } from "zyncbase/dev";
import { mintToken, serviceAuth } from "@zyncbase/backend";

const runtime = await startZyncBase({
  config: join(import.meta.dir, "zyncbase-config.json"),
});
```

Each example's `zyncbase-config.json` holds its schema, authorization, claims
and limits, with `${ZYNCBASE_JWT_SECRET}` and `${ZYNCBASE_SERVICE_SECRET}`
placeholders that the launcher fills in development. The app starts its own
HTTP server on `runtime.port`, serves its routes, and returns
`runtime.external ? runtime.databaseUrl : databaseUrlFor(req,
runtime.databasePort)` from the session endpoint. Both secrets stay on the
backend: user tokens use `mintToken({ secret: runtime.jwtSecret, ... })`, and
workers and compactors connect with `serviceAuth({ secret:
runtime.serviceSecret, sub: "service:...", ... })`.

App servers pass their runtime options through to `startZyncBase`, so a test
starts one with `startQuorumServer({ port, test: true })` and connects to the
returned `databaseUrl`. Quorum's `authorization.test.ts` tests the rules
without the app server.

None of the examples verify who a user is. Each `/session` endpoint hands out
a token for an identity the browser claims (an email, a random device id, a
random player). That is fine for a demo and wrong for production, where the
token comes from your identity provider and ZyncBase verifies it through
`authentication.jwt.jwksUrl`. Service tokens are the part that carries over
unchanged.

See the `zyncbase` launcher README for the shared environment contract
(`PORT`, `HOST`, `ORIGINS`, `ZYNCBASE_*`).

Annex keeps a local edge because it mirrors the Cloudflare production
routing and is exercised by the TLS smoke test. That proxy is intentionally not
part of the shared layer, which is why `static.ts` still speaks `node:http` for
it while the app servers use `Bun.serve`.
