# Configuration Grammar

**Drivers**: [ADR-003](../architecture/adrs.md#adr-003-configuration-first-design-zero-zig), [Security](./security.md), [Memory Strategy](./memory-strategy.md)

This document maps configuration loading and validation to the implementation. Public settings and defaults are documented in [Server Configuration](../api-design/configuration.md).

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

## Load Path

With a config file present, `ConfigLoader.load` parses JSON, builds a `Config` from defaults and recognized sections, then calls `validateConfig`. A missing file returns defaults. `state.zig` owns the destination types and defaults; `loader.zig` owns parsing and startup checks. Accepted keys and their behavior live in [Server Configuration](../api-design/configuration.md).

---

## Related Specifications

- [Server Configuration](../api-design/configuration.md) — Public settings and defaults.

- [Security](./security.md)
- [Error Taxonomy](./error-taxonomy.md)
- [Auth System](./auth-system.md)
