# Schema Grammar

**Drivers**: [ADR-003](../architecture/adrs.md#adr-003-configuration-first-design-zero-zig), [ADR-011](../architecture/adrs.md#adr-011-data-ownership-and-namespace-tenancy), [ADR-012](../architecture/adrs.md#adr-012-typed-array-fields-as-canonical-sorted-sets), [Storage](./storage.md), [Query Grammar](./query-grammar.md)

This document defines the schema configuration format (`schema.json`), system table behavior, accepted metadata keys, and serialization layout for storage and wire communication.

---

## Source Files

| File | Responsibility |
|------|----------------|
| `src/schema/types.zig` | Defines table, field, array, index, and validation structure models. |
| `src/schema/parse.zig` | Deserializes `schema.json`, validates naming rules, and performs dependency validation. |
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

## Root Schema Properties

Schema configuration is rooted, not a bare table map:

| Key | Type | Required | Description |
|:---|:---:|:---:|:---|
| `version` | `string` | yes | Strict semantic version `X.Y.Z` (non-negative integers, no prefix or suffix). Anything else is `error.InvalidVersion`. Versions never decrease across deployments. A deployment with a migration-required change must raise the major version ([Schema Migrations](./schema-migrations.md#version-rules)). |
| `store` | `object` | yes | Map of table names to table definitions. |
| `presence` | `object` | no | User/shared presence field definitions. If omitted, a minimal implicit presence schema is synthesized. |
| `actions` | `object` | no | Map of action names to action definitions. If omitted, no actions exist. |
| `metadata` | `object` | no | Preserved schema metadata for operators/tools. |

`Config.schema` may be either an inline object with this shape or a string path to a JSON file with this shape.

---

## Table & Field Properties Reference

### Table Properties

| Key | Type | Default | Description |
|:---|:---:|:---|:---|
| `fields` | `object` | - | Map of field names to field definitions. |
| `required` | `array<string>` | `[]` | List of required field names (supports dot notation for nested fields). |
| `unique` | `array<array<string>>` | `[]` | Unique constraints as arrays of field paths (dot notation). A one-element inner array is a single-field constraint; multiple elements form one compound constraint. Formats back as an omitted property when empty. |
| `namespaced` | `boolean` | `true` | If `true`, rows are scoped to the active namespace. If `false`, rows are stored globally under namespace ID `0`. |

### Field Properties

| Key | Type | Default | Description |
|:---|:---:|:---|:---|
| `type` | `string` | - | **Required.** One of: `string`, `integer`, `number`, `boolean`, `bytes`, `array`, `object`. |
| `indexed` | `boolean` | `false` | Creates a database index for this column. Prohibited on `bytes` fields (`error.InvalidFieldDefinition`). Reference fields are indexed regardless of this setting. |
| `references` | `string` | `null` | Target table name for an immediately enforced foreign key to that table's `id`. Stored as `BLOB(16)` internally. The target must be global or in the same namespace ([rules](#metadata-and-reserved-validation-keywords)). |
| `onDelete` | `string` | `"restrict"` | Enforced delete rule: `set_null`, `cascade`, or `restrict`. `set_null` is invalid for required fields. |
| `items` | `string` | - | **Required for `array` type.** Primitive element type (e.g., `"string"`, `"integer"`). Cannot be `bytes` or `array`. |
| `fields` | `object` | - | **Required for `object` type.** Map of sub-fields (arbitrary nesting allowed). |
| `metadata` | `object` | `null` | Preserved field metadata for tooling and generated clients. |
| `enum`, `pattern`, `format`, `minLength`, `maxLength`, `minimum`, `maximum` | mixed | `null` | Validation constraints. `minLength` and `maxLength` apply to `string` (codepoint count) and `bytes` (byte count). Incompatible constraints are rejected at parse time. |

### Unique Constraint Validation Rules

`unique` is accepted only as a table-level key (never a field key). Parsing rules:

- Every outer item must be an array; empty inner arrays are rejected.
- Every component must be a string field path. Dots normalize through the same path rules as `required` (e.g. `"profile.handle"` resolves flattened field `profile__handle`).
- Each path must resolve to a stored user field in the same table. System fields (`id`, `namespace_id`, `owner_id`, `created_at`, `updated_at`) and `users.external_id` cannot be named.
- A field may not repeat within one constraint.
- The same field set may not appear in two constraints, even in a different order.
- Field order within a constraint is preserved because it controls SQLite index prefix usability.
- Constraints are allowed on optional, reference, and array fields. `bytes` fields are prohibited (`error.InvalidUniqueConstraint`). There is no field-level `"unique": true` alias.
- Malformed definitions fail schema startup with an internal error; no wire code is involved.

### Unique Equality Semantics

Equality is SQLite equality over the stored column representation: text stays case-sensitive under the default BINARY collation, compound constraints compare the complete ordered key, and arrays compare by their canonical encoded representation. Any constrained component may be `NULL`; SQLite permits multiple such rows, so present-and-unique requires `required`. No normalization, collation selection, partial predicate, or expression support exists in this version.

---

### Atomic Increment Eligibility

Atomic increments (ADR-023) are a store operation, not a schema key. A field is increment-eligible when it is `integer`, is not a system field, has no `enum` constraint, and does not participate in any table-level unique constraint. `minimum` and `maximum` are enforced by the writer's SQL guard. `number`, `bytes`, `array`, `text`, and `boolean` fields are rejected with `SCHEMA_VALIDATION_FAILED`.

## Supported Field Types

Every table is created as a SQLite `STRICT` table, so each column accepts only values of its declared storage type.

| JSON Type | SQLite Storage Type | Flattening Behavior | Description |
|:---|:---:|:---|:---|
| `string` | `TEXT` | Flat column | UTF-8 string value. |
| `integer` | `INTEGER` | Flat column | 64-bit signed integer value. |
| `number` | `REAL` | Flat column | 64-bit floating point value. |
| `boolean` | `INTEGER` | Flat column | Boolean value (stored as 0 or 1). |
| `bytes` | `BLOB` | Flat column | Raw binary data (MessagePack `bin`, `Uint8Array`). Constraints `minLength`/`maxLength` apply to byte count. Cannot be indexed or used in unique constraints. Store-only (prohibited in presence). |
| `array` | `BLOB` | Flat column | Persistent canonical sorted-set representation. |
| `object` | (None) | Flat columns | Parser-only container. Nested leaves are flattened using `__` separator. |

---

## System Table: `users`

The `users` collection is a special, hybrid system table:
- **Scope**: Defaults to `"namespaced": false` (stored globally under namespace ID `0`).
- **Implicit Columns**:
  - `id`: `BLOB(16)` UUIDv7 (Primary Key).
  - `external_id`: `TEXT` (maps external subjects/anonymous subjects).
  - `owner_id`: Always equal to `id`.
- **Single-Namespace Constraint**: If `users` is configured with `"namespaced": true`, the first `SetNamespace` binds the connection to a single namespace. Changing namespaces is rejected with `NAMESPACE_SWITCH_REJECTED`.
- **Identity Resolver**: Creating a scoped session auto-upserts the identity mapping, generating a UUIDv7 user row if missing.

```json
{
  "version": "1.0.0",
  "store": {
    "users": {
      "namespaced": false,
      "fields": {}
    }
  }
}
```

---

## Naming & Storage Invariants

- **Table/Field Identifiers**: Must match `[A-Za-z][A-Za-z0-9_]*`.
- **Flat Mapping**: Nested objects are flattened into database columns using double-underscore `__` separators (e.g., `profile__userId`).
- **Reserved Prefixes**: Namespaces starting with `_zync_` are reserved for internal database systems. Identifier keys must not contain `__`.
- **Built-in Columns**: Every table implicitly includes `id` (`BLOB(16)`), `namespace_id` (`INTEGER`), `owner_id` (`BLOB(16)`), `created_at` (`INTEGER` Unix microseconds), and `updated_at` (`INTEGER` Unix microseconds). `created_at` is immutable, indexed, and unique across its table; `updated_at` is neither unique nor guaranteed monotonic.
- **Field Limit**: Each table supports a maximum of 1024 fields (including flattened nested fields, excluding system columns).
- **Reserved Index Name Prefixes**: ZyncBase-managed indexes are named `idx__<table>__...` and `uidx__<table>__...`. The double-underscore table boundary is unambiguous because declared identifiers cannot contain `__`. These prefixes are reserved per table; migration reconciliation may drop and recreate any matching index. Unrelated manual index names are left untouched.

---

## Typed Arrays (Canonical Sorted Sets)

- Fields of type `array` require a primitive type declaration via `items`.
- Nested arrays or nested objects within arrays are prohibited.
- Arrays are serialized and stored as unique, sorted arrays. Reads return this canonical representation.

---

## Presence Schema

### Presence Root

| Key | Type | Description |
|:---|:---:|:---|
| `user` | `object` | Map of presence fields owned per connected user. |
| `shared` | `object` | Map of namespace-level shared presence fields. |

The presence root is closed: any key other than `user` or `shared` fails schema startup. Presence object fields accept only `type` and `fields`; primitive fields accept only `type` plus the supported validation constraints. Store-only properties (`indexed`, `references`, `onDelete`, `items`, and `metadata`) and `required` are rejected. Presence fields are always optional because writes are sparse merges.

### Implicit Presence Schema Layout

If `presence` is omitted from `schema.json`, the server synthesizes the following layout:

```json
{
  "presence": {
    "user": {
      "status": { "type": "string" }
    },
    "shared": {}
  }
}
```

### Wire Index Derivation

At boot, the server flattens presence definitions to index arrays sent to clients via `SchemaSync`:

| Phase | Target | Iteration / Rule | Output |
|:---|:---|:---|:---|
| **Phase 1** | `presence.user` | Recursively iterates keys in definition order. Object sub-fields are joined with `__`. | Array `presenceUserFields[]`. (Position = Wire Index). |
| **Phase 2** | `presence.shared` | Recursively iterates keys in definition order. Object sub-fields are joined with `__`. | Array `presenceSharedFields[]`. (Position = Wire Index). |

---

## Actions Schema

Actions are declared under the top-level `actions` key as a map of action names to definitions. Action names follow the same identifier grammar as tables (`[A-Za-z][A-Za-z0-9_]*`). Each action definition is closed: the accepted keys are `params`, `required`, `returns`, `scope`, and `claims`.

| Key | Type | Required | Description |
|:---|:---:|:---:|:---|
| `params` | `object` | no | Map of parameter field definitions. Omitted or `{}` means no parameters. |
| `required` | `array<string>` | no | Required parameter paths (dot notation, same path rules as table `required`). Every path must resolve to a declared param; otherwise startup fails. |
| `returns` | `object \| null` | no | Output field definitions for synchronous actions. `null` or omitted declares an asynchronous action. All declared return fields must be present in a successful reply. |
| `scope` | `string` | no | `"store"` (default) or `"presence"`. Selects the namespace scope that resolves the action's namespace and user identity. |
| `claims` | `array<string>` | no | Session variable names (the names `$session.<field>` resolves, as configured by `authentication.session.claims`) projected into the worker's `ActionContext.claims` when the call is forwarded. Omitted or `[]` projects nothing. Every entry must be a non-empty unique string; the list is not validated against the claims configuration (a name that is never mapped simply never appears). |

- `params` and `returns` use the field grammar: primitives accept `type` plus validation constraints; `object` fields accept `type` and `fields` (arbitrary nesting, flattened with `__`); `array` fields require `items`. Store-only properties (`indexed`, `references`, `onDelete`, `unique`, `metadata`) are rejected because actions are never persisted.
- Each of `params` and `returns` supports at most 500 flat fields.
- The server flattens both dictionaries into per-action index arrays delivered through `SchemaSync` (wire layout owned by [Wire Protocol](./wire-protocol.md)).
- Input params are validated before forwarding and return payloads before delivery, both using `SCHEMA_VALIDATION_FAILED` on failure.

---

## Metadata and Reserved Validation Keywords

`metadata` objects are preserved at schema, table, and store-field boundaries for generated clients and operator tooling.

The parser validates and stores `enum`, `pattern`, `format`, `minLength`, `maxLength`, `minimum`, and `maximum`. Store and presence writes enforce these constraints before accepting the operation.

Reference values may be `null` when the field is optional. Non-null values must identify an existing row in the referenced table; failed writes and restricted deletes use the public `SCHEMA_VALIDATION_FAILED` error contract. References never cross tenants. A namespaced table may reference a global (`"namespaced": false`) table, or a namespaced table whose row is in the writer's namespace. A reference to a row in another namespace fails exactly like a missing row, so it reveals nothing about other namespaces. A global table may only reference global tables; referencing a namespaced table fails schema load with `error.CrossNamespaceReference`. Migration verification rejects a stored reference that resolves only in another namespace with the same failure as a missing reference. Foreign keys are immediate, so a batch must create a parent before a child that references it. `ON UPDATE` actions and deferred constraints are not supported.

---

## Related Specifications

- [Error Taxonomy](./error-taxonomy.md)
- [Storage](./storage.md)
- [Query Grammar](./query-grammar.md)
