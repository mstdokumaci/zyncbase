---
title: Monitoring and Upgrades
description: Health, stats, and Prometheus metrics endpoints, alert thresholds, production schema migration runbooks, and rollback procedures.
---

# Monitoring and Upgrades

This runbook covers liveness/metrics monitoring and safe production upgrades with startup schema migrations.

## Monitoring

- Alert on a non-zero exit from backup scripts or systemd backup units.
- `/health` is the liveness probe; it returns `503` once the write engine has degraded (every mutation is rejected in that state, so restart the process).
- `/stats` (JSON) and `/metrics` (Prometheus text exposition) expose WAL size, checkpoint count and failures, connections, message counters, queue depths, active subscriptions, and admission rejections. Both require `security.statsToken` in [Server Configuration](../reference/configuration.md#security-limits) and return `404` when it is unset. Send it as a bearer token:

  ```bash
  curl -H "Authorization: Bearer $ZYNCBASE_STATS_TOKEN" http://127.0.0.1:3000/stats
  curl -H "Authorization: Bearer $ZYNCBASE_STATS_TOKEN" http://127.0.0.1:3000/metrics
  ```

- `/stats` returns send counters in the `sends` object. The counters are `drains_total`, `groups_total`, `frames_total`, and `frame_bytes_total`.
  `/metrics` exposes the same counters as `zyncbase_send_drains_total`, `zyncbase_drain_groups_total`, `zyncbase_ws_frames_sent_total`, and `zyncbase_ws_frame_bytes_total`.
  Use these counters to measure frame-send work.
- Scrape `/metrics` with Prometheus:

  ```yaml
  scrape_configs:
    - job_name: zyncbase
      metrics_path: /metrics
      authorization:
        credentials_file: /etc/prometheus/zyncbase-stats-token
      static_configs:
        - targets: ["zyncbase:3000"]
          labels:
            app: my-app
  ```

- Watch `zyncbase_checkpoint_failures_total` and a growing `zyncbase_wal_size_bytes`.
- Alert when `zyncbase_write_queue_pending` stays near `16,384` or `zyncbase_read_queue_pending` near `65,536`. At those caps new writes, reads, and namespace resolutions are refused with `RATE_LIMITED`, counted in `zyncbase_write_rejections_total` and `zyncbase_read_rejections_total`.
- Alert on a rising `zyncbase_subscription_rejections_total`. It means a connection hit the per-connection cap (`4,096`) or the server hit `security.maxSubscriptions` (compare with `zyncbase_subscriptions_active`).
- The JSON `/stats` endpoint keeps the original field names (`queues.write_pending`, `wal_size_bytes`, ...), while the Prometheus names are the ones in the `/metrics` text exposition.

### Grafana Dashboard

A ready-to-import dashboard covering all 22 `zyncbase_*` metrics is available at [grafana-dashboard.json](./grafana-dashboard.json) (also bundled offline at `node_modules/zyncbase/docs/operations/grafana-dashboard.json`). It works with any Grafana connected to Prometheus:

1. In Grafana, open **Dashboards → New → Import**.
2. Upload or paste [grafana-dashboard.json](./grafana-dashboard.json).
3. Select your Prometheus datasource in the **Datasource** dropdown.

## Upgrades and Schema Migrations

The server migrates the database at startup, before it listens. A release ships the binary, `schema.json`, and the migrations directory together. Additive changes apply automatically; destructive changes run the release's `migration.sql` files. The whole run is one transaction: either the database reaches the new schema, or it stays as it was and the server exits with the reason. See [Schema Migrations](../reference/migrations.md) for how migrations are authored.

### Before the Release

1. Check the migrations in CI. This needs no database:
   ```bash
   zyncbase migrate check --config zyncbase-config.json
   ```
2. Rehearse against a copy of production data:
   ```bash
   zyncbase backup /tmp/prod-copy.db --config /etc/zyncbase/zyncbase-config.json
   zyncbase migrate apply --dry-run --db /tmp/prod-copy.db --config zyncbase-config.json
   ```
   The dry run executes every step and rolls back. The log shows rows before, after, and dropped per table, and how long it took. That duration is roughly the startup delay to expect.

### During the Release

1. Stop the server and install the new binary, `schema.json`, and migrations.
2. With the server still stopped, confirm what the next start will do:
   ```bash
   zyncbase migrate status --config /etc/zyncbase/zyncbase-config.json
   ```
   This uses the installed release's `schema.json` and migrations. It exits non-zero when planning finds a failure, such as schema drift or a missing migration. It does not check whether existing rows satisfy a migration; the dry run against a copy of production data does that.
3. Start the server. If a migration is pending, the server first writes a verified snapshot to `<dataDir>/zyncbase.db.pre-migration-<id>-<timestamp>`, then migrates.
4. The port opens only after the migration commits. Give the start enough time: raise systemd's `TimeoutStartSec` and the liveness probe's initial delay to cover the rehearsed duration.

To migrate without starting the server (for example, in a release job), run `zyncbase migrate apply --config …` while the server is stopped.

### Disk Space for Migrations

Plan for roughly twice the database size in free space on the data volume:

- the pre-migration snapshot, about the size of the database
- rebuilt tables, which exist twice until the run commits, plus the WAL that holds them

The WAL is truncated after a run that rebuilt tables.

### Rolling Back

There are no down migrations. To undo a release:

1. Stop the server.
2. Restore the pre-migration snapshot:
   ```bash
   zyncbase restore /var/lib/zyncbase/zyncbase.db.pre-migration-<id>-<timestamp> \
     --config /etc/zyncbase/zyncbase-config.json
   ```
3. Roll back the binary, `schema.json`, and the migrations directory together, then start the server.

Writes made after the migration are lost by the restore. Decide quickly, or export them first.

Pre-migration snapshots are never deleted automatically. Delete them once the release is validated, or move them into your backup retention. Set `migrations.snapshot` to `false` in [Server Configuration](../reference/configuration.md#migrations) only if another restore point (a fresh `zyncbase backup` or Litestream) is guaranteed before every release.

### Failed Starts

When a migration fails, nothing was changed and the previous release can still start against the database. If the server fails after a migration commits, for example when it cannot open its listening port, the migrated schema remains. Restore with the rollback procedure above. The log names the reason, for example:

- a missing migration
- a missing major version bump
- an unresolved `zync_todo`
- rows left behind in `_zync_prev_<table>`
- data that violates the new constraints

Fix the release, or roll the binary back.

A database created by a build from before schema migrations has no schema record. It is refused with `UnrecognizedDatabase`. Such a database can't be upgraded in place. Export what you need, then start over with `zyncbase reset --yes`.
