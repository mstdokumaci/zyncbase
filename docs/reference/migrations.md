---
title: Schema Migrations
description: Generated SQLite DDL, startup change buckets, migration folder rules, SQL helpers, and CLI commands.
---

# Schema Migrations

This document describes the schema migration workflow available to ZyncBase users. ZyncBase generates managed table DDL. Migration SQL moves data between schema versions.

## Overview

ZyncBase creates and evolves managed tables from `schema.json`; it generates the DDL. When a change can lose or reinterpret stored data, write a migration that moves or transforms the data. ZyncBase prepares the tables, runs the SQL, checks the result, and commits the new schema in one startup transaction.

This document owns the public migration workflow and its guarantees.

### Generated tables

From this schema:

```json
{
  "version": "1.0.0",
  "store": {
    "tasks": {
      "fields": {
        "title": { "type": "string" },
        "status": { "type": "string", "indexed": true },
        "priority": { "type": "integer" }
      }
    }
  }
}
```

ZyncBase generates:

```sql
CREATE TABLE "tasks" (
  "id" BLOB NOT NULL CHECK(length("id") = 16),
  "namespace_id" INTEGER NOT NULL,
  "owner_id" BLOB NOT NULL CHECK(length("owner_id") = 16),
  "title" TEXT,
  "status" TEXT,
  "priority" INTEGER,
  "created_at" INTEGER NOT NULL,
  "updated_at" INTEGER NOT NULL,
  PRIMARY KEY ("id")
) STRICT;
CREATE INDEX "idx__tasks__namespace" ON "tasks"("namespace_id", "created_at");
CREATE INDEX "idx__tasks__owner" ON "tasks"("owner_id");
CREATE UNIQUE INDEX "uidx__tasks__created_at" ON "tasks"("created_at");
CREATE INDEX "idx__tasks__field__status" ON "tasks"("status");
```

The primary key is `id`, not `(namespace_id, id)`. Namespace-aware tables still require document IDs that are unique across the whole collection; reusing one from another namespace fails with `UNIQUE_CONSTRAINT_VIOLATED`. That keeps references, cursors, and SDK addressing single-key. Tables are `STRICT`: a value that can't be stored in a column's type fails the statement that wrote it.

### What happens at startup

The database remembers the schema it was last migrated to. At startup, ZyncBase compares it with `schema.json` field by field and puts every difference into one of three buckets:

| Bucket | Examples | What happens |
|---|---|---|
| Auto | Add a table, add an optional field, change `indexed`, remove a unique constraint, make a field optional, change `onDelete`, relax a constraint | Applied automatically. |
| Checked | Add a unique constraint, add a required field, make a field required, point a reference at another table, tighten `enum`/`pattern`/`format`/lengths/ranges | Applied automatically if the existing data complies. Otherwise startup stops and shows counts and sample IDs. Fix the data with a migration. |
| Migration required | Remove a field or table, change a field's type (including adding or removing `references` and changing array `items`), change `namespaced` | Startup refuses until a migration exists. The schema's major version must go up. |

Renaming is a removal plus an addition, so it needs a migration.

```
Cannot start: schema.json needs a migration.
  applied 1.4.0 (sha256:3f9a…), target 2.0.0 (sha256:b71c…)
  tasks.priority   integer -> string   migration required
  tasks.assignee   removed             migration required
Create one with: zyncbase migrate new <name>
Nothing was changed.
```

Startup is all or nothing. Either the database reaches the new schema, or it stays exactly as it was and the previous release can start against it.

### Versions

`version` must be `X.Y.Z` and must never go down. If a deployment contains a migration-required change, its major version must be higher than the version the database was on. Clients see this version, so a major bump tells them the data shape broke. Other changes have no version requirement. A minor or patch bump is a good habit.

### Writing a migration

1. Edit `schema.json`. Bump the major version if the change is migration-required.
2. Run `zyncbase migrate new priority_to_string`. This writes a folder next to your schema:

   ```
   migrations/20261117T140500Z_priority_to_string/
     before.json     generated; do not edit
     after.json      generated; do not edit
     migration.sql   yours
   ```

3. Edit `migration.sql`. The scaffold already copies every unchanged column. Each decision you need to make is a `zync_todo('…')` with a suggestion, and the migration won't run until you replace every one of them.
4. Check it with `zyncbase migrate check`, and run it against a copy of real data with `zyncbase migrate apply --dry-run --db copy.db`.
5. Commit `schema.json` and the migration folder together. The next server start applies it.

### Migration folder rules

The configured migration directory contains folders named `YYYYMMDDTHHMMSSZ_name`, where `name` contains 1 to 64 lowercase letters, digits, or underscores. ZyncBase applies folders in lexicographic order. Each folder contains exactly three files: generated `before.json`, generated `after.json`, and your `migration.sql`. Do not edit the generated JSON files. Other top-level files and dotfiles are ignored; any extra directory or folder file makes the migration set invalid.

When `migration.sql` runs:

- Rebuilt tables are empty and already have the new shape. Their old rows are in `"_zync_prev_<table>"`.
- Altered tables keep their rows; new columns start as `NULL`.
- Removed tables exist only as `"_zync_prev_<table>"`.
- Every other table is already up to date, and you can read or update it.
- Foreign keys are off and cascades don't run. Integrity is checked once at the end.
- You can't run DDL, `PRAGMA`, transactions, or `ATTACH`. Use `WITH` (common table expressions) for lookup data.

Migration SQL may read data and write only the tables involved in the current step, their `_zync_prev_<table>` copies, and the namespace table for new rows. Other SQL operations are rejected, including schema changes, transaction control, extension loading, and attached databases.

After your SQL runs, every row left in `"_zync_prev_<table>"` must exist, matched by `id`, in `"<table>"`. To drop rows on purpose, delete them from `"_zync_prev_<table>"`. An `INSERT` that accidentally loses rows fails:

```
Cannot start: migration 20261117T140500Z_priority_to_string left 42 rows of "tasks" behind
  (e.g. id 0196c1f2-7a3e-7c4d-9a51-2f6b8e0d1c33).
  To drop rows on purpose, DELETE them from "_zync_prev_tasks".
Nothing was changed.
```

ZyncBase then checks unique constraints, foreign keys, types, booleans, canonical arrays, and every `enum`/`pattern`/`format`/length/range constraint on the rows you wrote, before committing.

Helper functions available in `migration.sql`:

| Function | Use |
|---|---|
| `zync_new_id()` | A new document ID for rows you create. |
| `zync_now()` | A unique, increasing microsecond timestamp for `created_at`/`updated_at` of rows you create. |
| `jsonb(zync_array(json, items))` | A canonical array value (`items` is `'string'`, `'integer'`, `'number'`, or `'boolean'`). |
| `zync_todo(message)` | Placeholder that blocks the migration until you replace it. |

### Examples

Change a type:

```sql
INSERT INTO "tasks" ("id", "namespace_id", "owner_id", "title", "status", "priority", "created_at", "updated_at")
SELECT "id", "namespace_id", "owner_id", "title", "status",
       CASE "priority" WHEN 1 THEN 'low' WHEN 2 THEN 'medium' ELSE 'high' END,
       "created_at", "updated_at"
FROM "_zync_prev_tasks";
```

Drop rows on purpose while rebuilding:

```sql
DELETE FROM "_zync_prev_tasks" WHERE "status" = 'archived';
INSERT INTO "tasks" (...) SELECT ... FROM "_zync_prev_tasks";
```

Remove a table, keeping recent rows elsewhere:

Declare `archive` in the target `schema.json` for this same migration. That makes it a table in the migration step's write allowlist and the generated table is available to the SQL below.

```sql
INSERT INTO "archive" (...) SELECT ... FROM "_zync_prev_comments" WHERE "created_at" > 1767225600000000;
DELETE FROM "_zync_prev_comments";
```

Remove duplicates before adding a unique constraint (a data-only migration; the table isn't rebuilt):

```sql
DELETE FROM "projects"
WHERE "slug" IS NOT NULL
  AND rowid NOT IN (SELECT min(rowid) FROM "projects" WHERE "slug" IS NOT NULL GROUP BY "namespace_id", "slug");
```

Backfill a new optional field:

```sql
UPDATE "posts" SET "slug" = lower(replace("title", ' ', '-')) WHERE "slug" IS NULL;
```

Turn a string field that holds document IDs into a reference: SQL can't convert the SDK's ID strings to stored IDs, so expand and contract instead.
1. Add a new optional `references` field next to the old one. This is an auto change.
2. Backfill it from your app through the SDK.
3. Remove the old field in a later migration.

### Rolling back

There are no down migrations. When snapshots are enabled, the server writes a verified copy of the database before a migration runs. To undo a migration, stop the server and restore that copy with `zyncbase restore`. Then roll back the binary, `schema.json`, and the migrations folder together. When snapshots are disabled, restore from the external restore point taken before the release. ZyncBase does not delete migration snapshots automatically.

To rework your newest migration before sharing it, edit `schema.json` and run `zyncbase migrate new <name> --amend`. This restores your local database from that migration's snapshot and regenerates the migration.

To throw away local development data instead of migrating it, run `zyncbase reset --yes`. The old database is kept as `zyncbase.db.pre-reset-<timestamp>`.

## Commands

| Command | Behavior |
|---|---|
| `zyncbase migrate status [--config <path>] [--data-dir <dir>] [--db <file>]` | Shows the applied and target schemas, pending migrations, planned steps, and blockers. It reads the database without changing it. A missing database is treated as a fresh database. |
| `zyncbase migrate new <name> [--from <file.db\|schema.json>] [--amend] [--config <path>] [--data-dir <dir>]` | Creates a migration folder and SQL scaffold. By default, its base is the newest migration not yet applied to the database, or the database schema if all migrations are applied. `--from` selects a schema JSON file or database as the base. `--amend` rewrites the newest migration and cannot be combined with `--from`. |
| `zyncbase migrate check [--config <path>]` | Validates migration folders, schema versions, the migration chain, and SQL without changing a database. Suitable for CI. |
| `zyncbase migrate apply [--dry-run] [--config <path>] [--data-dir <dir>] [--db <file>]` | Runs migrations without starting the server. `--dry-run` rolls back all changes and skips the snapshot. |
| `zyncbase reset --yes [--config <path>] [--data-dir <dir>] [--no-safety-copy]` | Moves the database and sidecars aside before creating a fresh database. `--no-safety-copy` deletes them instead. Without `--yes`, the command only reports what it would do. |

All commands read `zyncbase-config.json` unless `--config` names another file. `--data-dir` overrides `dataDir`, and `--db` selects a database file directly. Reports go to standard output. A command exits non-zero when it finds a blocker or fails.

## Related Documentation

- [Server Configuration](./configuration.md)
- [Schema](./schema.md)
- [Monitoring and Upgrades](../operations/monitoring-and-upgrades.md): Production release, dry-run, and rollback runbooks
