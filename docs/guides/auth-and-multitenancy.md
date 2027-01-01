---
title: Authentication & Multi-Tenancy
description: Verify user JWTs or mint HS256 tokens, refresh credentials automatically, authenticate backend workers with serviceAuth, and isolate tenants via authorization.json.
---

# Authentication & Multi-Tenancy

ZyncBase separates **authentication** (verifying who is calling via OIDC JWTs, JWKS, service secrets, or anonymous tokens in [Server Configuration](../reference/configuration.md#authentication)) from **authorization** (declarative JSON rules over namespaces, collections, and actions in [Authorization](../reference/authorization.md)).

## Choosing a User Auth Strategy

1. **Built-in Google Login (`authentication.google`):**
   Configure `authentication.google.clientId` and `authentication.google.secret` in `zyncbase-config.json` (no `authentication.jwt` block or separate session server required). The browser obtains an `RS256` Google `id_token` via Google Identity Services and exchanges it at `POST /auth/google` using `createGoogleAuth` from `@zyncbase/client`. In Google Cloud Console, add your dev origins (`http://localhost` and `http://localhost:<port>`) and production origin to **Authorized JavaScript origins**; no client secret or redirect URI is needed. Also list every non-localhost production frontend origin in `security.allowedOrigins` in `zyncbase-config.json`, including when the frontend and server share the same origin. Localhost origins need no entry because `security.allowLocalhost` defaults to `true`, and Google's Authorized JavaScript origins setting does not replace this configuration.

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

2. **OIDC / External Identity Provider (Clerk, Auth0, Keycloak):**
   Point `authentication.jwt.jwksUrl` at your IdP's JWKS endpoint (or set `authentication.jwt.secret` for shared HMAC verification), set `algorithm` explicitly (`"RS256"` or `"ES256"` for OIDC; the default is `"HS256"`), and match `issuer`, `audience`, and `subjectClaim`. ZyncBase fetches keys only from your configured URL, caches them locally with rotation, verifies tokens in memory, and maps claims into `$session.*`. See [OIDC Provider Configurations](#oidc-provider-configurations) for copy-pasteable setups and [Session Security Properties](#session-security-properties) for what the server enforces on live connections.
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

### OIDC Provider Configurations

Configure `authentication.jwt` once per server; it runs alongside [Google Login](#choosing-a-user-auth-strategy), anonymous auth, and [service tokens](#backend-service-identities-serviceauth). Copy the exact issuer and JWKS URL from your provider dashboard (development and production domains differ). Each client snippet assumes your provider SDK is initialized and `createClient` is imported from `@zyncbase/client`; map provider claims under `authentication.session.claims` to the names used by your `authorization.json` rules.

#### Clerk

Clerk's default session tokens carry `iss`, `sub`, `azp`, `sid`, `exp`, `iat`, and `nbf` but no `aud`. Create a JWT template named `zyncbase` with `"aud": "zyncbase"` (and any custom claims such as `org_id`), then configure:

```json
{
  "authentication": {
    "jwt": {
      "jwksUrl": "https://YOUR_CLERK_DOMAIN/.well-known/jwks.json",
      "algorithm": "RS256",
      "issuer": "https://YOUR_CLERK_DOMAIN",
      "audience": "zyncbase"
    },
    "session": {
      "claims": { "org_id": "org_id", "email": "email" }
    }
  }
}
```

```ts
const client = createClient({
  url: "/ws",
  auth: {
    tokenProvider: async () => (await getToken({ template: "zyncbase" })) ?? null,
  },
});
```

To use session tokens instead of a template, add `"aud": "zyncbase"` in Clerk Dashboard → Sessions → Customize session token and call `getToken()` with no template argument. Keep `audience` configured either way: a token without a matching `aud` is rejected.

#### Auth0

Request an access token for your Auth0 API (identifier `https://api.example.com`):

```json
{
  "authentication": {
    "jwt": {
      "jwksUrl": "https://YOUR_TENANT.REGION.auth0.com/.well-known/jwks.json",
      "algorithm": "RS256",
      "issuer": "https://YOUR_TENANT.REGION.auth0.com/",
      "audience": "https://api.example.com"
    },
    "session": {
      "claims": { "email": "email", "org_id": "org_id" }
    }
  }
}
```

```ts
const client = createClient({
  url: "/ws",
  auth: {
    tokenProvider: async () =>
      getAccessTokenSilently({ authorizationParams: { audience: "https://api.example.com" } }),
  },
});
```

`issuer` includes the trailing slash from Auth0's `iss` claim, and `audience` is your API identifier, not the application client ID. Pass the same `audience` to `getAccessTokenSilently()` (or set it on `Auth0Provider`); without it, Auth0 issues an opaque token for `/userinfo` instead of a JWT for your API.

#### Keycloak

```json
{
  "authentication": {
    "jwt": {
      "jwksUrl": "https://KEYCLOAK_HOST/realms/REALM/protocol/openid-connect/certs",
      "algorithm": "RS256",
      "issuer": "https://KEYCLOAK_HOST/realms/REALM",
      "audience": "zyncbase"
    },
    "session": {
      "claims": { "tenant_id": "tenant_id", "email": "email" }
    }
  }
}
```

```ts
const client = createClient({
  url: "/ws",
  auth: {
    tokenProvider: async () => {
      await keycloak.updateToken(30);
      return keycloak.token ?? null;
    },
  },
});
```

Keycloak does not automatically add the frontend client's ID to the access token `aud`. Add a Hardcoded audience protocol mapper to the client (or its dedicated client scope) with `Included Custom Audience` set to `zyncbase` so tokens match `audience` above. Keep `audience` configured: if the mapper is missing or `aud` does not match, ZyncBase rejects the token. `azp` is not checked by ZyncBase; `security.allowedOrigins` restricts browser origins instead.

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

## Session Security Properties

ZyncBase checks these before any store, presence, or action rule runs:

- **Pinned issuers and signing keys:** User tokens verify only against your configured `jwksUrl` (or `secret`) and must match `algorithm` exactly. With `issuer` and `audience` set, `iss` and `aud` must match too. JWKS is fetched only from your configured URL, cached in memory, and refreshed on a schedule. An unknown `kid` rejects the current token immediately and requests a background refresh on the next 60-second timer tick; verification does not wait. During `authRefresh()`, that failure sends `AUTH_FAILED` (`4001`) and closes the connection with `retryable: false`. Asymmetric OIDC verification needs no shared signing secret with the provider.
- **Token expiry enforced on live connections:** Open connections expire when the token does. Clients using `auth.tokenProvider` refresh in place over the open WebSocket via `authRefresh()`. If a valid token does not arrive within `session.tokenGracePeriodSeconds` (default 30 seconds) after expiry, ZyncBase closes the connection with `TOKEN_EXPIRED`, ending its subscriptions, presence, and write access.
- **Claim changes re-authorize live sessions:** When a refreshed token carries different mapped claims, ZyncBase closes the socket with `SESSION_CLAIMS_CHANGED`; the SDK reconnects and replays subscriptions so `authorization.json` and live query filters run under the new claims.
- **Non-spoofable service and anonymous identities:** Service tokens (`kid: "zyncbase-service"`) verify only against `authentication.service.secret` and must carry `service:` subjects; startup rejects a secret equal to user or Google secrets. Google session tokens verify only against `authentication.google.secret` (`kid: "zyncbase-google"`). User tokens with `service:`, `anon:`, or `google:` subjects are rejected, and external JWKS containing reserved `kid` values are refused. `$session.isService` and `$session.isAnonymous` cannot be claimed by an external IdP token.
- **Fail-closed rules and browser Origin checks:** `authorization.json` denies anything no rule allows, across store, presence, and actions. `security.allowedOrigins` is enforced on WebSocket upgrade and the `/auth/*` HTTP endpoints, blocking cross-site browser connections from unlisted origins.

## Token Refresh (`tokenProvider`)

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
