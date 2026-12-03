# Schema Migrations

**Drivers**: [ADR-024](../architecture/adrs.md#adr-024-developer-owned-schema-migrations), [ADR-021](../architecture/adrs.md#adr-021-namespace-scoped-user-unique-constraints), [ADR-005](../architecture/adrs.md#adr-005-sqlite-as-the-storage-engine), [Storage](./storage.md), [Schema Grammar](./schema-grammar.md), [Backup & Restore](./backup-restore.md)

This document maps schema migration behavior to source files and internal types. The user-facing workflow and guarantees live in [API Schema Migrations](../api-design/schema-migrations.md).

The implementation owns DDL generation and executes developer SQL during startup.

---

## Source Files

| File | Responsibility |
|------|----------------|
| `src/schema/canonical.zig` | Whitespace-free schema JSON (key order preserved) and its SHA-256 hash. |
| `src/schema/version.zig` | Strict `X.Y.Z` parsing and ordering. |
| `src/schema/diff.zig` | Pure logical diff of two schemas and per-change classification. |
| `src/migration/state.zig` | `_zync_schema` and `_zync_migrations`: reading the applied snapshot, writing the snapshot and ledger rows. |
| `src/migration/catalog.zig` | SQLite introspection and comparison with the layout a schema implies; reserved managed-index names. |
| `src/migration/source.zig` | Loads and validates the migrations directory. |
| `src/migration/target.zig` | Loads the target schema from configuration; shared by the server and the CLI. |
| `src/migration/step.zig` | Executes one step: staging, fill, row guard, indexes, validation, catalog check, persistence. |
| `src/migration/sql_runner.zig` | Splits, pre-checks and runs `migration.sql` under the authorizer; records the set of written tables. |
| `src/migration/functions.zig` | `zync_*` helper SQL functions for migration connections. |
| `src/migration/validate.zig` | Row validation against the target schema. |
| `src/diagnostics.zig` | Owned, line-oriented diagnostics for startup and CLI reporting; shared with config, schema, and authorization loading. |
| `src/migration/startup.zig` | Public entry point used by the server, `migrate apply`, and test helpers. Builds the run (history checks, bridge, migration and final steps, version rules) and executes it. |
| `src/migration/scaffold.zig` | Generates `migration.sql` scaffolds from a diff. |
| `src/migration/cli.zig` | `migrate status`, `new`, `check` and `apply`. |
| `src/backup.zig` | `snapshotHeld` pre-migration snapshot and `reset`. |
| `src/sql/ddl.zig` | STRICT table DDL, managed index DDL, `ADD COLUMN` DDL. |

## Important Types

| Type | Dependencies | Responsibility |
|------|--------------|----------------|
| `Target` | `Schema`, minified JSON | The schema to reach, plus the text stored as its snapshot. |
| `SchemaDiff` / `Change` | two `Schema` values | Table and field changes, each with a bucket and a physical action. |
| `Bucket` | — | `auto`, `checked`, `migration_required`. |
| `Migration` | `Schema` (before/after), SQL bytes | One loaded migration folder, with hashes. |
| `Run` / `Step` | `SchemaDiff`, optional `Migration` | Ordered transitions executed in one transaction. |
| `Report` | — | Per-step tables, rows before/after/dropped, and durations. |
| `Diagnostics` | allocator | Human-readable lines attached to a returned error. |

---

## Applied Schema Snapshot

System tables. All are STRICT, and all use the reserved `_zync_` prefix:

| Table | Columns | Notes |
|---|---|---|
| `_zync_namespaces` | `id INTEGER PRIMARY KEY`, `name TEXT NOT NULL UNIQUE` | Created by `StorageEngine.init`. |
| `_zync_schema` | `id` (always 1), `layout`, `version`, `hash`, `schema`, `applied_at` (µs) | One row. `schema` is the minified schema JSON. `layout` is the physical layout generation (1). |
| `_zync_migrations` | `id`, `mode` (`applied`/`baseline`), `before_version`, `after_version`, `after_hash`, `sql_hash`, `batch_first`, `applied_at` | One row per migration folder known to this database. `batch_first` names the first migration applied in the same run. |

Schema identity:
- `minify(json)` parses the JSON and writes it back compactly. Object key order and array order are preserved, because table, field and action order define wire indexes (ADR-009).
- `hash` is `"sha256:" ++ hex(sha256(minify(json)))`.
- Whitespace never changes the hash. An edit that only spells out a default value changes the hash but produces a run that only rewrites the snapshot.
- Every stored snapshot must stay parseable by later binaries. A grammar change that breaks this must ship a snapshot upgrade together with a `layout` bump. Unknown `layout` values are refused.

---

## Startup Procedure

`migration.startup.run` runs during the setup window:
- `server.zig` holds the exclusive `DataLock`.
- `StorageEngine` is in `.setup`.
- No worker thread exists yet.

1. Load and validate the migrations directory.
2. Read the database state:
   - **Fresh database:** there is no `_zync_schema` and no tables other than `_zync_*` and `sqlite_*`. The run is one auto step from the empty schema to the target, and every migration found is recorded as `baseline`.
   - **Unrecognized database:** there is no `_zync_schema`, but other tables exist. The run returns `error.UnrecognizedDatabase`.
   - **Otherwise:**
     - Parse the applied snapshot and check `layout`.
     - Compare the catalog with the applied layout. Column, foreign-key or STRICT drift returns `error.SchemaDriftDetected`. Managed-index drift is repaired in the first step.
3. History:
   - An applied (not baseline) migration whose folder still exists must match `after_hash` and `sql_hash`. Otherwise the run returns `error.AppliedMigrationModified`.
   - A pending folder that sorts before the newest ledger entry returns `error.MigrationOutOfOrder`.
   - Deleting applied folders is allowed.
4. Plan. Start from the applied schema. For each pending migration:
   - If the current hash differs from the migration's `before`, add an auto bridge step. The bridge must not contain migration-required changes; if it does, the run returns `error.MigrationBaseMismatch`.
   - Add the migration step.

   Then:
   - Add a final auto step if the result differs from the target. A migration-required change in it returns `error.MigrationRequired`.
   - Apply the version rules.
   - With no steps and no index drift, the run writes nothing.
5. If a migration step is pending, `migrations.snapshot` is true, and the database is on disk, write the pre-migration snapshot.
6. Set `PRAGMA foreign_keys = OFF` and `PRAGMA legacy_alter_table = ON`, then run every step inside one `BEGIN IMMEDIATE` transaction.
7. Run `PRAGMA foreign_key_check`, then `COMMIT`.
8. Restore both pragmas on every path.
9. After a run that rebuilt tables, run `PRAGMA wal_checkpoint(TRUNCATE)`.
10. Log one line per step. `StorageEngine.start()` then continues as described in [Storage](./storage.md).

Any failure rolls back the whole run. The database is left exactly as it was, so the previous release can still start against it.

## Step Execution

| Table state | Staging | Fill | After the fill |
|---|---|---|---|
| created | `CREATE TABLE … STRICT` without indexes | none (developer may insert) | managed indexes |
| rebuilt | drop its managed indexes; `ALTER TABLE t RENAME TO _zync_prev_t`; create `t` without indexes | generated `INSERT … SELECT` or developer SQL | row guard; drop prev; managed indexes |
| removed | drop its managed indexes; rename to prev | developer moves or deletes rows | row guard (prev must be empty); drop prev |
| altered | `ALTER TABLE t ADD COLUMN …` (type, `CHECK`, `REFERENCES`) | developer may update | reconcile managed indexes |
| unchanged | none | developer may update | none |

Each step then runs row validation and a catalog check against its target layout, and writes `_zync_schema`. A migration step also inserts its ledger row.

- Renaming requires `legacy_alter_table = ON`. Without it, SQLite rewrites child foreign keys to reference `_zync_prev_t`.
- The primary-key autoindex follows a rename. Managed indexes keep their names and are dropped before the target creates its own.
- A generated fill copies:
  - the system columns (`id`, `namespace_id`, `owner_id`, `external_id` on `users`, `created_at`, `updated_at`)
  - every user field present on both sides
- Before an auto step fills a table:
  - A required field added to a populated table returns `error.RequiredFieldNeedsValues`.
  - Existing NULLs for a newly required field return `error.DataValidationFailed`.
- Unique index failures report up to five duplicate groups.
- If a target name already exists as an unmanaged table, the run returns `error.UnmanagedTableConflict`.

---

## Diagnostics

Startup diagnostics are logged one record per line. They are separate from SDK errors documented in [API Error Handling](../api-design/error-handling.md).

| Error | Meaning |
|---|---|
| `UnrecognizedDatabase` | Tables exist without a ZyncBase schema record. |
| `UnsupportedLayout` | The stored `layout` is unknown to this binary. |
| `SchemaDriftDetected` | The catalog differs from the applied snapshot in columns, foreign keys or STRICT mode. |
| `SchemaVersionDowngrade` | A version decreases along the run. |
| `MajorVersionBumpRequired` | The run contains a migration-required change without a major version bump. |
| `MigrationRequired` | The final step contains a migration-required change. |
| `MigrationBaseMismatch` | The bridge to a migration's `before` would need a migration. |
| `MigrationOutOfOrder` | A pending migration sorts before an applied one. |
| `AppliedMigrationModified` | An applied migration's files changed. |
| `InvalidMigration` | Malformed folder name, contents, or JSON. |
| `MigrationSqlRejected` | The pre-pass found `zync_todo`, authorizer violations, or a syntax error. |
| `MigrationSqlFailed` | A statement failed while running. |
| `RowsNotCarriedOver` | The row guard failed. |
| `RequiredFieldNeedsValues` | An auto step adds a required field to a populated table. |
| `DataValidationFailed` | Row validation failed. |
| `UnmanagedTableConflict` | A target table name is taken by an unmanaged table. |
| `SnapshotFailed` | The pre-migration snapshot could not be written. |

---

## Internal Invariants

- Migration SQL uses the setup connection, never the runtime writer connection.
- The authorizer and helper functions are removed before the runtime writer starts.
- Managed DDL flows through `sql/ddl.zig`.

---

## Related Specifications

- [Storage](./storage.md)
- [Schema Grammar](./schema-grammar.md)
- [Config Grammar](./config-grammar.md)
- [Backup & Restore](./backup-restore.md)
- [API Schema Migrations](../api-design/schema-migrations.md)
