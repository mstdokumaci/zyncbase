---
title: Authentication & Multi-Tenancy
description: Verify user JWTs or mint HS256 tokens, refresh credentials seamlessly, authenticate backend workers with serviceAuth, and isolate tenants via authorization.json.
---

# Authentication & Multi-Tenancy

ZyncBase separates **authentication** (verifying who is calling via JWTs, JWKS, service secrets, or anonymous tokens in [Server Configuration](../reference/configuration.md#authentication)) from **authorization** (declarative JSON rules over namespaces, collections, and actions in [Authorization](../reference/authorization.md)).

## Choosing a User Auth Strategy

1. **Built-in Google Login (`authentication.google`):**
   Configure `authentication.google.clientId` and `authentication.google.secret` in `zyncbase-config.json` (no `authentication.jwt` block or separate session server required). The browser obtains an `RS256` Google `id_token` via Google Identity Services and exchanges it at `POST /auth/google` using `createGoogleAuth` from `@zyncbase/client`. In Google Cloud Console, add your dev origins (`http://localhost` and `http://localhost:<port>`) and production origin to **Authorized JavaScript origins**; no client secret or redirect URI is needed. Also list every non-localhost production frontend origin in `security.allowedOrigins` in `zyncbase-config.json`, including when the frontend and server share the same origin — localhost origins need no entry because `security.allowLocalhost` defaults to `true`, and Google's Authorized JavaScript origins setting does not replace this configuration.

```json
{
  "authentication": {
    "google": {
      "clientId": "${GOOGLE_CLIENT_ID}",
      "secret": "${ZYNCBASE_GOOGLE_SECRET}"
    },
    "service": { "secret": "${ZYNCBASE_SERVICE_SECRET}" },
    "session": {
      "claims": { "email": "email", "hd": "hd" }
    }
  },
  "security": {
    "allowedOrigins": ["https://app.example.com"]
  }
}
```

```ts
import { createClient, createGoogleAuth } from "@zyncbase/client";

// Relative "/ws" resolves /ws, /auth/ticket, and /auth/google against the frontend origin.
// Use the full server URL (e.g. "wss://my-app.fly.dev/ws") when frontend and server are separate.
const url = "/ws";

const google = createGoogleAuth({
  url,
  clientId: import.meta.env.VITE_GOOGLE_CLIENT_ID,
  onSignIn: () => void client.connect(),
  onError: (err) => console.error("Google sign-in failed:", err),
});

const client = createClient({
  url,
  auth: google.auth,
});

const btn = document.getElementById("google-btn")!;

google.onChange((session) => {
  // Runs on fresh sign-in, sign-out, and read-detected expiry (not initial reload restore).
  // Expiry does not notify on a timer; without a later read of session/user/tokenProvider,
  // the UI may continue showing the previous user.
  console.log("Signed in as:", session?.user.name ?? "signed out");
  if (!session) {
    client.disconnect();
    void google.renderButton(btn);
  }
});

// Reload path: onSignIn does not fire again for a persisted session.
if (google.user) {
  console.log("Restored user:", google.user.name);
  void client.connect();
} else {
  await google.renderButton(btn);
}
```

   See [Connection Management → Google Auth](../reference/connection.md#google-auth-creategoogleauth) for the full `GoogleAuth` API, `GoogleUser` / `GoogleSession` shapes, callback ordering, expiry handling, and the GIS singleton note.

   In `authorization.json`, combine `$doc.owner_id` with verified `$session.email` allowlists or `$session.hd` checks for Google Workspace apps.

2. **External Identity Provider (Clerk, Auth0, Supabase, Keycloak, etc.):**
   Point `authentication.jwt.jwksUrl` at your IdP's JWKS endpoint (or set `authentication.jwt.secret` for shared HMAC verification) and match `algorithm`, `issuer`, `audience`, and `subjectClaim`. ZyncBase verifies tokens locally using cached JWKS keys and maps claims into `$session.*`.
3. **Self-Issued App Tokens (`mintToken`):**
   When your own Node/Bun backend handles login, sign `HS256` user tokens with `mintToken` from `@zyncbase/backend` after verifying the user's session:

```ts
import { mintToken } from "@zyncbase/backend";

const token = mintToken({
  secret: process.env.ZYNCBASE_JWT_SECRET!,
  sub: user.id,
  claims: { tenant_id: user.tenantId, role: user.role },
  ttlSeconds: 3600,
});
```

Subjects starting with `service:`, `anon:`, or `google:` are reserved and rejected for user JWTs.

## Projecting Claims into `$session`

Only claims explicitly mapped under `authentication.session.claims` are exposed to authorization rules and action contexts:

```json
{
  "authentication": {
    "jwt": { "secret": "${ZYNCBASE_JWT_SECRET}" },
    "service": { "secret": "${ZYNCBASE_SERVICE_SECRET}" },
    "session": {
      "claims": {
        "tenant_id": "tenant_id",
        "role": "role"
      },
      "tokenGracePeriodSeconds": 30
    }
  }
}
```

- Built-in session fields (`userId`, `externalId`, `isService`, `isAnonymous`) are reserved and cannot be used as claim target names.
- Note that `service` tokens specify `$session` claim names directly (not IdP claim names), and only names present in `authentication.session.claims` are projected.

## Seamless Token Refresh (`tokenProvider`)

For browser or long-lived clients, pass `auth.tokenProvider` instead of a static `auth.token` string:

```ts
const client = createClient({
  url: "ws://localhost:3000",
  auth: {
    token: initialToken,
    tokenProvider: async () => {
      const res = await fetch("/api/zyncbase-token", { method: "POST" });
      if (res.status === 401) return null; // signed out: stop client with AUTH_FAILED
      if (!res.ok) throw new Error("Auth service unavailable"); // transient: backoff retry
      return (await res.json()).token;
    },
  },
});
```

The SDK calls `tokenProvider` again when the token expires and refreshes the session in place. See [Connection Management → Token Refresh](../reference/connection.md#token-refresh).

## Backend Service Identities (`serviceAuth`)

Backend processes (action workers, Yjs compactors, game simulations) authenticate alongside any user IdP using `serviceAuth` from `@zyncbase/backend`:

```ts
import { serviceAuth } from "@zyncbase/backend";
import { createClient } from "@zyncbase/client";

const workerClient = createClient({
  url: process.env.ZYNCBASE_URL ?? "ws://localhost:3000",
  auth: serviceAuth({
    secret: process.env.ZYNCBASE_SERVICE_SECRET!,
    sub: "service:tenant-acme",
    claims: { tenant_id: "acme", role: "worker" },
  }),
  storeNamespace: "tenant:acme",
});
```

Service tokens carry header `kid: "zyncbase-service"` and resolve `$session.isService` to `true`, which no user JWT or JWKS key can forge (`ReservedJwksKid`). Always keep `authentication.service.secret` distinct from `authentication.jwt.secret`.

## Multi-Tenant Namespace & Row Isolation

Combine namespace pattern captures (`tenant:{tenant_id}`) with `$session` checks and `$doc.owner_id` row rules in `authorization.json`:

```json
{
  "namespaces": [
    {
      "pattern": "tenant:{tenant_id}",
      "storeFilter": {
        "or": [
          { "$session.isService": { "eq": true } },
          { "$session.tenant_id": { "eq": "$namespace.tenant_id" } }
        ]
      },
      "presenceRead": { "$session.tenant_id": { "eq": "$namespace.tenant_id" } },
      "presenceWrite": { "$session.role": { "in": ["admin", "member"] } }
    }
  ],
  "store": [
    {
      "collection": "tasks",
      "read": true,
      "write": {
        "or": [
          { "$session.isService": { "eq": true } },
          { "$session.role": { "eq": "admin" } },
          { "$doc.owner_id": { "eq": "$session.userId" } }
        ]
      }
    },
    { "collection": "*", "read": false, "write": false }
  ],
  "actions": [
    {
      "action": "complete_task",
      "invoke": { "$session.role": { "in": ["admin", "member"] } }
    },
    { "action": "*", "invoke": false }
  ]
}
```

> [!IMPORTANT]
> Authorization rules fail closed. Always end `store` and `actions` with explicit wildcard deny rules (`"collection": "*"` / `"action": "*"`) unless you intend unmatched items to be rejected by omission.

For complete rule sets tested against a real server, see [Quorum: Live Decision Room](../examples/quorum.md) (service-only writes and private ballot/budget reads) and [Verso: Collaborative Workspace](../examples/verso.md) (multi-pattern workspace and per-page presence namespaces).
