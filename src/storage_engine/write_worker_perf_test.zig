const builtin = @import("builtin");
const std = @import("std");

const config_state = @import("../config/state.zig");
const memory_strategy = @import("../memory/strategy.zig");
const query_ast = @import("../query/ast.zig");
const qth = @import("../query/test_helpers.zig");
const schema_system = @import("../schema/system.zig");
const schema_helpers = @import("../schema/test_helpers.zig");
const sth = @import("../storage_engine_test_helpers.zig");
const typed_doc_id = @import("../typed/doc_id.zig");
const tth = @import("../typed/test_helpers.zig");
const SendQueueType = @import("../connection/send_queue.zig").SendQueue;
const SubscriptionEngine = @import("../subscription/engine.zig").SubscriptionEngine;
const SubscriptionWorkerPool = @import("../subscription/worker_pool.zig").SubscriptionWorkerPool;
const ScalarValue = @import("../typed/types.zig").ScalarValue;
const ColumnValue = @import("sql.zig").ColumnValue;
const WriteOp = @import("write_queue.zig").WriteOp;

const Allocator = std.mem.Allocator;
const testing = std.testing;
const MemoryStrategy = memory_strategy.MemoryStrategy;
const EngineTestContext = sth.EngineTestContext;
const DocId = typed_doc_id.DocId;

const items_table = schema_helpers.makeTable("items", &.{
    schema_helpers.makeField("val", .integer),
});

fn makeUpsertOp(
    allocator: Allocator,
    table: *const sth.Table,
    id: DocId,
    namespace_id: i64,
    val: i64,
) WriteOp {
    const val_index = table.fieldIndex("val") orelse unreachable;
    const columns = allocator.alloc(ColumnValue, 1) catch @panic("oom");
    columns[0] = .{ .index = val_index, .value = .{ .scalar = .{ .integer = val } } };
    return .{ .upsert = .{
        .table_index = table.index,
        .id = id,
        .namespace_id = namespace_id,
        .owner_doc_id = typed_doc_id.zero,
        .columns = columns,
        .timestamp = std.Io.Clock.real.now(std.testing.io).toMicroseconds(),
    } };
}

fn runBatchSweep(
    allocator: Allocator,
    batch_len: usize,
    distinct_doc_count: usize,
    seed_rows: usize,
    iterations: usize,
    ctx: *EngineTestContext,
) !struct { avg_flush: f64, avg_drain: f64, change_count: usize } {
    std.debug.assert(distinct_doc_count > 0 and distinct_doc_count <= batch_len);
    const table_metadata = try ctx.tableMetadata("items");
    const table_index = table_metadata.index;
    const ns_id: i64 = 1;

    var total_flush: u64 = 0;
    var total_drain: u64 = 0;
    const ww_alloc = ctx.engine.write_worker.allocator;
    const change_queue = &(ctx.test_context.change_queue orelse return error.TestExpectedValue);
    const send_queue = &(ctx.test_context.send_queue orelse return error.TestExpectedValue);

    // Warmup: insert initial rows so later iterations hit the update path.
    for (0..5) |warmup_idx| {
        var batch = std.ArrayList(WriteOp).empty;
        defer {
            for (batch.items) |op| op.deinit(ww_alloc);
            batch.deinit(allocator);
        }

        const warmup_len = if (warmup_idx == 0) @max(batch_len, seed_rows) else batch_len;
        for (0..warmup_len) |i| {
            const id: DocId = @intCast(if (warmup_idx == 0) i else i % distinct_doc_count);
            try batch.append(allocator, makeUpsertOp(ww_alloc, table_metadata, id, ns_id, @intCast(i)));
        }

        // flush_wg.add(batch_len) is called manually to balance flushBatch's
        // internal endOp(batch_len). This mirrors what enqueueOp does in
        // production without involving the SPSC queue or worker thread.
        ctx.engine.write_worker.flush_wg.add(batch.items.len);
        var last_batch_time = std.Io.Clock.real.now(std.testing.io).toMilliseconds();
        ctx.engine.write_worker.flushBatch(&batch, &last_batch_time);

        while (change_queue.shards[0].popTimed(0)) |job| {
            var j = job;
            j.deinit(allocator);
        }
        while (send_queue.popFrom(0)) |entry| entry.deinit();
    }

    // Warmup assertion: confirm last doc-id is present in SQLite.
    const last_id: DocId = @intCast((batch_len - 1) % distinct_doc_count);
    const warmup_record = try sth.readDoc(allocator, &ctx.engine, table_index, last_id, ns_id);
    try testing.expect(warmup_record != null);
    if (warmup_record) |r| r.deinit(allocator);

    // Timed iterations.
    for (0..iterations) |_| {
        var batch = std.ArrayList(WriteOp).empty;
        defer {
            for (batch.items) |op| op.deinit(ww_alloc);
            batch.deinit(allocator);
        }

        for (0..batch_len) |i| {
            const id: DocId = @intCast(i % distinct_doc_count);
            try batch.append(allocator, makeUpsertOp(ww_alloc, table_metadata, id, ns_id, @intCast(i)));
        }

        ctx.engine.write_worker.flush_wg.add(batch.items.len);

        var last_ns = std.Io.Clock.awake.now(std.testing.io).toNanoseconds();

        // Stage BC: full flushBatch (calls endOp internally, balancing the WaitGroup).
        // Includes BEGIN, N sqlite3_step() calls, COMMIT (WAL fsync to in-memory VFS),
        // ChangeQueue.push, and SendQueue.push.
        // In production on NVMe, COMMIT alone is ~3-5x slower than measured here due
        // to WAL file sync.
        var last_batch_time = std.Io.Clock.real.now(std.testing.io).toMilliseconds();
        ctx.engine.write_worker.flushBatch(&batch, &last_batch_time);
        var now_ns = std.Io.Clock.awake.now(std.testing.io).toNanoseconds();
        total_flush += @intCast(now_ns - last_ns);
        last_ns = now_ns;

        // Stage D: drains shard 0 of the ChangeQueue (num_shards=1 in tests).
        // In production, changes are sharded across N shards by (namespace_id,
        // table_index, doc_id) hash. D measures the single-shard happy path.
        var change_count: usize = 0;
        while (change_queue.shards[0].popTimed(0)) |job| {
            var j = job;
            defer j.deinit(allocator);
            change_count += j.changes.len;
        }
        try testing.expectEqual(distinct_doc_count, change_count);
        now_ns = std.Io.Clock.awake.now(std.testing.io).toNanoseconds();
        total_drain += @intCast(now_ns - last_ns);

        // Drain SendQueue (outcomes) to prevent arena leak.
        while (send_queue.popFrom(0)) |entry| entry.deinit();
    }

    const inv_iters: f64 = 1.0 / @as(f64, @floatFromInt(iterations));
    return .{
        .avg_flush = @as(f64, @floatFromInt(total_flush)) / 1e6 * inv_iters,
        .avg_drain = @as(f64, @floatFromInt(total_drain)) / 1e6 * inv_iters,
        .change_count = distinct_doc_count,
    };
}

test "WriteWorker: flushBatch throughput" {
    // Prod-shaped allocator: server.zig passes memory_strategy.generalAllocator()
    // into the engine. std.heap.smp_allocator's 10-frame stack capture dominates wall
    // time in Debug and distorts the throughput numbers.
    var prod_ms: MemoryStrategy = undefined;
    try prod_ms.init();
    defer prod_ms.deinit();
    const allocator = prod_ms.generalAllocator();

    // Disable auto-batching: test owns batch construction and flushBatch timing.
    const perf_cfg = config_state.Config.PerformanceConfig{
        .batch_writes = false,
        .batch_size = 1,
        .batch_timeout = 0,
        .statement_cache_size = 100,
    };
    var ctx: EngineTestContext = undefined;
    try ctx.initWithPerformance(allocator, "write_worker_perf", &.{items_table}, perf_cfg, .{
        .in_memory = true,
        .reader_pool_size = 1,
    });
    defer ctx.deinit();

    const is_debug = builtin.mode == .debug;
    const is_release_safe = builtin.mode == .safe;
    const is_tsan = builtin.sanitize_thread;

    // batch_len=10
    const r10 = try runBatchSweep(allocator, 10, 10, 10, if (is_tsan) 100 else if (is_debug) 100 else 500, &ctx);
    std.debug.print("flushBatch (batch_len=10) [ms]: flush={d:.3} drain={d:.3}\n", .{ r10.avg_flush, r10.avg_drain });

    // batch_len=100
    const r100 = try runBatchSweep(allocator, 100, 100, 100, if (is_tsan) 50 else if (is_debug) 50 else 200, &ctx);
    std.debug.print("flushBatch (batch_len=100) [ms]: flush={d:.3} drain={d:.3}\n", .{ r100.avg_flush, r100.avg_drain });

    // Production-sized batch over a table that already holds 512 rows.
    const r200 = try runBatchSweep(allocator, 200, 200, 512, if (is_debug) 5 else if (is_release_safe) 10 else 20, &ctx);
    std.debug.print("flushBatch (batch_len=200, seed_rows=512) [ms]: flush={d:.3} drain={d:.3}\n", .{ r200.avg_flush, r200.avg_drain });

    const r200_hot = try runBatchSweep(allocator, 200, 10, 512, if (is_debug) 5 else if (is_release_safe) 10 else 20, &ctx);
    std.debug.print("flushBatch (batch_len=200, distinct_docs=10) [ms]: flush={d:.3} drain={d:.3} changes={d}\n", .{ r200_hot.avg_flush, r200_hot.avg_drain, r200_hot.change_count });

    // 3x local median (CI variance budget), release bucket sized for ReleaseSafe;
    // 0.01 ms floor where the stage is below timer noise.
    const target_flush_10: f64 = if (is_tsan) 3.6 else if (is_debug) 2.1 else 0.31;
    const target_drain_10: f64 = if (is_tsan) 0.15 else if (is_debug) 0.015 else 0.01;
    const target_flush_100: f64 = if (is_tsan) 34.0 else if (is_debug) 21.0 else 3.2;
    const target_drain_100: f64 = if (is_tsan) 1.25 else if (is_debug) 0.13 else 0.078;

    try testing.expect(r10.avg_flush < target_flush_10);
    try testing.expect(r10.avg_drain < target_drain_10);
    try testing.expect(r100.avg_flush < target_flush_100);
    try testing.expect(r100.avg_drain < target_drain_100);
    try testing.expect(r200.avg_flush < r100.avg_flush * 4.0);
}

test "WriteWorker: session resolutions commit in batches" {
    const resolution_count = 2000;
    var prod_ms: MemoryStrategy = undefined;
    try prod_ms.init();
    defer prod_ms.deinit();
    const allocator = prod_ms.generalAllocator();

    const perf_cfg = config_state.Config.PerformanceConfig{
        .batch_writes = true,
        .batch_size = 500,
        .batch_timeout = 8,
        .statement_cache_size = 100,
    };
    const users_fields = [_]sth.Field{};
    const tables = [_]sth.Table{
        schema_helpers.makeTable("users", &users_fields),
        items_table,
    };
    // File-backed and synchronous=full: one commit per resolution would fsync
    // twice per client, which is exactly the storm this batch path removes.
    var ctx: EngineTestContext = undefined;
    try ctx.initWithPerformance(allocator, "resolve_batch_perf", &tables, perf_cfg, .{
        .in_memory = false,
        .reader_pool_size = 1,
        .synchronous = .full,
    });
    defer ctx.deinit();

    // The engine is started without a SessionResolver in tests, so drop the
    // per-resolution "resolver not set" warnings.
    const previous_log_level = std.testing.log_level;
    std.testing.log_level = .err;
    defer std.testing.log_level = previous_log_level;

    const started = std.Io.Timestamp.now(std.testing.io, .awake);
    for (0..resolution_count) |i| {
        var user_buf: [32]u8 = undefined;
        const user = try std.fmt.bufPrint(&user_buf, "resolve-user-{d}", .{i});
        try ctx.engine.enqueueSessionResolution(@intCast(i + 1), @intCast(i + 1), 0, 0, "resolve-perf", user, false);
    }
    try ctx.engine.flushPendingWrites();
    const elapsed_ms = @as(f64, @floatFromInt(started.untilNow(std.testing.io, .awake).toNanoseconds())) / std.time.ns_per_ms;

    std.debug.print("flushResolutions ({d} sessions) [ms]: {d:.1}\n", .{ resolution_count, elapsed_ms });
    try testing.expect(ctx.engine.cachedNamespaceId("resolve-perf") != null);
    try testing.expect(ctx.engine.cachedUserId(schema_system.global_namespace_id, "resolve-user-0") != null);
    try testing.expect(ctx.engine.cachedUserId(schema_system.global_namespace_id, "resolve-user-1999") != null);

    // Unbatched this is one namespace + one user commit per client (~4k fsyncs).
    const target_ms: f64 = if (builtin.sanitize_thread) 1200 else if (builtin.mode == .debug) 1000 else 600;
    try testing.expect(elapsed_ms < target_ms);
}

const FanoutFieldIndexes = struct {
    status: usize,
    title: usize,
    body: usize,
    priority: usize,
    score: usize,
    active_flag: usize,
    tags: usize,
};

fn makeFanoutUpsertOp(
    allocator: Allocator,
    table_index: usize,
    indexes: FanoutFieldIndexes,
    write_idx: usize,
    timestamp_us: i64,
) !WriteOp {
    const columns = try allocator.alloc(ColumnValue, 7);
    var built: usize = 0;
    errdefer {
        for (columns[0..built]) |col| col.value.deinit(allocator);
        allocator.free(columns);
    }

    {
        const status = try allocator.dupe(u8, if (write_idx % 2 == 0) "active" else "pending");
        columns[built] = .{ .index = indexes.status, .value = .{ .scalar = .{ .text = status } } };
        built += 1;
    }
    {
        const title = try allocator.alloc(u8, 120);
        columns[built] = .{ .index = indexes.title, .value = .{ .scalar = .{ .text = title } } };
        built += 1;
        @memset(title, 't');
        _ = try std.fmt.bufPrint(title, "title-{d}", .{write_idx});
    }
    {
        const body = try allocator.alloc(u8, 300);
        columns[built] = .{ .index = indexes.body, .value = .{ .scalar = .{ .text = body } } };
        built += 1;
        @memset(body, 'b');
        _ = try std.fmt.bufPrint(body, "body-{d}", .{write_idx});
    }
    columns[built] = .{ .index = indexes.priority, .value = .{ .scalar = .{ .integer = @intCast(write_idx % 10) } } };
    built += 1;
    columns[built] = .{ .index = indexes.score, .value = .{ .scalar = .{ .integer = @intCast(write_idx) } } };
    built += 1;
    columns[built] = .{ .index = indexes.active_flag, .value = .{ .scalar = .{ .boolean = write_idx % 3 != 0 } } };
    built += 1;
    {
        const tag_names = [_][]const u8{ "alpha", "beta", "delta", "gamma", "omega", "sigma", "theta", "zeta" };
        var tag_scalars: [tag_names.len]ScalarValue = undefined;
        for (&tag_scalars, tag_names) |*tag, name| tag.* = .{ .text = name };
        columns[built] = .{ .index = indexes.tags, .value = try tth.valArray(allocator, &tag_scalars) };
        built += 1;
    }

    return .{ .upsert = .{
        .table_index = table_index,
        .id = @intCast(write_idx + 1),
        .namespace_id = 1,
        .owner_doc_id = typed_doc_id.zero,
        .columns = columns,
        .timestamp = timestamp_us,
        .ack = .{ .conn_id = 77, .loop_id = 0, .msg_id = @intCast(write_idx + 1) },
    } };
}

const FanoutDrainState = struct {
    send_queue: *SendQueueType,
    stop: std.atomic.Value(bool) = .init(false),
    outcomes_seen: std.atomic.Value(usize) = .init(0),
    delta_deliveries: std.atomic.Value(usize) = .init(0),

    fn run(self: *FanoutDrainState) void {
        while (!self.stop.load(.acquire)) {
            var popped = false;
            for (0..self.send_queue.queues.len) |loop_id| {
                while (self.send_queue.popFrom(loop_id)) |entry| {
                    popped = true;
                    if (entry.items) |items| {
                        _ = self.delta_deliveries.fetchAdd(items.len, .monotonic);
                    } else {
                        _ = self.outcomes_seen.fetchAdd(1, .monotonic);
                    }
                    entry.deinit();
                }
            }
            if (!popped) std.atomic.spinLoopHint();
        }
    }
};

test "WriteWorker: write-under-fanout end-to-end throughput" {
    const is_debug = builtin.mode == .debug;
    const is_tsan = builtin.sanitize_thread;

    var prod_ms: MemoryStrategy = undefined;
    try prod_ms.init();
    defer prod_ms.deinit();
    const allocator = prod_ms.generalAllocator();

    var fields_arr = [_]sth.Field{
        schema_helpers.makeField("status", .text),
        schema_helpers.makeField("title", .text),
        schema_helpers.makeField("body", .text),
        schema_helpers.makeField("priority", .integer),
        schema_helpers.makeField("score", .integer),
        schema_helpers.makeField("active_flag", .boolean),
        schema_helpers.makeField("tags", .array),
    };
    const wide_table = schema_helpers.makeTable("items", &fields_arr);
    const perf_cfg = config_state.Config.PerformanceConfig{
        .batch_writes = true,
        .batch_size = 500,
        .batch_timeout = 8,
        .statement_cache_size = 100,
    };
    var ctx: EngineTestContext = undefined;
    try ctx.initWithPerformance(allocator, "write_under_fanout", &.{wide_table}, perf_cfg, .{
        .in_memory = true,
        .reader_pool_size = 1,
    });
    defer ctx.deinit();

    const change_queue = &(ctx.test_context.change_queue orelse return error.TestExpectedValue);
    const send_queue = &(ctx.test_context.send_queue orelse return error.TestExpectedValue);
    const table_metadata = try ctx.tableMetadata("items");
    const indexes = FanoutFieldIndexes{
        .status = table_metadata.fieldIndex("status") orelse return error.TestExpectedValue,
        .title = table_metadata.fieldIndex("title") orelse return error.TestExpectedValue,
        .body = table_metadata.fieldIndex("body") orelse return error.TestExpectedValue,
        .priority = table_metadata.fieldIndex("priority") orelse return error.TestExpectedValue,
        .score = table_metadata.fieldIndex("score") orelse return error.TestExpectedValue,
        .active_flag = table_metadata.fieldIndex("active_flag") orelse return error.TestExpectedValue,
        .tags = table_metadata.fieldIndex("tags") orelse return error.TestExpectedValue,
    };

    var sub_engine = SubscriptionEngine.init(testing.io, allocator);
    defer sub_engine.deinit();

    const group_count = 10;
    const subs_per_group: usize = if (is_debug or is_tsan) 50 else 200;
    for (0..group_count) |group| {
        for (0..subs_per_group) |slot| {
            const idx = group * subs_per_group + slot;
            var filter = try qth.makeFilterWithConditions(allocator, &[_]query_ast.Condition{
                .{
                    .field_index = indexes.priority,
                    .op = .eq,
                    .value = tth.valInt(@intCast(group)),
                    .field_type = .integer,
                    .items_type = null,
                },
            });
            defer filter.deinit(allocator);
            try sub_engine.subscribe(1, table_metadata.index, filter, 1_000_000 + idx, idx, 0);
        }
    }
    ctx.engine.write_worker.subscription_count = &sub_engine.active_count;

    var drain_state = FanoutDrainState{ .send_queue = send_queue };
    var drain_thread: ?std.Thread = try std.Thread.spawn(.{}, FanoutDrainState.run, .{&drain_state});
    defer {
        if (drain_thread) |thread| {
            drain_state.stop.store(true, .release);
            thread.join();
        }
    }

    var pool = try SubscriptionWorkerPool.init(
        allocator,
        4,
        change_queue,
        &sub_engine,
        &ctx.memory_strategy,
        &ctx.schema,
        send_queue,
        null,
        null,
    );
    defer {
        ctx.engine.write_worker.stop();
        pool.stop();
        pool.deinit();
    }
    try pool.start();

    const total_writes: usize = if (is_tsan) 600 else if (is_debug) 1_000 else 10_000;
    const expected_deltas = total_writes * subs_per_group;
    const ww_alloc = ctx.engine.write_worker.allocator;

    const start_ns = std.Io.Clock.awake.now(testing.io).toNanoseconds();
    for (0..total_writes) |i| {
        const op = try makeFanoutUpsertOp(
            ww_alloc,
            table_metadata.index,
            indexes,
            i,
            std.Io.Clock.real.now(testing.io).toMicroseconds(),
        );
        ctx.engine.enqueueWriteOp(op) catch |err| {
            op.deinit(ww_alloc);
            return err;
        };
    }

    const deadline_ns = start_ns + 60 * std.time.ns_per_s;
    var outcomes = drain_state.outcomes_seen.load(.monotonic);
    var deliveries = drain_state.delta_deliveries.load(.monotonic);
    while (outcomes != total_writes or deliveries != expected_deltas) {
        if (std.Io.Clock.awake.now(testing.io).toNanoseconds() >= deadline_ns) break;
        try std.Thread.yield();
        outcomes = drain_state.outcomes_seen.load(.monotonic);
        deliveries = drain_state.delta_deliveries.load(.monotonic);
    }
    const end_ns = std.Io.Clock.awake.now(testing.io).toNanoseconds();
    const elapsed_ms = @as(f64, @floatFromInt(end_ns - start_ns)) / std.time.ns_per_ms;
    const commits_per_sec = @as(f64, @floatFromInt(total_writes)) / (elapsed_ms / 1000.0);
    std.debug.print("write-under-fanout: writes={d} fanout={d} elapsed_ms={d:.1} write_commits_per_sec={d:.1}\n", .{
        total_writes,
        subs_per_group,
        elapsed_ms,
        commits_per_sec,
    });

    // 3x baseline median (CI variance budget), measured on the pre-PR benchmark.
    const target_ms: f64 = if (is_tsan) 750.0 else if (is_debug) 250.0 else 750.0;
    try testing.expectEqual(total_writes, outcomes);
    try testing.expectEqual(expected_deltas, deliveries);
    try testing.expect(elapsed_ms < target_ms);

    drain_state.stop.store(true, .release);
    if (drain_thread) |thread| {
        thread.join();
        drain_thread = null;
    }
}
