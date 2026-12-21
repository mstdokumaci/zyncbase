# Configuration Grammar

**Drivers**: [ADR-003](../architecture/adrs.md#adr-003-configuration-first-design-zero-zig), [Security](./security.md), [Memory Strategy](./memory-strategy.md)

This document maps configuration loading and validation to the implementation. Public settings and defaults are documented in [Server Configuration](../../docs/reference/configuration.md).

---

## Source Files

| File | Responsibility |
|------|----------------|
| `src/config/state.zig` | Configuration types: `Config`, `ServerConfig`, `AuthConfig`, `SecurityConfig`, `LoggingConfig`, `PerformanceConfig`, `StorageConfig`. |
| `src/config/loader.zig` | Loads JSON configuration files, expands environment variables in parsed string values, applies defaults, rejects unknown keys per section, and validates settings. |
| `src/config/loader_test.zig` | Verifies default values, validation ranges, environment replacements, and error messages. |
| `src/json/read.zig` | Typed JSON field readers and `parseValue`; each records the offending key, or the line and column of invalid JSON, in a `Diagnostics`. |
| `src/diagnostics.zig` | Owned error lines; `logFor` prefixes them with the file name. Shared with schema, authorization, and migration loading. |

## Important Types

| Type | Dependencies | Responsibility |
|------|--------------|----------------|
| `Config` | `ServerConfig`, `AuthConfig`, `SecurityConfig`, `LoggingConfig`, `PerformanceConfig`, `StorageConfig` | Root configuration structure representing the complete JSON layout. |
| `ServerConfig` | none | Host, port, WebSocket idle timeout, and interface binding parameters. |
| `AuthConfig` | `jwt`, `ticket`, `service`, `google`, `anonymous`, `session` config keys | User-token, service-token, and Google OIDC login validation, ticket exchange, anonymous-auth, projected claims, and token grace periods. |
| `SecurityConfig` | none | Allowed origins, rate limiting bounds, message caps, and violation thresholds. |
| `LoggingConfig` | none | Output format (JSON/text) and minimum log level threshold. |
| `PerformanceConfig` | none | Ring buffer sizes, SQL statement cache capacities, and write-batching parameters. |
| `StorageConfig` | none | SQLite durability mode (`synchronous`). |

---

## Load Path

With a config file present, `ConfigLoader.load` parses JSON, substitutes `${NAME}` in string values (so parse errors point at the file as written and values need no escaping), builds a `Config` from defaults and recognized sections, resolves relative paths (defaults included) against the file's directory in `resolvePaths`, then calls `validateConfig`, so validation errors name the resolved paths. A missing file returns defaults relative to the working directory. `state.zig` owns the destination types and defaults; `loader.zig` owns parsing and startup checks. Accepted keys and their behavior live in [Server Configuration](../../docs/reference/configuration.md). `validateConfig` creates `dataDir` last, so a rejected config leaves nothing on disk.

## Error Reporting

Startup errors log as `<file>: <problem>`, or `<file>:<line>:<column>: invalid JSON`, before the error name. Loaders record lines in a `Diagnostics` and the caller adds the file label with `logFor`; secret values are never included. `ConfigLoader.loadWithDiagnostics`, `initFromJsonWithDiagnostics` in `src/schema/parse.zig`, and the `diag` field of authorization `LoadOptions` return the lines instead of logging them, which tests use because the test runner fails on error-level logs.

---

## Related Specifications

- [Server Configuration](../../docs/reference/configuration.md): Public settings and defaults.

- [Security](./security.md)
- [Error Taxonomy](./error-taxonomy.md)
- [Auth System](./auth-system.md)
