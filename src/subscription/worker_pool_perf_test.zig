const builtin = @import("builtin");
const std = @import("std");

const query_ast = @import("../query/ast.zig");
const qth = @import("../query/test_helpers.zig");
const schema_helpers = @import("../schema/test_helpers.zig");
const sth = @import("../storage_engine_test_helpers.zig");
const typed_doc_id = @import("../typed/doc_id.zig");
const tth = @import("../typed/test_helpers.zig");
const wire_encode = @import("../wire/encode.zig");
const SendQueueType = @import("../connection/send_queue.zig").SendQueue;
const MemoryStrategy = @import("../memory/strategy.zig").MemoryStrategy;
const ChangeQueue = @import("change_queue.zig").ChangeQueue;
const RecordChange = @import("engine.zig").RecordChange;
const SubscriptionEngine = @import("engine.zig").SubscriptionEngine;
const SubscriptionWorker = @import("worker_pool.zig").SubscriptionWorker;

const testing = std.testing;

const TestContext = struct {
    allocator: std.mem.Allocator,
    memory_strategy: MemoryStrategy,
    change_queue: ChangeQueue,
    subscription_engine: SubscriptionEngine,
    send_queue: SendQueueType,
    schema: sth.Schema,
    notifier_called: std.atomic.Value(u32),

    fn init(self: *TestContext, allocator: std.mem.Allocator) !void {
        self.allocator = allocator;
        // SAFETY: Immediately initialized by init() call below.
        self.memory_strategy = undefined;
        try self.memory_strategy.init();
        self.change_queue = try ChangeQueue.init(testing.io, allocator, 1);
        self.subscription_engine = SubscriptionEngine.init(testing.io, allocator);
        self.send_queue = try SendQueueType.init(self.memory_strategy.generalAllocator());
        self.schema = try sth.createSchema(allocator, &.{
            schema_helpers.makeTable("items", &.{
                schema_helpers.makeField("status", .text),
            }),
        });
        self.notifier_called = std.atomic.Value(u32).init(0);
    }

    fn deinit(self: *TestContext) void {
        self.schema.deinit();
        for (0..4) |loop| {
            while (self.send_queue.popFrom(loop)) |entry| {
                entry.deinit();
            }
        }
        self.send_queue.deinit();
        self.subscription_engine.deinit();
        self.change_queue.deinit();
        self.memory_strategy.deinit();
    }

    fn notifierFn(ctx: ?*anyopaque) void {
        const counter: *std.atomic.Value(u32) = @ptrCast(@alignCast(ctx));
        _ = counter.fetchAdd(1, .monotonic);
    }
};

// Measures the full subscription fanout for one change that matches 5k of 10k subscribers,
// broken down by stage so regressions can be attributed to a specific stage:
//   A: handleRecordChange (filter evaluation + Match gathering)  : matching
//   B: encodeSetDeltaSuffix (delta encoding, once per change)     : suffix
//   C: dispatchDeltasToMatches (arena dupe + send_queue push)     : fan-out dispatch
//   D: drain send_queue (per-match pop + free)                    : consumer side
test "SubscriptionWorkerPool: dispatch fanout performance" {
    const allocator = std.heap.smp_allocator;
    var ctx: TestContext = undefined;
    try ctx.init(allocator);
    defer ctx.deinit();

    const table = ctx.schema.table("items") orelse return error.TestExpectedValue;

    // 10k subscriptions: 500 groups × 20 subscribers.
    // Even groups match (field_3 == 0), odd groups reject (field_3 == 999),
    // so a record with field_3 == 0 yields 5k matches (50% of 10k).
    const group_count = 500;
    const subs_per_group = 20;

    for (0..group_count) |i| {
        const match_val: i64 = if (i % 2 == 0) 0 else 999;
        var filter = try qth.makeFilterWithConditions(allocator, &[_]query_ast.Condition{
            .{ .field_index = 3, .op = .eq, .value = tth.valInt(match_val), .field_type = .integer, .items_type = null },
        });
        defer filter.deinit(allocator);

        for (0..subs_per_group) |j| {
            _ = try ctx.subscription_engine.subscribe(
                1,
                table.index,
                filter,
                @as(u64, @intCast(i + 1)),
                @as(u64, @intCast(j + 1)),
                0,
            );
        }
    }

    // Worker is constructed but never started: we drive dispatch synchronously
    // (no thread scheduling jitter) to isolate the fanout cost from worker plumbing.
    var worker = SubscriptionWorker.init(
        0,
        &ctx.change_queue,
        &ctx.subscription_engine,
        &ctx.memory_strategy,
        &ctx.schema,
        &ctx.send_queue,
        TestContext.notifierFn,
        &ctx.notifier_called,
    );

    const doc_id: typed_doc_id.DocId = 42;
    var new_record = try tth.recordFromValues(allocator, &.{tth.valInt(0)});
    defer new_record.deinit(allocator);
    new_record.values[0].deinit(allocator);
    new_record.values[0] = .{ .scalar = .{ .doc_id = doc_id } };

    const change = RecordChange{
        .namespace_id = 1,
        .table_index = table.index,
        .new_record = new_record,
        .old_record = null,
    };

    const is_debug = builtin.mode == .debug;
    const is_tsan = builtin.sanitize_thread;

    const iterations: usize = 500;
    const warmup: usize = 5;

    // Warm up (also confirms matching + dispatch + drain paths run end-to-end).
    // The expectEqual below guards the structural assumption: 500 groups × 20 subs × 50%
    // match rate = 5,000 matches. Without this, a broken filter or subscription setup
    // would silently measure a 0-match fast-path and pass all timing thresholds trivially.
    for (0..warmup) |_| {
        const handle = try ctx.memory_strategy.acquireArenaDeferred();
        var owns_handle = true;
        errdefer if (owns_handle) handle.release();
        const alloc = handle.allocator();
        const matches = try ctx.subscription_engine.handleRecordChange(change, alloc);
        try testing.expectEqual(@as(usize, 5000), matches.len);
        const set_suffix = try wire_encode.encodeSetDeltaSuffix(alloc, table.index, new_record, table);
        owns_handle = false;
        worker.dispatchDeltasToMatches(matches, set_suffix, null, handle);
        // dispatchDeltasToMatches owns the arena; the final pop in this drain releases it.
        var unique_messages: std.AutoHashMapUnmanaged(usize, void) = .empty;
        defer unique_messages.deinit(allocator);
        while (ctx.send_queue.popFrom(0)) |entry| {
            if (entry.items) |items| {
                for (items) |delivery| {
                    try unique_messages.put(allocator, @intFromPtr(delivery.data.ptr), {});
                }
            } else {
                try unique_messages.put(allocator, @intFromPtr(entry.data.ptr), {});
            }
            entry.deinit();
        }
        try testing.expectEqual(@as(u32, subs_per_group), unique_messages.count());
    }

    var total_a: u64 = 0;
    var total_b: u64 = 0;
    var total_c: u64 = 0;
    var total_d: u64 = 0;

    for (0..iterations) |_| {
        const handle = try ctx.memory_strategy.acquireArenaDeferred();
        errdefer handle.release();
        const alloc = handle.allocator();

        // Single timer with lap() so inter-stage bookkeeping is included in the
        // total rather than silently lost to repeated Timer.start() syscalls.
        var last_ns = std.Io.Clock.awake.now(std.testing.io).toNanoseconds();
        const matches = try ctx.subscription_engine.handleRecordChange(change, alloc);
        var now_ns = std.Io.Clock.awake.now(std.testing.io).toNanoseconds();
        total_a += @intCast(now_ns - last_ns);
        last_ns = now_ns;

        const set_suffix = try wire_encode.encodeSetDeltaSuffix(alloc, table.index, new_record, table);
        now_ns = std.Io.Clock.awake.now(std.testing.io).toNanoseconds();
        total_b += @intCast(now_ns - last_ns);
        last_ns = now_ns;

        // Note: notifier callback is a counter increment, not a futex/semaphore
        // wake: C understates the real OS-level notification cost in production.
        worker.dispatchDeltasToMatches(matches, set_suffix, null, handle);
        now_ns = std.Io.Clock.awake.now(std.testing.io).toNanoseconds();
        total_c += @intCast(now_ns - last_ns);
        last_ns = now_ns;

        // Same-thread cache-warm drain. Real consumer is on a separate thread with
        // cache-cold access: D understates production consumer latency.
        // The final pop releases the arena back to the pool.
        while (ctx.send_queue.popFrom(0)) |entry| {
            entry.deinit();
        }
        now_ns = std.Io.Clock.awake.now(std.testing.io).toNanoseconds();
        total_d += @intCast(now_ns - last_ns);
    }

    const inv_iters: f64 = 1.0 / @as(f64, @floatFromInt(iterations));
    const avg_a = @as(f64, @floatFromInt(total_a)) / 1e6 * inv_iters;
    const avg_b = @as(f64, @floatFromInt(total_b)) / 1e6 * inv_iters;
    const avg_c = @as(f64, @floatFromInt(total_c)) / 1e6 * inv_iters;
    const avg_d = @as(f64, @floatFromInt(total_d)) / 1e6 * inv_iters;
    const avg_total = avg_a + avg_b + avg_c + avg_d;

    std.debug.print(
        "Fanout (10k subs / 5k matches) per stage [ms]: matching(A)={d:.3} suffix(B)={d:.6} dispatch(C)={d:.3} drain(D)={d:.3} total={d:.3}\n",
        .{ avg_a, avg_b, avg_c, avg_d, avg_total },
    );

    // 3x local median (CI variance budget), release bucket sized for ReleaseSafe;
    // 0.01 ms floor where the stage is below timer noise.
    // TSan targets sized for Docker-on-macOS TSan overhead (~3x native).
    const target_a: f64 = if (is_tsan) 7.5 else if (is_debug) 1.8 else 0.12;
    const target_b: f64 = if (is_tsan) 0.04 else 0.01;
    const target_c: f64 = if (is_tsan) 2.4 else if (is_debug) 0.54 else 0.21;
    const target_d: f64 = if (is_tsan) 0.02 else 0.01;
    const target_total: f64 = if (is_tsan) 10 else if (is_debug) 2.3 else 0.33;

    try testing.expect(avg_a < target_a);
    try testing.expect(avg_b < target_b);
    try testing.expect(avg_c < target_c);
    try testing.expect(avg_d < target_d);
    try testing.expect(avg_total < target_total);
}

// Same workload as the 1-loop test above, with all 4 event loops in play:
// every matching group splits its 20 subscribers across the 4 loops so each
// change produces 4 queue entries instead of 1.
test "SubscriptionWorkerPool: 4-loop fanout performance" {
    const allocator = std.heap.smp_allocator;
    var ctx: TestContext = undefined;
    try ctx.init(allocator);
    defer ctx.deinit();

    const table = ctx.schema.table("items") orelse return error.TestExpectedValue;

    const group_count = 500;
    const subs_per_group = 20;

    for (0..group_count) |i| {
        const match_val: i64 = if (i % 2 == 0) 0 else 999;
        var filter = try qth.makeFilterWithConditions(allocator, &[_]query_ast.Condition{
            .{ .field_index = 3, .op = .eq, .value = tth.valInt(match_val), .field_type = .integer, .items_type = null },
        });
        defer filter.deinit(allocator);

        for (0..subs_per_group) |j| {
            _ = try ctx.subscription_engine.subscribe(
                1,
                table.index,
                filter,
                @as(u64, @intCast(i + 1)),
                @as(u64, @intCast(j + 1)),
                @intCast((i + j) % 4),
            );
        }
    }

    var worker = SubscriptionWorker.init(
        0,
        &ctx.change_queue,
        &ctx.subscription_engine,
        &ctx.memory_strategy,
        &ctx.schema,
        &ctx.send_queue,
        TestContext.notifierFn,
        &ctx.notifier_called,
    );

    const doc_id: typed_doc_id.DocId = 42;
    var new_record = try tth.recordFromValues(allocator, &.{tth.valInt(0)});
    defer new_record.deinit(allocator);
    new_record.values[0].deinit(allocator);
    new_record.values[0] = .{ .scalar = .{ .doc_id = doc_id } };

    const change = RecordChange{
        .namespace_id = 1,
        .table_index = table.index,
        .new_record = new_record,
        .old_record = null,
    };

    const is_debug = builtin.mode == .debug;
    const is_tsan = builtin.sanitize_thread;

    const iterations: usize = 500;
    const warmup: usize = 5;

    for (0..warmup) |_| {
        const handle = try ctx.memory_strategy.acquireArenaDeferred();
        var owns_handle = true;
        errdefer if (owns_handle) handle.release();
        const alloc = handle.allocator();
        const matches = try ctx.subscription_engine.handleRecordChange(change, alloc);
        try testing.expectEqual(@as(usize, 5000), matches.len);
        const set_suffix = try wire_encode.encodeSetDeltaSuffix(alloc, table.index, new_record, table);
        const notifies_before = ctx.notifier_called.load(.monotonic);
        owns_handle = false;
        worker.dispatchDeltasToMatches(matches, set_suffix, null, handle);
        try testing.expectEqual(notifies_before + 1, ctx.notifier_called.load(.monotonic));

        var unique_messages: std.AutoHashMapUnmanaged(usize, void) = .empty;
        defer unique_messages.deinit(allocator);
        var deliveries: usize = 0;
        for (0..4) |loop| {
            while (ctx.send_queue.popFrom(loop)) |entry| {
                if (entry.items) |items| {
                    for (items) |delivery| {
                        try unique_messages.put(allocator, @intFromPtr(delivery.data.ptr), {});
                        deliveries += 1;
                    }
                } else {
                    try unique_messages.put(allocator, @intFromPtr(entry.data.ptr), {});
                    deliveries += 1;
                }
                entry.deinit();
            }
        }
        try testing.expectEqual(@as(u32, subs_per_group), unique_messages.count());
        try testing.expectEqual(@as(usize, 5000), deliveries);
    }

    var total_a: u64 = 0;
    var total_b: u64 = 0;
    var total_c: u64 = 0;
    var total_d: u64 = 0;

    for (0..iterations) |_| {
        const handle = try ctx.memory_strategy.acquireArenaDeferred();
        var owns_handle = true;
        errdefer if (owns_handle) handle.release();
        const alloc = handle.allocator();

        var last_ns = std.Io.Clock.awake.now(std.testing.io).toNanoseconds();
        const matches = try ctx.subscription_engine.handleRecordChange(change, alloc);
        var now_ns = std.Io.Clock.awake.now(std.testing.io).toNanoseconds();
        total_a += @intCast(now_ns - last_ns);
        last_ns = now_ns;

        const set_suffix = try wire_encode.encodeSetDeltaSuffix(alloc, table.index, new_record, table);
        now_ns = std.Io.Clock.awake.now(std.testing.io).toNanoseconds();
        total_b += @intCast(now_ns - last_ns);
        last_ns = now_ns;

        owns_handle = false;
        worker.dispatchDeltasToMatches(matches, set_suffix, null, handle);
        now_ns = std.Io.Clock.awake.now(std.testing.io).toNanoseconds();
        total_c += @intCast(now_ns - last_ns);
        last_ns = now_ns;

        // Draining 4 queues sequentially understates real reactor parallelism
        // and contention, just as the 1-loop test's same-thread drain does.
        for (0..4) |loop| {
            while (ctx.send_queue.popFrom(loop)) |entry| {
                entry.deinit();
            }
        }
        now_ns = std.Io.Clock.awake.now(std.testing.io).toNanoseconds();
        total_d += @intCast(now_ns - last_ns);
    }

    const inv_iters: f64 = 1.0 / @as(f64, @floatFromInt(iterations));
    const avg_a = @as(f64, @floatFromInt(total_a)) / 1e6 * inv_iters;
    const avg_b = @as(f64, @floatFromInt(total_b)) / 1e6 * inv_iters;
    const avg_c = @as(f64, @floatFromInt(total_c)) / 1e6 * inv_iters;
    const avg_d = @as(f64, @floatFromInt(total_d)) / 1e6 * inv_iters;
    const avg_total = avg_a + avg_b + avg_c + avg_d;

    std.debug.print(
        "4-loop Fanout (10k subs / 5k matches) per stage [ms]: matching(A)={d:.3} suffix(B)={d:.6} dispatch(C)={d:.3} drain(D)={d:.3} total={d:.3}\n",
        .{ avg_a, avg_b, avg_c, avg_d, avg_total },
    );

    // Local medians [ms] A/B/C/D/total: ReleaseSafe 0.053/0.00042/0.070/0.000/0.124,
    // Debug 0.453/0.0016/0.259/0.001/0.714, TSan 6.887/0.028/2.643/0.015/9.573.
    // Budgets ~3x median, 0.01 ms floor below timer noise.
    const target_a: f64 = if (is_tsan) 21 else if (is_debug) 1.4 else 0.17;
    const target_b: f64 = if (is_tsan) 0.09 else 0.01;
    const target_c: f64 = if (is_tsan) 8 else if (is_debug) 0.8 else 0.22;
    const target_d: f64 = if (is_tsan) 0.05 else 0.01;
    const target_total: f64 = if (is_tsan) 30 else if (is_debug) 2.2 else 0.4;

    try testing.expect(avg_a < target_a);
    try testing.expect(avg_b < target_b);
    try testing.expect(avg_c < target_c);
    try testing.expect(avg_d < target_d);
    try testing.expect(avg_total < target_total);
}
