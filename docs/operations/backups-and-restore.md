---
title: Backups and Restore
description: Single-node SQLite WAL durability, online snapshots, cron/systemd scheduling, Litestream replication, and restore runbooks.
---

# Backups and Restore

The database in a single-node ZyncBase deployment is one SQLite file (`zyncbase.db`) plus its WAL, so a backup is a consistent snapshot of that file, and a restore is an offline file replacement.

Backups are **not automatic**. The server ships the commands; your scheduler decides when they run.

## Durability and Recovery Points

`storage.synchronous` in [Server Configuration](../reference/configuration.md#storage-durability) controls the live database:

| Mode | Process crash | Power loss / hard reset |
|------|---------------|-------------------------|
| `full` (default) | Committed writes survive. | Committed writes survive, assuming the OS and disk honor flush. |
| `normal` | Committed writes survive. | Recently committed transactions may roll back. |

`full` fsyncs once per write batch (not per operation when batching is enabled). Use `normal` only when throughput matters more than the last few milliseconds of committed data.

Two different recovery points matter:

- **Live durability RPO**: `full` is zero for committed writes; `normal` can lose the last committed transactions on power loss.
- **Backup RPO**: everything after the last successful snapshot is lost on restore. A 15-minute schedule means up to 15 minutes of data loss; Litestream can reduce that to seconds.

## Backup, Verify & Restore Commands

```bash
# Consistent snapshot while the server is running.
zyncbase backup /var/backups/zyncbase/zyncbase-$(date -u +%Y%m%dT%H%M%SZ).db \
  --config /etc/zyncbase/zyncbase-config.json

# Check a snapshot without touching the live database.
zyncbase verify /var/backups/zyncbase/zyncbase-20260101T000000Z.db

# Replace the database. The server must be stopped.
zyncbase restore /var/backups/zyncbase/zyncbase-20260101T000000Z.db \
  --config /etc/zyncbase/zyncbase-config.json

# Restore into a fresh directory for a drill or disaster recovery.
zyncbase restore /backups/latest.db --data-dir /tmp/zyncbase-drill
```

Useful flags:

- `--data-dir <dir>` resolves the database location without loading a full deployment config.
- `--no-safety-copy` skips keeping the previous database. The default is to keep it at `zyncbase.db.pre-restore-<timestamp>`.

`backup` refuses to overwrite an existing output and holds a shared data-directory lock, so a restore cannot start mid-backup. `restore` requires the exclusive lock on `<dataDir>/zyncbase.lock`, so it refuses to run while the server or a backup is active. A server started while a backup is running also fails with `DataDirLocked`; retry after the backup finishes.

## Scheduling with cron

Create `/usr/local/bin/zyncbase-backup.sh`:

```sh
#!/bin/sh
set -eu
umask 077

BACKUP_DIR=/var/backups/zyncbase
CONFIG=/etc/zyncbase/zyncbase-config.json
mkdir -p "$BACKUP_DIR"

stamp=$(date -u +%Y%m%dT%H%M%SZ)
zyncbase backup "$BACKUP_DIR/zyncbase-$stamp.db" --config "$CONFIG"

# Keep seven days locally. Adjust to your retention policy.
find "$BACKUP_DIR" -name 'zyncbase-*.db' -type f -mtime +7 -delete
```

```cron
*/15 * * * * /usr/local/bin/zyncbase-backup.sh >> /var/log/zyncbase-backup.log 2>&1
```

A non-zero exit means the backup failed. Alert on it.

## Scheduling with systemd

`/etc/systemd/system/zyncbase-backup.service`:

```ini
[Unit]
Description=ZyncBase snapshot backup
After=zyncbase.service

[Service]
Type=oneshot
User=zyncbase
Group=zyncbase
ExecStart=/usr/local/bin/zyncbase-backup.sh
```

`/etc/systemd/system/zyncbase-backup.timer`:

```ini
[Unit]
Description=Run ZyncBase backup every 15 minutes

[Timer]
OnCalendar=*:0/15
Persistent=true

[Install]
WantedBy=timers.target
```

```bash
sudo install -d -o zyncbase -g zyncbase -m 0700 /var/backups/zyncbase
systemctl enable --now zyncbase-backup.timer
```

## Retention and Offsite Copies

Keep at least:

- Hourly or 15-minute snapshots for short-term recovery.
- Daily snapshots for a week or more.
- A monthly copy for compliance if required.
- At least one copy off the host (S3, restic, borg, rclone). A snapshot on the same disk does not survive disk failure or ransomware.

Example:

```bash
restic -r s3:s3.amazonaws.com/my-bucket backup /var/backups/zyncbase
```

Encrypt backups at rest and restrict access. A backup contains every namespace, every user, and every row; it bypasses `authorization.json` entirely.

## Continuous Replication with Litestream

Litestream is a separate sidecar that continuously replicates the SQLite WAL and gives second-level RPO and point-in-time restore. ZyncBase uses standard SQLite WAL, so it works without code changes.

`/etc/litestream.yml`:

```yaml
dbs:
  - path: /var/lib/zyncbase/zyncbase.db
    replicas:
      - url: s3://my-bucket/zyncbase
```

Run it as a systemd service alongside the server, as the same user that owns the data directory (or as a Docker sidecar as shown in [Deployment](./deployment.md#docker-compose-with-litestream)):

```ini
[Service]
ExecStart=/usr/local/bin/litestream replicate -config /etc/litestream.yml
Restart=always
User=zyncbase
```

Supply S3 credentials to Litestream via a root-owned `EnvironmentFile=` or `LoadCredential=` (setting `LITESTREAM_ACCESS_KEY_ID` and `LITESTREAM_SECRET_ACCESS_KEY` or `AWS_*` variables), a credentials file readable by the `zyncbase` user (or UID `65532` in the Compose sidecar), or an IAM instance role reachable from the host or container.

Restore while the server is stopped. Restore Litestream into a temporary directory first, then install it through `zyncbase restore`. `set -e` ensures the server starts only if both commands succeed; the trap removes the temporary directory on any exit.

```bash
systemctl stop zyncbase
set -e
tmpdir=$(mktemp -d /var/lib/zyncbase/zyncbase-litestream-XXXXXX)
tmp="$tmpdir/restore.db"
trap 'rm -rf "$tmpdir"' EXIT
litestream restore -o "$tmp" s3://my-bucket/zyncbase
zyncbase restore "$tmp" --config /etc/zyncbase/zyncbase-config.json
systemctl start zyncbase
```

Keep periodic `zyncbase backup` snapshots too. Litestream protects against host loss; snapshots protect against operator error and give you a simple file to inspect.

## Restore Runbook

1. Stop the server (`systemctl stop zyncbase`).
2. Verify the snapshot:
   ```bash
   zyncbase verify /var/backups/zyncbase/zyncbase-<stamp>.db
   ```
3. Restore:
   ```bash
   zyncbase restore /var/backups/zyncbase/zyncbase-<stamp>.db \
     --config /etc/zyncbase/zyncbase-config.json
   ```
4. Start the server and check `/health`, then `/stats` or `/metrics` with the configured stats token (see [Monitoring and Upgrades](./monitoring-and-upgrades.md)).
5. Verify application data (sign in, query a known record).
6. Keep `zyncbase.db.pre-restore-<timestamp>` until the restored instance is validated.

If the restore fails before commit, the previous database is moved back automatically. If it fails with `RestoreCommitIndeterminate`, the replacement may already be installed (the safety copy is kept and the previous database is not automatically restored) — follow the logged recovery instructions and verify the replacement with `zyncbase verify` before starting the server, re-running `zyncbase restore` if needed. If the restored data is wrong, stop the server and roll back manually:

```bash
rm -f /var/lib/zyncbase/zyncbase.db /var/lib/zyncbase/zyncbase.db-wal /var/lib/zyncbase/zyncbase.db-shm
mv /var/lib/zyncbase/zyncbase.db.pre-restore-<timestamp> /var/lib/zyncbase/zyncbase.db
mv /var/lib/zyncbase/zyncbase.db.pre-restore-<timestamp>-wal /var/lib/zyncbase/zyncbase.db-wal 2>/dev/null || true
mv /var/lib/zyncbase/zyncbase.db.pre-restore-<timestamp>-shm /var/lib/zyncbase/zyncbase.db-shm 2>/dev/null || true
systemctl start zyncbase
```

### Restore Drill

Run this quarterly, and after any change to the backup setup:

```bash
zyncbase restore /var/backups/zyncbase/zyncbase-<stamp>.db --data-dir /tmp/zyncbase-drill
```

Start a server against `/tmp/zyncbase-drill` on a non-public port and verify a few records. A backup you have never restored is not a backup.

## Disk Space

- `backup` rewrites the database, so it needs free space at the destination roughly equal to the database size. It also compacts the copy.
- `restore` copies the snapshot into the data directory, so it needs roughly the snapshot size there.
- Keep the safety copy until you have validated the restore.
- Monitor free space and `zyncbase_wal_size_bytes` from `/metrics`.
