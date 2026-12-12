# Schema Parsing and Indexing

Public schema syntax and validation rules live in [API Schema](../../docs/reference/schema.md). This document maps parsed schema data to the internal types, storage layout, and presence indexes.

## Source Files

| File | Responsibility |
|------|----------------|
| `src/schema/types.zig` | Defines table, field, array, index, and validation structure models. |
| `src/schema/parse.zig` | Deserializes `schema.json`, validates naming rules, and performs dependency validation. Errors follow [Configuration Grammar](./config-grammar.md#error-reporting) and print flattened names in dotted form. |
| `src/schema/canonical.zig` | Whitespace-free schema JSON with source key order and its SHA-256 identity hash, stored as the applied schema snapshot. |
| `src/schema/version.zig` | Strict `X.Y.Z` schema version parsing and ordering. |
| `src/schema/diff.zig` | Logical diff and change classification between two schemas. See [Schema Migrations](./schema-migrations.md). |
| `src/schema/system.zig` | Injects implicit system tables (e.g. `users`) and implicit presence models. |
| `src/schema/index.zig` | Builds dense table/field lookup maps used by storage and wire dictionaries. |
| `src/schema/field_path.zig` | Normalizes dotted paths and nested field names to flat column names. |
| `src/sql/ddl.zig` | Translates parsed schema state into relational SQLite `CREATE TABLE` and `CREATE INDEX` queries. |
| `src/sql/build.zig`, `src/sql/buf.zig` | SQL fragment builders and quoting helpers shared by storage. |

## Important Types

| Type | Dependencies | Responsibility |
|------|--------------|----------------|
| `Schema` | `Table` map, `PresenceSchema` | Root runtime schema context. |
| `Table` | `Field` map, `UniqueConstraint` list, required field list | Metadata for a persistent collection (e.g. `namespaced` state). |
| `Field` | type enum, metadata | Metadata for a table column, foreign keys, array element type, and indices. |
| `UniqueConstraint` | user-field indexes | One declared unique constraint; stores indexes into `Table.userFields()` in schema order and owns its allocation. Constraint metadata never changes canonical field order or wire dictionary indexes. |
| `PresenceSchema` | user field map, shared field map | Typed ephemeral presence layout definitions. |
| `SchemaIndex` | table and field maps | Dense lookup structure used by integer wire routing and query parsing. |

---

## Presence Index Derivation

At startup, the server builds ordered field indexes for each presence tier. The wire message shape is documented in [Wire Protocol](./wire-protocol.md).

| Phase | Target | Iteration / Rule | Output |
|:---|:---|:---|:---|
| **Phase 1** | `presence.user` | Recursively iterates keys in definition order. Object sub-fields are joined with `__`. | Array `presenceUserFields[]`. (Position = Wire Index). |
| **Phase 2** | `presence.shared` | Recursively iterates keys in definition order. Object sub-fields are joined with `__`. | Array `presenceSharedFields[]`. (Position = Wire Index). |

---

## Column Lowering

ZyncBase flattens nested objects into column names using a double underscore (`__`) separator. This enables standard SQL queries while maintaining a document-like structure for the client.

```sql
CREATE TABLE users (
    id BLOB NOT NULL CHECK(length(id) = 16),
    namespace_id INTEGER NOT NULL, -- 0 for the default global users collection
    owner_id BLOB NOT NULL CHECK(length(owner_id) = 16), -- equal to id for users
    external_id TEXT NOT NULL,
    name TEXT NOT NULL,
    email TEXT NOT NULL,
    preferences__notifications__email INTEGER, -- Boolean stored as int
    preferences__notifications__browser INTEGER,
    preferences__theme TEXT,
    roles BLOB,  -- canonical array storage
    created_at INTEGER NOT NULL,
    updated_at INTEGER NOT NULL,
    PRIMARY KEY (id)
) STRICT;

CREATE UNIQUE INDEX uidx__users__identity ON users(namespace_id, external_id);
CREATE UNIQUE INDEX uidx__users__created_at ON users(created_at);
```

`id` is the primary key by itself. It is expected to be unique across the whole collection/table; `namespace_id` scopes visibility and identity-provider lookup, but it does not permit duplicate document IDs in different namespaces.

## Related Specifications

- [API Schema](../../docs/reference/schema.md)
- [Wire Protocol](./wire-protocol.md)
- [Schema Migrations](./schema-migrations.md)
