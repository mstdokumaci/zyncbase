---
title: Server Configuration
description: Reference for zyncbase-config.json properties, defaults, validation, and environment variable substitution.
---

# Server Configuration

`zyncbase-config.json` controls the server, authentication, security limits, logging, performance settings, storage durability, and paths to the other JSON files.

## Root Properties

The root must be a JSON object. Every property is optional; omitted properties use the defaults below. Unknown properties are rejected.

| Property | Type | Default | Purpose |
|---|---|---|---|
| `server` | object | `{}` | Listener and TLS settings. |
| `authentication` | object | `{}` | JWT, ticket, session, and anonymous access settings. |
| `security` | object | `{}` | Origin policy and resource limits. |
| `logging` | object | `{}` | Log level and format. |
| `performance` | object | `{}` | Queue, batching, and cache settings. |
| `storage` | object | `{}` | Write durability mode. |
| `dataDir` | string | `"./data"` | Directory for persistent data. See [Relative Paths](#relative-paths). |
| `schema` | string or object | `"./schema.json"` | Schema file path or inline schema object. An explicit path must exist. See [Schema](./schema.md). |
| `authorization` | string | omitted | Path to `authorization.json`. See [Authorization](./authorization.md). |
| `migrations` | object | `{}` | Migration directory and pre-migration snapshots. See [Schema Migrations](./migrations.md). |

When `zyncbase-config.json` is missing, the server uses these defaults. When `schema` is omitted and `./schema.json` does not exist, the server uses the implicit users-only schema. An omitted `authorization` property uses the public playground rules; a configured path must exist.

## Minimal Configuration

```json
{
  "server": { "port": 3000 },
  "schema": "./schema.json",
  "authorization": "./authorization.json",
  "authentication": {
    "jwt": { "secret": "${JWT_SECRET}" },
    "ticket": { "secret": "${TICKET_SECRET}" }
  },
  "dataDir": "./data"
}
```

## Complete Configuration

```json
{
  "server": {
    "port": 3000,
    "host": "0.0.0.0",
    "idleTimeoutSeconds": 15
  },
  "schema": "./schema.json",
  "authorization": "./authorization.json",
  "migrations": {
    "dir": "./migrations",
    "snapshot": true
  },
  "authentication": {
    "ticket": {
      "secret": "${TICKET_SECRET}",
      "ttlSeconds": 60
    },
    "jwt": {
      "secret": "${JWT_SECRET}",
      "algorithm": "HS256",
      "issuer": "your-app",
      "audience": "zyncbase-server",
      "subjectClaim": "sub"
    },
    "service": {
      "secret": "${SERVICE_SECRET}"
    },
    "session": {
      "claims": {
        "tenant_id": "tenant_id",
        "role": "role"
      },
      "tokenGracePeriodSeconds": 30
    },
    "anonymous": {
      "enabled": false
    }
  },
  "dataDir": "./data",
  "security": {
    "allowedOrigins": ["https://app.example.com"],
    "allowLocalhost": true,
    "maxMessagesPerSecond": 100,
    "maxConnections": 100000,
    "maxConnectionsPerSubject": 0,
    "maxSubscriptions": 1000000,
    "maxMessageSize": 1048576,
    "maxQueryResponseSize": 8388608,
    "violationThreshold": 10
  },
  "logging": {
    "level": "info",
    "format": "json"
  },
  "performance": {
    "batchWrites": true,
    "batchSize": 500,
    "batchTimeout": 8,
    "presenceBatchTimeoutMs": 8,
    "presenceBatchMaxUpdates": 512,
    "statementCacheSize": 100
  },
  "storage": {
    "synchronous": "full"
  }
}
```

## Server

| Property | Type | Default | Validation and behavior |
|---|---|---|---|
| `port` | integer | `3000` | Must be between 0 and 65535. `0` asks the operating system for a free port; the server logs the bound one as `Listening on <host>:<port>`. |
| `host` | string | `"0.0.0.0"` | Listener bind address. |
| `idleTimeoutSeconds` | integer | `15` | Must be between 2 and 239. The server sends a WebSocket ping before the timeout and closes an unresponsive connection. |
| `tls` | object | omitted | Enables HTTPS and secure WebSockets on the listener. Both certificate properties are required together. `null` is invalid. |
| `tls.certFile` | string | - | PEM certificate-chain file. |
| `tls.keyFile` | string | - | PEM private-key file. |

Both TLS paths must be non-empty. A certificate loading error stops startup; the server does not fall back to plaintext. Restart the server after replacing certificates.

## Relative Paths

Relative paths in the config file (`dataDir`, `schema`, `authorization`, `migrations.dir`, `server.tls.certFile`, `server.tls.keyFile`) and their defaults resolve against the directory that contains the config file, so a config means the same thing from any working directory. Absolute paths are used as written. Paths given as command-line flags, such as `--data-dir` and `--db`, resolve against the working directory. Without a config file, the defaults resolve against the working directory.

## Schema and Authorization Paths

The `schema` value selects a file or supplies the schema inline. A path set in `schema` must exist; startup fails otherwise. When `schema` is omitted and the default `./schema.json` does not exist, the server uses the users-only schema. Values other than a string or object leave the default path in effect. See [Schema](./schema.md).

The `authorization` value selects `authorization.json`. If omitted, the server uses the playground rules; a configured path must exist. See [Authorization](./authorization.md).

## Migrations

| Property | Type | Default | Validation and behavior |
|---|---|---|---|
| `migrations.dir` | string | `migrations` next to the schema file; `migrations` next to the config file for an inline schema | Directory containing migration folders. A missing directory means there are no migrations. |
| `migrations.snapshot` | boolean | `true` | Write a verified snapshot before a pending developer migration. Set to `false` when another restore point is available. |

## Authentication

ZyncBase validates external identity material and issues short-lived tickets for WebSocket connections. The identity provider or application auth layer owns user accounts and permission calculation.

### JWT

| Property | Type | Default | Validation and behavior |
|---|---|---|---|
| `authentication.jwt.secret` | string | omitted | Shared signing secret for HMAC JWTs. Must be at least as long as the hash output (RFC 7518 §3.2): 32 bytes for `HS256` and non-HMAC algorithms, 48 for `HS384`, 64 for `HS512`. A shorter secret fails startup with `JwtSecretTooShort`. |
| `authentication.jwt.jwksUrl` | string | omitted | JWKS endpoint for public-key JWT verification. Must use `https`; `http` is allowed only for loopback hosts (`localhost`, `127.0.0.1`, `[::1]`). Otherwise startup fails with `InvalidJwksUrl`. |
| `authentication.jwt.algorithm` | string | `"HS256"` | Expected signing algorithm of user tokens. The token's algorithm must match this value. |
| `authentication.jwt.issuer` | string | omitted | If set, the JWT `iss` claim must match. |
| `authentication.jwt.audience` | string | omitted | If set, the JWT `aud` claim must match. |
| `authentication.jwt.subjectClaim` | string | `"sub"` | JWT claim used as the external subject. |

These settings verify user tokens from your identity provider, or from your own login when the app issues HS256 tokens itself. Provide `secret` for HMAC verification or `jwksUrl` for public-key verification. Verification supports HMAC SHA-2 (`HS256`, `HS384`, `HS512`), RSA (`RS256`, `RS384`, `RS512`), RSA-PSS (`PS256`, `PS384`, `PS512`), and ECDSA identifiers beginning with `ES` when the JWK uses `P-256`, `P-384`, or `P-521`. A user token's `alg` must match the configured string exactly, so set `algorithm` explicitly (for example `"RS256"` or `"ES256"`) when using `jwksUrl`, since the default is `"HS256"`. Set `issuer` and `audience` when your provider supplies them so tokens minted for another issuer or audience on the same signing keys are rejected. A user token whose subject starts with `service:`, `anon:`, or `google:` is rejected. Keys are fetched only from your configured `jwksUrl`. If the JWKS contains a key with the reserved `kid` `zyncbase-service` or `zyncbase-google`, startup fails with `ReservedJwksKid`; a later refresh that adds one is rejected with an error log, and the current keys stay in use.

### Service Tokens

| Property | Type | Default | Validation and behavior |
|---|---|---|---|
| `authentication.service.secret` | string | omitted | Secret for tokens that your own backend processes sign with `mintServiceToken` or `serviceAuth` from `@zyncbase/backend`. Must be at least 32 bytes; a shorter secret fails startup with `ServiceSecretTooShort`. It must differ from `authentication.jwt.secret`, or startup fails with `ServiceSecretMatchesJwtSecret`: whoever holds the user-token secret, such as an HMAC identity provider, could otherwise sign service tokens. Omit it to refuse service tokens. |

Service tokens let action workers, compactors, and simulations run next to any identity provider. A token whose header carries `kid: "zyncbase-service"` is verified only against this secret, only as `HS256`; every other token goes through the JWT settings above. Service tokens are checked for `exp` and `nbf`; the JWT `issuer`, `audience`, and `subjectClaim` settings do not apply. The subject must start with `service:`. Claims in a service token use `$session` names directly, and only names declared in `authentication.session.claims` are projected; a claim sent under its JWT claim name is ignored with a warning. Sessions from service tokens resolve `$session.isService` to `true`.

### Google

Enables built-in Google OIDC login at `POST /auth/google` without requiring `authentication.jwt` or a separate session server. ZyncBase verifies Google's `RS256` `id_token` in memory against Google's cached JWKS and mints an isolated HS256 session token (`kid: "zyncbase-google"`, `sub: "google:<sub>"`).

| Property | Type | Default | Validation and behavior |
|---|---|---|---|
| `authentication.google.clientId` | string | required | Public Google OAuth 2.0 Web Client ID matched against the Google `id_token` `aud` claim. Must be non-empty and contain no `${`. |
| `authentication.google.secret` | string | required | Secret used to sign and verify ZyncBase Google session tokens (`HS256`, full secret length). Must be at least 32 bytes (`GoogleSecretTooShort`), contain no `${`, and differ from `authentication.service.secret` and `authentication.jwt.secret`. |
| `authentication.google.sessionTtlSeconds` | integer | `604800` | Session lifetime in seconds (default 7 days). Must be between `60` and `2592000` (30 days); otherwise fails startup with `InvalidGoogleSessionTtl`. |
| `authentication.google.jwksUrl` | string | `"https://www.googleapis.com/oauth2/v3/certs"` | JWKS endpoint used to verify Google `id_token`s. Must be non-empty and contain no `${` (`InvalidGoogleConfig`), and use `https` (`http` is allowed only for loopback hosts; otherwise `InvalidJwksUrl`). |

If `authentication.google` is omitted or `null`, `/auth/google` is not registered and Google session tokens are rejected. Google session claims (`email`, `hd`, `name`, `picture`) are projected into `$session` through `authentication.session.claims` just like user JWT claims; `email` is included only when Google marks `email_verified: true`.

### Tickets

| Property | Type | Default | Validation and behavior |
|---|---|---|---|
| `authentication.ticket.secret` | string | omitted | Secret used to sign ZyncBase tickets with HMAC-SHA256. Must be at least 32 bytes; a shorter secret fails startup with `TicketSecretTooShort`. If omitted, the server generates one at startup; a restart then invalidates outstanding tickets. |
| `authentication.ticket.ttlSeconds` | integer | `60` | Must be greater than zero. Tickets should be short-lived because they are sent during WebSocket establishment. |

### Session Claims

| Property | Type | Default | Validation and behavior |
|---|---|---|---|
| `authentication.session.claims` | object of string values | `{}` | Maps JWT claim names to names exposed under `$session`. A value of `userId`, `externalId`, `isService`, or `isAnonymous` fails startup with `ReservedSessionClaim` because those names are built in. |
| `authentication.session.tokenGracePeriodSeconds` | integer | `30` | Refresh window after a token expires. See [Connection Management](./connection.md#token-refresh). |

For example, `"tenant_id": "tenant_id"` makes the JWT's `tenant_id` claim available as `$session.tenant_id`. The identity subject is available as `$session.externalId`; `$session.userId` is the internal user id. Non-string entries in `claims` are ignored.

### Anonymous Identity

| Property | Type | Default | Validation and behavior |
|---|---|---|---|
| `authentication.anonymous.enabled` | boolean | `false` | Allows the SDK to request tickets for anonymous subjects. |

Anonymous subjects start with `anon:` followed by at least 32 hex digits; the SDK generates them. They use the same identity and authorization flow as authenticated subjects, carry no claims, and resolve `$session.isAnonymous` to `true`.

## Security Limits

| Property | Type | Default | Validation and behavior |
|---|---|---|---|
| `security.allowedOrigins` | array of strings | `[]` | Browser origins such as `https://app.example.com`. A leftmost `*.` label matches one or more subdomain labels: `https://*.example.com` matches `https://app.example.com` and `https://a.b.example.com`, not `https://example.com`. Scheme and port must match exactly. Each entry must be a valid HTTP or HTTPS origin with no path. Matching is case-insensitive. Requests without an `Origin` header are allowed. |
| `security.allowLocalhost` | boolean | `true` | Also allows `localhost`, `127.0.0.1`, and `[::1]` on any port. |
| `security.maxMessagesPerSecond` | integer | `100` | Message rate limit per connection. |
| `security.maxConnections` | integer | `100000` | Maximum simultaneous connections across all subjects. |
| `security.maxConnectionsPerSubject` | integer | `0` | Maximum simultaneous connections per authenticated subject (external id), across all namespaces. `0` disables the cap. Anonymous sessions and `service:` subjects are excluded. Production apps should set a value matching their device-per-user expectations, typically `64`–`256`. |
| `security.maxSubscriptions` | integer | `1000000` | Maximum store subscriptions across all connections. Must be greater than zero. |
| `security.maxMessageSize` | integer | `1048576` | Maximum WebSocket message size in bytes. Must be greater than zero. |
| `security.maxQueryResponseSize` | integer | `8388608` | Maximum store read response size in bytes. Must be greater than zero. |
| `security.violationThreshold` | integer | `10` | Number of messages exceeding the MessagePack decoding limits (nesting depth, or array, map, string, binary, or extension size) after which the server closes the connection. The server closes when the count reaches this threshold, so the default of 10 closes on the tenth violating message. The count is per connection; a new connection starts at zero. |
| `security.statsToken` | string | `null` | Bearer token required by `GET /stats` and `GET /metrics`, sent as `Authorization: Bearer <token>`. When unset, both endpoints return `404`. Must not be empty or contain `${`. |

ZyncBase does not use client IPs; per-IP policy lives at the edge. Every limit above applies per connection, per server, or per subject (`security.maxConnectionsPerSubject`, counted per external id across all namespaces). Rate-limit `POST /auth/google`, `POST /auth/ticket`, and WebSocket upgrades per client IP at your proxy, CDN, or load balancer, and expose the backend only to that edge with a firewall or private listener so clients cannot bypass the proxy limits by connecting directly.

## Logging

| Property | Type | Default | Accepted values |
|---|---|---|---|
| `logging.level` | string | `"info"` | `"debug"`, `"info"`, `"warn"`, `"error"` |
| `logging.format` | string | `"json"` | `"json"`, `"text"` |

When stderr is a pipe or socketpair, the server binary sets stderr to non-blocking mode at startup and writes each log record with a single write syscall, never waiting on a full buffer or another thread's stderr lock. If the buffer is full or the write fails, the record is dropped instead of delaying server threads. Records up to `PIPE_BUF` bytes (512 on macOS, 4096 on Linux) are written all-or-nothing on OS pipes; a longer record on a nearly-full pipe, or any record on a Bun-spawned socketpair, can be cut short. The bundled `zyncbase dev` launcher and `deploy/start.ts` supervisor give the server a dedicated stderr pipe that they drain continuously, reducing but not eliminating the chance that the finite pipe buffer fills; records can still be dropped if logs arrive faster than the supervisor drains them. Custom supervisors sharing one stderr pipe across processes should give ZyncBase its own pipe because non-blocking flags apply to the shared descriptor. When stderr is a terminal, regular file, or `/dev/null`, flags are unchanged. `zyncbase` CLI subcommands do not change stderr flags themselves, but may inherit non-blocking mode when sharing a descriptor with a server.

## Performance

| Property | Type | Default | Validation and behavior |
|---|---|---|---|
| `performance.batchWrites` | boolean | `true` | Groups writes into transactions. |
| `performance.batchSize` | integer | `500` | Maximum writes per transaction. Must be greater than zero. |
| `performance.batchTimeout` | integer | `8` | Write batching window in milliseconds. |
| `performance.presenceBatchTimeoutMs` | integer | `8` | Maximum age of pending presence updates before broadcast. `0` flushes after each processed update. |
| `performance.presenceBatchMaxUpdates` | integer | `512` | Maximum updates per presence broadcast. `0` disables this count limit; the time window still applies. |
| `performance.statementCacheSize` | integer | `100` | Maximum prepared statements retained per connection. Must be greater than zero. |

## Storage Durability

| Property | Type | Default | Accepted values |
|---|---|---|---|
| `storage.synchronous` | string | `"full"` | `"full"` syncs each write batch to disk. `"normal"` improves throughput but may lose recent commits after power loss. |

## Environment Variables

The server substitutes `${NAME}` inside string values of `zyncbase-config.json` using the process environment, after parsing the JSON. The value is used byte for byte, so quotes and backslashes in it need no escaping. Keys are not substituted, and a placeholder outside a string, such as `"port": ${PORT}`, is invalid JSON. If a variable is unset, its `${NAME}` text remains unchanged. The server does not load `.env` files; provide variables through the shell, service manager, or deployment environment.

For local development, `zyncbase dev --config zyncbase-config.json` runs the same file with a small set of printed overrides. It generates a random value for each unset `${ZYNCBASE_*}` placeholder in a secret field and passes it to the server and to its `--run` commands, so name secrets like `${ZYNCBASE_JWT_SECRET}` to get them for free in development.

```sh
export JWT_SECRET="$(openssl rand -hex 32)"     # 64 characters; HS256 needs at least 32 bytes
export TICKET_SECRET="$(openssl rand -hex 32)"
export SERVICE_SECRET="$(openssl rand -hex 32)" # shared with your app backend only
```

```json
{
  "authentication": {
    "jwt": { "secret": "${JWT_SECRET}" },
    "ticket": { "secret": "${TICKET_SECRET}" },
    "service": { "secret": "${SERVICE_SECRET}" }
  }
}
```

## Parsing and Validation

The root must be an object. A non-null section must have the documented object shape. Unknown properties in the root and in every section are rejected. A wrong non-null field type fails configuration loading, except `schema`: a value that is neither a string nor an object leaves the default schema path in effect. `null` acts like an omitted value, except `server.tls`, where it is invalid. Non-string entries in `authentication.session.claims` are ignored; non-string `security.allowedOrigins` entries fail. `dataDir` must be creatable and writable. Invalid ports, idle timeouts, origins, TLS pairs, enum values, and required nonzero limits stop startup.

## Related Reference Docs

- [Schema](./schema.md)
- [Authorization](./authorization.md)
- [Schema Migrations](./migrations.md)
- [Connection Management](./connection.md)
