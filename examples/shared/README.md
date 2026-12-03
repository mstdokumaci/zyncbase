# Shared example infrastructure

This folder is demo infrastructure, not part of `@zyncbase/client` or
`@zyncbase/backend`. The examples import it with relative paths, and
`examples/tsconfig.json` typechecks it.

ZyncBase process startup lives in `zyncbase/dev`; worker helpers live in
`@zyncbase/backend`. This folder keeps only app-server and test plumbing.

## Modules

| File | Purpose |
|---|---|
| `http.ts` | JSON responses and request bodies, origin checks, request paths, the browser-facing ZyncBase URL, and HTTP/HTTPS app server creation. |
| `static.ts` | Serves prebuilt browser assets with an optional SPA fallback. |
| `test-helpers.ts` | `freePort`, `waitForHttp`, `eventually`, and `decodeJwt` for smoke and UI tests. |

A typical app boot uses the launcher and backend packages:

```ts
import { startZyncBase } from "zyncbase/dev";
import { mintToken } from "@zyncbase/backend";

const runtime = await startZyncBase({
  name: "quorum",
  schema: join(import.meta.dir, "schema.json"),
  authorization: join(import.meta.dir, "authorization.json"),
  claims: { role: "role", room: "room", sub: "external" },
  security: { maxConnections: 2048, maxMessagesPerSecond: 2000 },
});
```

The app starts its own HTTP server on `runtime.port`, serves its routes, and
returns `runtime.external ? runtime.databaseUrl : databaseUrlFor(req,
runtime.databasePort)` from the session endpoint. The JWT secret stays on the
backend; use `mintToken({ secret: runtime.jwtSecret, ... })`.

See the `zyncbase` launcher README for the shared environment contract
(`PORT`, `HOST`, `ORIGINS`, `ZYNCBASE_*`, `TLS_*`).

Cordon-off keeps a local edge because it mirrors the Cloudflare production
routing and is exercised by the TLS smoke test. That proxy is intentionally not
part of the shared layer.
