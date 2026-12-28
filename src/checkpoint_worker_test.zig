const std = @import("std");

const sqlite = @import("sqlite");

const checkpoint_helpers = @import("checkpoint_test_helpers.zig");
const storage_mod = @import("storage_engine.zig");
const sth = @import("storage_engine_test_helpers.zig");
const CheckpointWorker = @import("checkpoint_worker.zig").CheckpointWorker;

const testing = std.testing;

// Unit tests for CheckpointWorker
// These tests verify specific examples and edge cases

test "CheckpointWorker: initialization" {
    const allocator = std.testing.allocator;

    var ctx: checkpoint_helpers.Context = undefined;
    try ctx.init(allocator, .{});
    defer ctx.deinit();

    const manager = &ctx.manager;

    // Verify initial state
    const metrics = manager.getMetrics();
    try testing.expect(metrics.checkpoint_count == 0);
    try testing.expect(metrics.failed_checkpoint_count == 0);
    try testing.expect(metrics.last_checkpoint_time > 0); // Should be initialized to current time
}

test "CheckpointWorker: shouldCheckpoint - size threshold" {
    const allocator = std.heap.smp_allocator;

    var ctx: checkpoint_helpers.Context = undefined;
    try ctx.init(allocator, .{
        .wal_size_threshold = 1000,
        .time_threshold_sec = 3600, // 1 hour - won't trigger
    });
    defer ctx.deinit();

    const manager = &ctx.manager;

    // Below threshold - should not checkpoint
    manager.wal_size.store(500, .release);
    try testing.expect(!manager.shouldCheckpoint());

    // At threshold - should checkpoint
    manager.wal_size.store(1000, .release);
    try testing.expect(manager.shouldCheckpoint());

    // Above threshold - should checkpoint
    manager.wal_size.store(2000, .release);
    try testing.expect(manager.shouldCheckpoint());
}

test "CheckpointWorker: shouldCheckpoint - time threshold" {
    const allocator = std.heap.smp_allocator;

    var ctx: checkpoint_helpers.Context = undefined;
    try ctx.init(allocator, .{
        .wal_size_threshold = 1000000, // 1MB - won't trigger
        .time_threshold_sec = 60, // 1 minute
    });
    defer ctx.deinit();

    const manager = &ctx.manager;

    // Set WAL size below threshold
    manager.wal_size.store(100, .release);

    // Recent checkpoint - should not checkpoint
    manager.last_checkpoint.store(std.Io.Clock.real.now(std.testing.io).toSeconds(), .release);
    try testing.expect(!manager.shouldCheckpoint());

    // Old checkpoint - should checkpoint
    manager.last_checkpoint.store(std.Io.Clock.real.now(std.testing.io).toSeconds() - 120, .release); // 2 minutes ago
    try testing.expect(manager.shouldCheckpoint());
}

test "CheckpointWorker: shouldCheckpoint - both thresholds" {
    const allocator = std.heap.smp_allocator;

    var ctx: checkpoint_helpers.Context = undefined;
    try ctx.init(allocator, .{
        .wal_size_threshold = 1000,
        .time_threshold_sec = 60,
    });
    defer ctx.deinit();

    const manager = &ctx.manager;

    // Neither threshold exceeded
    manager.wal_size.store(500, .release);
    manager.last_checkpoint.store(std.Io.Clock.real.now(std.testing.io).toSeconds(), .release);
    try testing.expect(!manager.shouldCheckpoint());

    // Only size threshold exceeded
    manager.wal_size.store(2000, .release);
    manager.last_checkpoint.store(std.Io.Clock.real.now(std.testing.io).toSeconds(), .release);
    try testing.expect(manager.shouldCheckpoint());

    // Only time threshold exceeded
    manager.wal_size.store(500, .release);
    manager.last_checkpoint.store(std.Io.Clock.real.now(std.testing.io).toSeconds() - 120, .release);
    try testing.expect(manager.shouldCheckpoint());

    // Both thresholds exceeded
    manager.wal_size.store(2000, .release);
    manager.last_checkpoint.store(std.Io.Clock.real.now(std.testing.io).toSeconds() - 120, .release);
    try testing.expect(manager.shouldCheckpoint());
}

test "CheckpointWorker: performCheckpoint - passive mode" {
    const allocator = std.heap.smp_allocator;

    var ctx: checkpoint_helpers.Context = undefined;
    try ctx.init(allocator, .{});
    defer ctx.deinit();

    const manager = &ctx.manager;

    const result = try manager.performCheckpoint(.passive);

    try testing.expect(result.success);
    try testing.expect(result.mode == .passive);
}

test "CheckpointWorker: duration clamps clock rollback to zero" {
    const RollbackClock = struct {
        calls: usize = 0,

        fn now(ctx: ?*anyopaque, _: std.Io.Clock) std.Io.Timestamp {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            defer self.calls += 1;
            const milliseconds: i64 = if (self.calls == 0) 200 else 100;
            return .fromNanoseconds(@as(i96, milliseconds) * std.time.ns_per_ms);
        }
    };

    var ctx: checkpoint_helpers.Context = undefined;
    try ctx.init(std.heap.smp_allocator, .{});
    defer ctx.deinit();

    var clock: RollbackClock = .{};
    var io_vtable = testing.io.vtable.*;
    io_vtable.now = RollbackClock.now;
    ctx.manager.io = .{ .userdata = &clock, .vtable = &io_vtable };

    const result = try ctx.manager.performCheckpoint(.passive);
    try testing.expect(result.success);
    try testing.expectEqual(@as(u64, 0), result.duration_ms);
}

test "CheckpointWorker: performCheckpoint - all modes" {
    const allocator = std.heap.smp_allocator;

    var ctx: checkpoint_helpers.Context = undefined;
    try ctx.init(allocator, .{});
    defer ctx.deinit();

    const manager = &ctx.manager;

    // Test each checkpoint mode
    const modes = [_]storage_mod.CheckpointMode{ .passive, .full, .restart, .truncate };

    for (modes) |mode| {
        const result = try manager.performCheckpoint(mode);
        try testing.expect(result.success);
        try testing.expect(result.mode == mode);
    }
}

test "CheckpointWorker: performCheckpoint - metrics update" {
    const allocator = std.heap.smp_allocator;

    var ctx: checkpoint_helpers.Context = undefined;
    try ctx.init(allocator, .{});
    defer ctx.deinit();

    const manager = &ctx.manager;

    const metrics_before = manager.getMetrics();

    const result = try manager.performCheckpoint(.passive);

    const metrics_after = manager.getMetrics();

    // Verify checkpoint count increased
    try testing.expect(metrics_after.checkpoint_count == metrics_before.checkpoint_count + 1);

    // Verify timestamp was updated
    try testing.expect(metrics_after.last_checkpoint_time >= metrics_before.last_checkpoint_time);

    try testing.expectEqual(result.duration_ms, metrics_after.last_checkpoint_duration_ms);
}

test "CheckpointWorker: getMetrics" {
    const allocator = std.heap.smp_allocator;

    var ctx: checkpoint_helpers.Context = undefined;
    try ctx.init(allocator, .{});
    defer ctx.deinit();

    const manager = &ctx.manager;

    // Set some values
    manager.wal_size.store(5000, .release);
    manager.checkpoint_count.store(10, .release);
    manager.failed_checkpoint_count.store(2, .release);
    manager.last_checkpoint_duration_ms.store(150, .release);

    const metrics = manager.getMetrics();

    try testing.expect(metrics.wal_size_bytes == 5000);
    try testing.expect(metrics.checkpoint_count == 10);
    try testing.expect(metrics.failed_checkpoint_count == 2);
    try testing.expect(metrics.last_checkpoint_duration_ms == 150);
}

test "CheckpointWorker: performCheckpointWithEscalation - no escalation needed" {
    const allocator = std.heap.smp_allocator;

    var ctx: checkpoint_helpers.Context = undefined;
    try ctx.init(allocator, .{
        .checkpoint_mode = .full, // Start with full mode
    });
    defer ctx.deinit();

    const manager = &ctx.manager;

    const result = try manager.performCheckpointWithEscalation();

    try testing.expect(result.success);
    try testing.expect(result.mode == .full);
}

test "CheckpointWorker: Config defaults" {
    const config = CheckpointWorker.Config{};

    try testing.expect(config.wal_size_threshold == 10 * 1024 * 1024); // 10MB
    try testing.expect(config.time_threshold_sec == 300); // 5 minutes
    try testing.expect(config.checkpoint_mode == .passive);
    try testing.expect(config.check_interval_sec == 10);
    try testing.expect(config.max_attempts == 3);
}

test "CheckpointWorker: CheckpointResult structure" {
    const result = CheckpointWorker.CheckpointResult{
        .mode = .passive,
        .duration_ms = 100,
        .wal_size_before = 5000,
        .wal_size_after = 1000,
        .frames_checkpointed = 8,
        .frames_in_wal = 10,
        .success = true,
    };

    try testing.expect(result.mode == .passive);
    try testing.expect(result.duration_ms == 100);
    try testing.expect(result.wal_size_before == 5000);
    try testing.expect(result.wal_size_after == 1000);
    try testing.expect(result.frames_checkpointed == 8);
    try testing.expect(result.frames_in_wal == 10);
    try testing.expect(result.success);
}

test "CheckpointWorker: shouldCheckpoint - clock rollback" {
    const allocator = std.heap.smp_allocator;

    var ctx: checkpoint_helpers.Context = undefined;
    try ctx.init(allocator, .{
        .wal_size_threshold = 1000,
        .time_threshold_sec = 60,
    });
    defer ctx.deinit();

    const manager = &ctx.manager;

    // Simulate clock rollback: last_checkpoint is in the future
    manager.last_checkpoint.store(std.Io.Clock.real.now(std.testing.io).toSeconds() + 3600, .release);
    manager.wal_size.store(500, .release);

    // Should not panic and should NOT trigger time-based checkpoint
    try testing.expect(!manager.shouldCheckpoint());

    // Even with clock rolled back, size threshold should still work
    manager.wal_size.store(2000, .release);
    try testing.expect(manager.shouldCheckpoint());
}

test "CheckpointWorker: fast shutdown" {
    const allocator = std.heap.smp_allocator;

    var ctx: checkpoint_helpers.Context = undefined;
    try ctx.init(allocator, .{
        .check_interval_sec = 60, // Long interval
    });
    // No defer here, we control timing manually
    defer ctx.deinit();

    const manager = &ctx.manager;

    const start_time = std.Io.Clock.awake.now(std.testing.io).toMilliseconds();
    try manager.spawn();

    // Signal shutdown immediately
    manager.stop();
    manager.deinit(); // This will join

    const end_time = std.Io.Clock.awake.now(std.testing.io).toMilliseconds();
    const duration = end_time - start_time;

    // Should be much faster than 60s
    try testing.expect(duration < 2000);
}

// 1. No data loss occurs during checkpoint
// 2. WAL size decreases or stays same after successful checkpoint
// 3. Checkpoint metrics accurately reflect operation
// 4. Failed checkpoints don't corrupt database state
// 5. Concurrent reads can continue during checkpoint

test "checkpoint: integrity - no data loss occurs during checkpoint" {
    const allocator = std.heap.smp_allocator;

    var ctx: checkpoint_helpers.Context = undefined;
    try ctx.init(allocator, .{
        .wal_size_threshold = 1024, // 1KB for testing
        .time_threshold_sec = 1, // 1 second for testing
        .checkpoint_mode = .passive,
    });
    defer ctx.deinit();

    const manager = &ctx.manager;

    // Insert representative records through the storage engine the
    // checkpoint worker manages, then flush them to SQLite.
    const table_metadata = ctx.schema.table("items") orelse return error.MissingItemsTable;
    const fixture = sth.TableFixture{
        .engine = &ctx.storage_engine,
        .metadata = table_metadata,
    };
    const namespace_id: i64 = 1;
    try fixture.insertText(1, namespace_id, "name", "alpha");
    try fixture.insertText(2, namespace_id, "name", "beta");
    try fixture.flush();

    const metrics_before = manager.getMetrics();

    // Simulate WAL growth (in-memory WAL reports 0 bytes)
    manager.wal_size.store(2048, .release); // Exceed threshold

    // Verify shouldCheckpoint returns true
    try testing.expect(manager.shouldCheckpoint());

    // Perform checkpoint
    const result = try manager.performCheckpoint(.passive);

    // Verify checkpoint succeeded
    try testing.expect(result.success);

    // Verify metrics were updated
    const metrics_after = manager.getMetrics();
    try testing.expect(metrics_after.checkpoint_count == metrics_before.checkpoint_count + 1);
    try testing.expect(metrics_after.last_checkpoint_time >= metrics_before.last_checkpoint_time);

    // Property: Checkpoint must not lose data: every record inserted
    // before the checkpoint must be readable afterwards, unchanged.
    const alpha = try sth.readDoc(allocator, &ctx.storage_engine, table_metadata.index, 1, namespace_id);
    defer if (alpha) |r| r.deinit(allocator);
    try testing.expect(alpha != null);
    _ = try sth.expectFieldString(alpha.?, table_metadata, "name", "alpha");

    const beta = try sth.readDoc(allocator, &ctx.storage_engine, table_metadata.index, 2, namespace_id);
    defer if (beta) |r| r.deinit(allocator);
    try testing.expect(beta != null);
    _ = try sth.expectFieldString(beta.?, table_metadata, "name", "beta");
}

test "checkpoint: WAL size management - size decreases or stays same after success" {
    const allocator = std.heap.smp_allocator;

    var ctx: checkpoint_helpers.Context = undefined;
    try ctx.init(allocator, .{
        .wal_size_threshold = 1024,
        .time_threshold_sec = 300,
        .checkpoint_mode = .passive,
    });
    defer ctx.deinit();

    const manager = &ctx.manager;

    // Property: WAL size should decrease or stay same after successful checkpoint
    const result = try manager.performCheckpoint(.truncate);

    // Sizes are reported by the checkpoint itself, not the cached metric; an
    // in-memory database reports zero-byte WAL files.
    try testing.expect(result.success);
    try testing.expect(result.wal_size_after <= result.wal_size_before);
}

test "checkpoint: threshold detection - shouldCheckpoint respects thresholds" {
    const allocator = std.heap.smp_allocator;

    var ctx: checkpoint_helpers.Context = undefined;
    try ctx.init(allocator, .{
        .wal_size_threshold = 1000,
        .time_threshold_sec = 60,
        .checkpoint_mode = .passive,
    });
    defer ctx.deinit();

    const manager = &ctx.manager;

    // Property: shouldCheckpoint returns true when size threshold exceeded
    manager.wal_size.store(1500, .release);
    try testing.expect(manager.shouldCheckpoint());

    // Property: shouldCheckpoint returns false when under threshold
    manager.wal_size.store(500, .release);
    manager.last_checkpoint.store(std.Io.Clock.real.now(std.testing.io).toSeconds(), .release);
    try testing.expect(!manager.shouldCheckpoint());

    // Property: shouldCheckpoint returns true when time threshold exceeded
    manager.last_checkpoint.store(std.Io.Clock.real.now(std.testing.io).toSeconds() - 120, .release); // 2 minutes ago
    try testing.expect(manager.shouldCheckpoint());
}

test "checkpoint: failure handling - failure counter starts at zero" {
    const allocator = std.heap.smp_allocator;

    var ctx: checkpoint_helpers.Context = undefined;
    try ctx.init(allocator, .{
        .wal_size_threshold = 1024,
        .time_threshold_sec = 300,
        .checkpoint_mode = .passive,
    });
    defer ctx.deinit();

    const manager = &ctx.manager;

    // Property: The failure counter starts at zero on a fresh manager
    // (no failure injection hook exists, so this test verifies the initial state)
    const initial_failures = manager.failed_checkpoint_count.load(.acquire);

    try testing.expect(initial_failures == 0);
}

test "checkpoint: escalation logic - frame-based decision" {
    // Escalation keys off uncheckpointed frames, not WAL file size: passive
    // and full modes cannot reset the file, so a size-based signal always
    // fired. A clean passive pass (no frames left) must not escalate.
    try testing.expect(!CheckpointWorker.shouldEscalateFromPassive(.{
        .mode = .passive,
        .duration_ms = 0,
        .wal_size_before = 4096,
        .wal_size_after = 4096,
        .frames_checkpointed = 0,
        .frames_in_wal = 0,
        .success = true,
    }));
    try testing.expect(CheckpointWorker.shouldEscalateFromPassive(.{
        .mode = .passive,
        .duration_ms = 1,
        .wal_size_before = 4096,
        .wal_size_after = 4096,
        .frames_checkpointed = 4,
        .frames_in_wal = 10,
        .success = true,
    }));
    try testing.expect(!CheckpointWorker.shouldEscalateFromPassive(.{
        .mode = .full,
        .duration_ms = 1,
        .wal_size_before = 4096,
        .wal_size_after = 4096,
        .frames_checkpointed = 4,
        .frames_in_wal = 10,
        .success = true,
    }));
    try testing.expect(!CheckpointWorker.shouldEscalateFromPassive(.{
        .mode = .passive,
        .duration_ms = 1,
        .wal_size_before = 4096,
        .wal_size_after = 4096,
        .frames_checkpointed = 4,
        .frames_in_wal = 10,
        .success = false,
    }));
}

test "checkpoint: truncate completion needs both busy=0 and no frames left" {
    // busy=1 with 0/0 frames is the ckpt-lock race: SQLite never wrote log/ckpt
    // (they come back as -1 and get clamped to 0), so the frame comparison
    // alone reads 0 < 0 and would call a skipped checkpoint clean.
    try testing.expect(!CheckpointWorker.truncateCompleted(.{
        .mode = .truncate,
        .duration_ms = 1,
        .wal_size_before = 4096,
        .wal_size_after = 4096,
        .frames_checkpointed = 0,
        .frames_in_wal = 0,
        .busy = true,
        .success = true,
    }));
    // busy=0 with frames outstanding is the writer-lock downgrade: SQLite
    // silently falls back to a passive checkpoint.
    try testing.expect(!CheckpointWorker.truncateCompleted(.{
        .mode = .truncate,
        .duration_ms = 1,
        .wal_size_before = 4096,
        .wal_size_after = 4096,
        .frames_checkpointed = 4,
        .frames_in_wal = 10,
        .busy = false,
        .success = true,
    }));
    // A truncate that both ran clean and backfilled everything is complete.
    try testing.expect(CheckpointWorker.truncateCompleted(.{
        .mode = .truncate,
        .duration_ms = 1,
        .wal_size_before = 4096,
        .wal_size_after = 0,
        .frames_checkpointed = 10,
        .frames_in_wal = 10,
        .busy = false,
        .success = true,
    }));
    try testing.expect(!CheckpointWorker.truncateCompleted(.{
        .mode = .truncate,
        .duration_ms = 1,
        .wal_size_before = 4096,
        .wal_size_after = 4096,
        .frames_checkpointed = 10,
        .frames_in_wal = 10,
        .busy = false,
        .success = false,
    }));
}

test "CheckpointWorker: performCheckpoint - reports SQLite busy status" {
    const allocator = std.heap.smp_allocator;

    var ctx: checkpoint_helpers.Context = undefined;
    try ctx.init(allocator, .{});
    defer ctx.deinit();

    // An uncontended in-memory checkpoint reports busy=0, which is what makes
    // truncateCompleted meaningful downstream.
    const result = try ctx.manager.performCheckpoint(.truncate);
    try testing.expect(result.success);
    try testing.expect(!result.busy);
    try testing.expect(CheckpointWorker.truncateCompleted(result));
}

test "checkpoint: retry wrapper does not retry a completed truncate" {
    // An uncontended truncate completes on the first attempt, so the backoff
    // path must stay cold. An inverted completion gate here would spin the
    // whole max_attempts budget before returning.
    const SleepCounter = struct {
        calls: usize = 0,

        fn sleep(ctx: ?*anyopaque, _: std.Io.Timeout) std.Io.Cancelable!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.calls += 1;
        }
    };

    var ctx: checkpoint_helpers.Context = undefined;
    try ctx.init(std.heap.smp_allocator, .{});
    defer ctx.deinit();

    var counter: SleepCounter = .{};
    var io_vtable = testing.io.vtable.*;
    io_vtable.sleep = SleepCounter.sleep;
    ctx.manager.io = .{ .userdata = &counter, .vtable = &io_vtable };

    const result = try ctx.manager.performCheckpointWithRetry(.truncate, 3);

    try testing.expect(result.success);
    try testing.expect(!result.busy);
    try testing.expectEqual(@as(usize, 0), counter.calls);
}

test "checkpoint: empty passive checkpoint does not escalate" {
    const allocator = std.heap.smp_allocator;

    var ctx: checkpoint_helpers.Context = undefined;
    try ctx.init(allocator, .{
        .wal_size_threshold = 1024,
        .time_threshold_sec = 300,
        .checkpoint_mode = .passive,
    });
    defer ctx.deinit();

    const manager = &ctx.manager;

    // An empty WAL checkpoints cleanly, so no escalation to truncate happens.
    const result = try manager.performCheckpointWithEscalation();

    try testing.expect(result.success);
    try testing.expect(result.mode == .passive);
}

fn waitForCheckpointCount(manager: *CheckpointWorker, min_count: u64, timeout_ms: u64) !void {
    const deadline = std.Io.Clock.awake.now(testing.io).toMilliseconds() + @as(i64, @intCast(timeout_ms));
    while (std.Io.Clock.awake.now(testing.io).toMilliseconds() < deadline) {
        if (manager.getMetrics().checkpoint_count >= min_count) return;
        try testing.io.sleep(.fromMilliseconds(20), .awake);
    }
    return error.CheckpointNotTriggered;
}

test "checkpoint: background loop refreshes WAL size and does not spin on a latched size" {
    const allocator = std.heap.smp_allocator;

    var ctx: checkpoint_helpers.Context = undefined;
    try ctx.initWithOptions(allocator, .{
        .time_threshold_sec = 300,
        .check_interval_sec = 1,
        .checkpoint_mode = .passive,
    }, false);
    defer ctx.deinit();

    const manager = &ctx.manager;
    // Threshold above the WAL size cached at init: only real growth can trip it.
    const cached_at_init = manager.getMetrics().wal_size_bytes;
    const threshold = cached_at_init + 16384;
    manager.config.wal_size_threshold = threshold;

    const table_metadata = ctx.schema.table("items") orelse return error.MissingItemsTable;
    const fixture = sth.TableFixture{
        .engine = &ctx.storage_engine,
        .metadata = table_metadata,
    };

    const payload = try allocator.alloc(u8, 2048);
    defer allocator.free(payload);
    @memset(payload, 'x');

    // Grow the on-disk WAL past the threshold after the worker cached its initial size.
    for (1..20) |i| {
        try fixture.insertText(@intCast(i), 1, "name", payload);
    }
    try fixture.flush();

    const disk_wal_size = try ctx.storage_engine.getWalSize();
    try testing.expect(disk_wal_size >= threshold);
    try testing.expect(manager.getMetrics().wal_size_bytes < threshold);

    try manager.spawn();

    // A passive checkpoint backfills frames but leaves the file >= threshold on disk.
    try waitForCheckpointCount(manager, 1, 5000);
    try testing.expect(try ctx.storage_engine.getWalSize() >= threshold);
    try testing.expectEqual(disk_wal_size, manager.getMetrics().wal_size_bytes);

    // The size trigger must not re-fire every interval once the clean checkpoint latched it.
    try testing.io.sleep(.fromMilliseconds(3200), .awake);
    try testing.expectEqual(@as(u64, 1), manager.getMetrics().checkpoint_count);

    // Truncate via the engine so the background loop itself must observe the
    // smaller WAL and clear the latch before new growth can re-arm the trigger.
    _ = try ctx.storage_engine.executeCheckpoint(.truncate);
    try testing.expect(try ctx.storage_engine.getWalSize() < threshold);
    const clear_deadline = std.Io.Clock.awake.now(testing.io).toMilliseconds() + 5000;
    while (manager.getMetrics().wal_size_bytes >= threshold) {
        if (std.Io.Clock.awake.now(testing.io).toMilliseconds() >= clear_deadline) return error.LatchNotCleared;
        try testing.io.sleep(.fromMilliseconds(20), .awake);
    }
    const count_before_regrowth = manager.getMetrics().checkpoint_count;

    for (20..40) |i| {
        try fixture.insertText(@intCast(i), 1, "name", payload);
    }
    try fixture.flush();
    try testing.expect(try ctx.storage_engine.getWalSize() >= threshold);

    try waitForCheckpointCount(manager, count_before_regrowth + 1, 5000);
}

test "checkpoint: incomplete checkpoint keeps size-based recovery enabled" {
    const allocator = std.heap.smp_allocator;

    var ctx: checkpoint_helpers.Context = undefined;
    try ctx.initWithOptions(allocator, .{
        .time_threshold_sec = 300,
        .check_interval_sec = 1,
        .checkpoint_mode = .passive,
        .max_attempts = 1,
    }, false);
    defer ctx.deinit();

    const manager = &ctx.manager;
    const threshold = manager.getMetrics().wal_size_bytes + 16384;
    manager.config.wal_size_threshold = threshold;

    // A second connection with an open read transaction pins WAL frames.
    var reader = try sqlite.Db.init(.{
        .mode = .{ .File = ctx.storage_engine.write_worker.db_path },
        .open_flags = .{ .write = false },
    });
    defer reader.deinit();
    try reader.exec("BEGIN", .{}, .{});
    _ = try reader.one(i64, "SELECT count(*) FROM sqlite_master", .{}, .{});
    var reader_tx_open = true;
    defer if (reader_tx_open) reader.exec("ROLLBACK", .{}, .{}) catch |err| std.log.warn("reader rollback failed: {}", .{err});

    const table_metadata = ctx.schema.table("items") orelse return error.MissingItemsTable;
    const fixture = sth.TableFixture{
        .engine = &ctx.storage_engine,
        .metadata = table_metadata,
    };
    const payload = try allocator.alloc(u8, 2048);
    defer allocator.free(payload);
    @memset(payload, 'x');

    for (1..20) |i| {
        try fixture.insertText(@intCast(i), 1, "name", payload);
    }
    try fixture.flush();
    try testing.expect(try ctx.storage_engine.getWalSize() >= threshold);

    // Run the passive pass synchronously while the reader pins the WAL: the
    // size trigger must stay armed because frames remain above the threshold.
    const passive = try manager.performCheckpointWithRetry(.passive, 1);
    try testing.expect(passive.frames_checkpointed < passive.frames_in_wal);
    try testing.expect(passive.wal_size_after >= threshold);
    try testing.expect(!manager.size_trigger_latched.load(.acquire));

    const count_before_release = manager.getMetrics().checkpoint_count;
    try reader.exec("COMMIT", .{}, .{});
    reader_tx_open = false;

    // Spawn only after the snapshot is released so the count increase below
    // can only come from a background checkpoint that ran post-release.
    try manager.spawn();
    try waitForCheckpointCount(manager, count_before_release + 1, 5000);
}
