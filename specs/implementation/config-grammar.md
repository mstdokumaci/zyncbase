# Configuration Grammar

**Drivers**: [ADR-003](../architecture/adrs.md#adr-003-configuration-first-design-zero-zig), [Security](./security.md), [Memory Strategy](./memory-strategy.md)

This document defines the schema, properties, and constraints for the server runtime configuration (`zyncbase-config.json`).

---

## Source Files

| File | Responsibility |
|------|----------------|
| `src/config/state.zig` | Configuration types: `Config`, `ServerConfig`, `AuthConfig`, `SecurityConfig`, `LoggingConfig`, `PerformanceConfig`, `StorageConfig`. |
| `src/config/loader.zig` | Loads JSON configuration files, expands environment variables in strings, applies defaults, and validates settings. |
| `src/config/loader_test.zig` | Verifies default values, validation ranges, and environment replacements. |

## Important Types

| Type | Dependencies | Responsibility |
|------|--------------|----------------|
| `Config` | `ServerConfig`, `AuthConfig`, `SecurityConfig`, `LoggingConfig`, `PerformanceConfig`, `StorageConfig` | Root configuration structure representing the complete JSON layout. |
| `ServerConfig` | none | Host, port, WebSocket idle timeout, and interface binding parameters. |
| `AuthConfig` | `jwt`, `ticket`, `anonymous`, `session` config keys | JWT validation, ticket exchange, anonymous-auth, projected claims, and token grace periods. |
| `SecurityConfig` | none | Allowed origins, rate limiting bounds, message caps, and violation thresholds. |
| `LoggingConfig` | none | Output format (JSON/text) and minimum log level threshold. |
| `PerformanceConfig` | none | Ring buffer sizes, SQL statement cache capacities, and write-batching parameters. |
| `StorageConfig` | none | SQLite durability mode (`synchronous`). |

---

## Configuration Property Reference

### Root Level Settings

| Key | Type | Default | Description / Validation |
|:---|:---:|:---|:---|
| `server` | `object` | `{}` | Network and port settings object. |
| `authentication` | `object` | `{}` | Token settings object. |
| `security` | `object` | `{}` | Access control and rate limits object. |
| `logging` | `object` | `{}` | Log verbosity and format settings object. |
| `performance` | `object` | `{}` | Internal tuning configurations object. |
| `storage` | `object` | `{}` | Durability settings object. |
| `dataDir` | `string` | `"./data"` | Directory path for persistence (SQLite, WAL). Supports env expansion. |
| `schema` | `string \| object` | `"./schema.json"` | Path to schema JSON or inline schema object. If missing, runs with users-only schema. |
| `authorization` | `string` | `null` | Path to `authorization.json` file. If missing, runs with playground default. |
| `migrations` | `object` | `{}` | Schema migration settings. See below. |

### `server` Settings

| Key | Type | Default | Description |
|:---|:---:|:---|:---|
| `port` | `number` | `3000` | Port to bind (1-65535). |
| `host` | `string` | `"0.0.0.0"` | Bind address host interface. |
| `idleTimeoutSeconds` | `integer` | `15` | Total WebSocket idle timeout in seconds (2-239) → `ServerConfig.idle_timeout_seconds`. |
| `tls` | `object \| null` | `null` | TLS settings object. Semantics owned by [Server configuration](../api-design/configuration.md#server); this section only maps fields to loader types. |

### `server.tls` Settings

| Key | Type | Default | Description |
|:---|:---:|:---|:---|
| `certFile` | `string` | — | PEM certificate-chain path → `ServerConfig.tls_cert_file`. Supports env expansion. |
| `keyFile` | `string` | — | PEM private-key path → `ServerConfig.tls_key_file`. Supports env expansion. |

Loader (`src/config/loader.zig`) requires both keys together, both non-empty; otherwise `error.InvalidTlsConfig`.

### `authentication.jwt` Settings

| Key | Type | Default | Description |
|:---|:---:|:---|:---|
| `secret` | `string` | `null` | Key for HMAC tokens (`HS256`, `HS384`, `HS512`). Supports env variables. |
| `algorithm` | `string` | `"HS256"` | Supported signature checking: `HS256`, `HS384`, `HS512`, `RS256`. |
| `issuer` | `string` | `null` | Validates `iss` claim on incoming JWTs if specified. |
| `audience` | `string` | `null` | Validates `aud` claim on incoming JWTs if specified. |
| `jwksUrl` | `string` | `null` | JWKS endpoint used by RSA validation and periodic refresh. |
| `subjectClaim` | `string` | `"sub"` | Claim used as the external subject. |

### `authentication.ticket` Settings

| Key | Type | Default | Description |
|:---|:---:|:---|:---|
| `secret` | `string` | `null` | 32-byte ticket signing secret. If omitted, a runtime secret is generated. |
| `ttlSeconds` | `number` | `60` | Short-lived WebSocket ticket lifetime. Must be greater than 0. |

### `authentication.anonymous` Settings

| Key | Type | Default | Description |
|:---|:---:|:---|:---|
| `enabled` | `boolean` | `false` | Allows anonymous subjects through the HTTP ticket exchange. |
| `subjectPrefix` | `string` | `"anon:"` | Required prefix for anonymous subjects. |

### `authentication.session` Settings

| Key | Type | Default | Description |
|:---|:---:|:---|:---|
| `claims` | `object<string,string>` | `{}` | Maps JWT claim names to `$session` variable names. |
| `tokenGracePeriodSeconds` | `number` | `30` | Refresh window opened when a token expires. The client is notified and may replace the token in place; the WebSocket closes only if no valid replacement arrives within the window. |

### `security` Settings

| Key | Type | Default | Description |
|:---|:---:|:---|:---|
| `allowedOrigins` | `array<string>` | `[]` | Exact browser origins (`http(s)://host[:port]`) allowed to request tickets and open WebSockets; matched case-insensitively. No path, trailing slash or `*`: a malformed entry fails startup with `error.InvalidAllowedOrigin`. Requests without an `Origin` header are always allowed. |
| `allowLocalhost` | `boolean` | `true` | Also allows `http`/`https` origins on `localhost`, `127.0.0.1` and `[::1]`, on any port. |
| `maxMessagesPerSecond` | `number` | `100` | Hard cap on messages allowed per connection per second. |
| `maxConnections` | `number` | `100000` | Hard cap on global simultaneous active connections. |
| `maxSubscriptions` | `number` | `1000000` | Cap on store subscriptions across all connections. Must be greater than 0. Over-limit subscribes fail with `RESOURCE_EXHAUSTED`. |
| `maxMessageSize` | `number` | `1048576` | Hard cap on single WebSocket message payload size (in bytes). |
| `maxQueryResponseSize` | `number` | `8388608` | Hard cap on a single store read response frame (in bytes). Over-limit reads fail with `RESPONSE_TOO_LARGE`. |
| `violationThreshold` | `number` | `10` | Number of security violations before triggering temporary IP ban. |

### `logging` Settings

| Key | Type | Default | Description |
|:---|:---:|:---|:---|
| `level` | `string` | `"info"` | Log level output cutoff: `debug`, `info`, `warn`, `error`. |
| `format` | `string` | `"json"` | Console output serialization: `json` or `text`. |

### `performance` Settings

| Key | Type | Default | Description |
|:---|:---:|:---|:---|
| `messageBufferSize` | `number` | `1000` | Capacity size of message-routing ring buffers. |
| `batchWrites` | `boolean` | `true` | Enables grouping multiple writes into single database transactions. |
| `batchSize` | `number` | `500` | Max number of writes processed in a single transaction. |
| `batchTimeout` | `number` | `8` | Write batch window collection delay timeout (in ms). |
| `presenceBatchTimeoutMs` | `number` | `8` | Max age of a pending presence broadcast before it is flushed (in ms). `0` flushes after every processed presence op. |
| `presenceBatchMaxUpdates` | `number` | `512` | Max pending presence updates coalesced into a single broadcast. `0` disables the cap; the age window still applies. |
| `statementCacheSize` | `number` | `100` | Max number of prepared statements cached per SQLite connection. |

### `storage` Settings

| Key | Type | Default | Description |
|:---|:---:|:---|:---|
| `synchronous` | `string` | `"full"` | SQLite durability mode. `full` fsyncs each write batch; `normal` may roll back recent commits on power loss. Invalid values fail startup with `error.InvalidSynchronousMode`. |

### `migrations` Settings

| Key | Type | Default | Description |
|:---|:---:|:---|:---|
| `dir` | `string` | `<directory of the schema file>/migrations`, or `"./migrations"` for an inline schema | Directory of migration folders → `MigrationsConfig.dir`. Relative paths resolve against the working directory. A missing directory means no migrations. Supports env expansion. |
| `snapshot` | `boolean` | `true` | Write a verified pre-migration snapshot before applying a pending developer migration → `MigrationsConfig.snapshot`. See [Schema Migrations](./schema-migrations.md#snapshot-and-rollback). |

---

## Configuration Invariants

- **Format**: Valid JSON.
- **Strictness**: Config loading is permissive; unknown top-level and section keys are ignored by the loader helpers rather than rejected.
- **Unit Defaults**: All duration/timeout parameters are parsed in milliseconds unless explicitly noted.
- **Variable Substitution**: String values support environment variable injection via `${VAR_NAME}` syntax.

---

## Validation & Failure Behavior

Validation checks occur during server bootstrap in `validateConfig`:
- Port range checks (1-65535).
- Capacity, buffer size, and batch boundary checks (must be > 0).
- Directory write capability checks on `dataDir`.
- Missing config file path loads defaults. Missing schema file falls back to the implicit users-only schema. A configured authorization file must be readable; if omitted, the implicit playground rules are used.
- Specific config error codes are detailed in [Error Taxonomy](./error-taxonomy.md).

---

## Related Specifications

- [Security](./security.md)
- [Error Taxonomy](./error-taxonomy.md)
- [Auth System](./auth-system.md)
