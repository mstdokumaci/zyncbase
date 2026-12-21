# Authentication Exchange

**Drivers**: [ADR-015](../architecture/adrs.md#adr-015-scoped-session-management), [ADR-016](../architecture/adrs.md#adr-016-authentication-authorization-and-the-trust-boundary), [Memory Strategy](./memory-strategy.md), [Security](./security.md)

ZyncBase acts as a **resource server**, not an identity provider. It validates incoming credentials (JWTs or anonymous subjects), projects trusted claims into `$session`, issues short-lived connection tickets, and executes authorization natively in Zig.

---

## Source Files

| File | Responsibility |
|------|----------------|
| `src/authentication/google_exchange.zig` | Handles `POST`/`OPTIONS /auth/google` OIDC `id_token` exchange and mints `zyncbase-google` session tokens. |
| `src/authentication/ticket_exchange.zig` | Handles HTTP auth requests and their CORS preflight, generates tickets, validates ticket redemption, and projects sessions. |
| `src/authentication/origin_policy.zig` | Decides which browser origins may request tickets and upgrade; validates configured origins. |
| `src/authentication/jwt_validator.zig` | JWT validation, signature verification, Google `id_token` verification, JWKS loading/refresh, and claim projection. |
| `src/authentication/session.zig` | Runtime base session type shared by ticket exchange, connections, and authorization. |
| `src/authentication/base64_utils.zig` | Base64url helpers used by JWT and ticket parsing. |
| `src/server.zig` | Registers HTTP `/auth/ticket` and `/auth/google`, WebSocket upgrade ticket verification, token sweep, and JWKS refresh timers. |
| `src/authorization/session_resolver.zig` | Completes background namespace/user resolution on the owning reactor. |
| `src/authorization/evaluate.zig` | Evaluates projected `$session` variables against auth rules. |

## Important Types

| Type | Dependencies | Responsibility |
|------|--------------|----------------|
| `TicketExchange` | ticket secret, JWT validator, allocator | Manages short-lived tickets, single-use redemption tracking, JWT validation, and anonymous subject admission. |
| `Session` | allocator | Holds projected JWT claims, authentication scopes, and user identities. |
| `ValidatedToken` | JSON parser, validator config | Decoded and verified JWT output containing external subject, expiry, and projected claims. |

---

## The `$session` Context

`$session` is the unified source of truth for ZyncBase-side authorization. Rules never inspect raw JWTs directly.
- **User token source**: Configured claim projection from an external JWT validated with `authentication.jwt`.
- **Google session token source**: A JWT with header `kid: "zyncbase-google"`, minted by `POST /auth/google` after verifying a Google `RS256` `id_token` against Google's cached JWKS (`authentication.google`), signed with `authentication.google.secret` (HS256 only, full secret slice). Claims are projected via `authentication.session.claims`.
- **Service token source**: A JWT with header `kid: "zyncbase-service"`, signed by the app backend with `authentication.service.secret` (HS256 only). Its claims use `$session` names directly and are limited to the names `authentication.session.claims` declares.
- **Anonymous source**: SDK-generated high-entropy subject; anonymous sessions carry no claims.
- **Subject namespaces**: Service subjects start with `service:`, anonymous subjects with `anon:`, and Google session subjects with `google:`; user tokens with any reserved prefix are rejected (`src/authentication/subject.zig`). `$session.isService` and `$session.isAnonymous` are derived from these prefixes, so the rejection is what makes them trustworthy, and an `AuthRefresh` can never move a session between sources because its subject must match.
- **Identity**: `$session.userId` is always the internal `users.id` resolved through SQLite, never a raw JWT subject or anonymous subject.
- **Subject boundary**: The external JWT or anonymous subject remains server-internal after ticket exchange and is never sent over WebSocket.
- **Persistence**: Fixed for a resolved scope until auth refresh or namespace switching requires re-resolution.

---

## Connection Lifecycle Steps

| Step | Protocol & Endpoint | Request Payload / Header | Response Payload / Output | Action / Validation |
|:---|:---|:---|:---|:---|
| **0. Google Exchange (optional)** | `POST /auth/google` | `{"idToken": "<google_rs256_jwt>"}` | `{"token": "<jwt>", "expiresAt": 1766920000, "user": {...}}` | Verifies Google's `RS256` `id_token` in memory against cached `google_jwks` (`iss`, `aud`, `exp`/`nbf`, `sub`, `email_verified` when `email` is present). Mints an isolated `kid: "zyncbase-google"` HS256 session token with `sub: "google:<sub>"`. Responds with `Cache-Control: no-store`. |
| **1. Ticket Request (JWT)** | `POST /auth/ticket` | `Authorization: Bearer <external_jwt>` | `{"ticket": "zyc_tk_...", "expiresAt": 1741551234}` | The header `kid` selects the verifier: `zyncbase-service` uses the service secret (HS256, exp/nbf); `zyncbase-google` uses `authentication.google.secret` (HS256, exp/nbf, `google:` subject); any other token uses the user-token settings (signature, issuer, aud, exp, algorithm). Checks the subject namespace. Projects claims. |
| **1. Ticket Request (Anon)** | `POST /auth/ticket` | `{"anonymousSubject": "anon:6c6f8b0d..."}` | `{"ticket": "zyc_tk_...", "expiresAt": 1741551234}` | Checks if anonymous auth is enabled. Validates subject entropy. |
| **2. WebSocket Upgrade** | `ws://server/ws?ticket=zyc_tk_...` | Ticket in query parameter | WebSocket Upgrade established | Verifies ticket signature, expiry, and single-use state. Hydrates base session. |
| **3. Scoped Readiness** | WS Msg: `StoreSetNamespace` on open; `PresenceSetNamespace` when presence is first used | Namespace identifier string | `ok` with bin16 `userId` | Resolves namespace to internal ID and subject to internal `users.id` (global/namespaced). Both acknowledgements expose the connection's internal ID, used for canonical self filtering. |

---

## Token Refresh

To rotate sessions without WebSocket disconnection, the client updates security credentials over the active transport:

| Direction | Message Type | Fields | Action / Validation |
|:---|:---|:---|:---|
| **Client → Server** | `AuthRefresh` | `token` (New external JWT) | Evaluated over existing WS. Re-validates signature, audience, and nbf/exp. |
| **Server → Client** | `ok` (Response) | `id`, `session` (Updated claims) | Projects new claims, extends token expiry, updates active session context. |
| **Server → Client (Fail)** | `ServerDisconnect` | `code: AUTH_FAILED`, `message` | Instantly closes connection, clearing active connection and presence states. |

---

## Origin Policy

`/auth/google`, `/auth/ticket`, and the WebSocket upgrade check the request's `Origin` against `security.allowedOrigins` (exact or a leftmost `*.` label matching one or more subdomain labels; case-insensitive, with scheme and port exact) and, when `security.allowLocalhost` is on, any `http`/`https` origin on `localhost`, `127.0.0.1` or `[::1]`. A request without `Origin` is allowed: non-browser clients do not send one, and browsers always do on these requests.

Browsers on another origin call `/auth/google` and `/auth/ticket` through CORS. The SDK sends either a JSON `Content-Type` or an `Authorization` header, so the browser preflights:

- `OPTIONS /auth/google` from an allowed origin answers `204` with `Access-Control-Allow-Origin: <origin>`, `Vary: Origin`, `Access-Control-Allow-Methods: POST`, `Access-Control-Allow-Headers: content-type` and `Access-Control-Max-Age: 600`.
- `OPTIONS /auth/ticket` from an allowed origin answers `204` with `Access-Control-Allow-Origin: <origin>`, `Vary: Origin`, `Access-Control-Allow-Methods: POST`, `Access-Control-Allow-Headers: authorization, content-type` and `Access-Control-Max-Age: 600`.
- Every `POST /auth/google` and `POST /auth/ticket` response to an allowed origin carries `Access-Control-Allow-Origin: <origin>` and `Vary: Origin`.
- No credentials are involved, so there is no `Access-Control-Allow-Credentials`.

Single-use redemption keeps redeemed ticket ids in two generations of one ticket lifetime each. Rotating drops the older generation whole, so each id is kept for at least one lifetime, past its ticket's expiry, with no per-ticket cleanup.

---

## Handshake Error Mapping

During the connection lifecycle and handshake upgrade, authentication and validation errors are mapped to specific HTTP and WebSocket protocol responses:

| Step | Condition | HTTP/WS Response Status |
|------|-----------|-------------------------|
| Google Exchange | Missing or invalid `idToken` | HTTP 400 `INVALID_MESSAGE` |
| Google Exchange | `idToken` verification failed (signature, `alg`, `kid`, `iss`, `aud`, `exp`, `email_verified`) | HTTP 401 `AUTH_FAILED` |
| Google Exchange | Request body larger than 8 KiB | HTTP 413 `MESSAGE_TOO_LARGE`, answered after the body is read |
| Google Exchange | `Origin` present and not allowed | HTTP 403 `PERMISSION_DENIED`, before the body is read |
| Google Preflight (`OPTIONS`) | `Origin` missing or not allowed | HTTP 403 |
| Ticket Request | JWT signature invalid or expired | HTTP 401 `AUTH_FAILED` |
| Ticket Request | JWT issuer, audience, or algorithm invalid | HTTP 401 `AUTH_FAILED` |
| Ticket Request | Anonymous auth disabled | HTTP 401 `AUTH_FAILED` |
| Ticket Request | Anonymous subject invalid | HTTP 400 `INVALID_MESSAGE` |
| Ticket Request | Request body larger than 4 KiB | HTTP 413 `MESSAGE_TOO_LARGE`, answered after the body is read |
| Ticket Request | `Origin` present and not allowed | HTTP 403 `PERMISSION_DENIED`, before the body is read |
| Ticket Preflight (`OPTIONS`) | `Origin` missing or not allowed | HTTP 403 |
| WebSocket Upgrade | `Origin` present and not allowed | HTTP 403 `PERMISSION_DENIED`, checked before the ticket so it is not spent |
| WebSocket Upgrade | Ticket expired | HTTP 401 `AUTH_FAILED` |
| WebSocket Upgrade | Ticket already used | HTTP 401 `AUTH_FAILED` |
| `AuthRefresh` | New JWT invalid or expired | `ServerDisconnect` `AUTH_FAILED`, connection closed |
| `AuthRefresh` | Subject mismatch (different user) | `ServerDisconnect` `AUTH_FAILED`, connection closed |
| `AuthRefresh` | Projected claims differ from the session | `ok`, then `ServerDisconnect` `SESSION_CLAIMS_CHANGED`, closed `4007`; the client reconnects |

---

## Rules

- JWTs must never be placed directly in WebSocket query parameters; a short-lived ticket is mandatory.
- Ticket expiry must be short-lived (e.g., ≤ 60 seconds).
- Ticket expiry only limits redemption. Connected JWT sessions retain the original JWT expiry; anonymous sessions have no JWT expiry.
- Ticket redemption is always single-use; a redeemed ticket cannot be reused.
- A submitted `AuthRefresh` that fails validation must immediately terminate the WebSocket connection.
- An `AuthRefresh` whose projected claims differ from the session updates the token expiry, answers `ok`, and closes with `SESSION_CLAIMS_CHANGED`/`4007`; the client reconnects and every registration is re-authorized. Only an unchanged claim set keeps the connection.
- A token signed with an unknown `kid` requests an out-of-cycle JWKS refresh, picked up on the next timer tick (at most 60 seconds). The token itself still fails `AUTH_FAILED`. The reserved `zyncbase-service` and `zyncbase-google` kids never reach any JWKS: a key set that publishes either fails startup, and a refresh that publishes either is rejected and keeps the current keys.
- Each verifier pins one algorithm and one key source; the server never tries one verifier after another fails.
- No user profile fields are resolved during authorization evaluation; ZyncBase only resolves the internal `users.id` mapping.

---

## Related Specifications

- [Error Taxonomy](./error-taxonomy.md)
- [Security](./security.md)
- [Message Handler](./message-handler.md)
