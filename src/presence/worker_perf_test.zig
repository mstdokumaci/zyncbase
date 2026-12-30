const builtin = @import("builtin");
const std = @import("std");

const msgpack = @import("../msgpack_utils.zig");
const typed_doc_id = @import("../typed/doc_id.zig");
const th = @import("test_helpers.zig");
const SendQueueType = @import("../connection/send_queue.zig").SendQueue;
const MemoryStrategy = @import("../memory/strategy.zig").MemoryStrategy;
const PresenceManager = @import("manager.zig").PresenceManager;
const PresenceWorker = @import("worker.zig").PresenceWorker;

const testing = std.testing;
const freeTestFields = th.freeTestFields;
const makePresencePatch = th.makePresencePatch;
const makeTestSharedSingleField = th.makeTestSharedSingleField;
const makeTestUserFields = th.makeTestUserFields;

const namespace_id: i64 = 1;
const subscriber_count: usize = 1_000;
const update_count: usize = 10;

const TestNotifier = struct {
    called: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),

    fn notify(ctx: ?*anyopaque) void {
        const self: *TestNotifier = @ptrCast(@alignCast(ctx));
        _ = self.called.fetchAdd(1, .monotonic);
    }
};

const LatencyNotifier = struct {
    completion: std.Io.Event = .unset,

    fn notify(ctx: ?*anyopaque) void {
        const self: *LatencyNotifier = @ptrCast(@alignCast(ctx));
        self.completion.set(testing.io);
    }
};

const IterationResult = struct {
    update_ns: u64,
    flush_ns: u64,
    drain_ns: u64,
    queue_entries: usize,
    deliveries: usize,
};

fn drainQueue(send_queue: *SendQueueType) struct { queue_entries: usize, deliveries: usize } {
    var queue_entries: usize = 0;
    var deliveries: usize = 0;
    for (0..4) |loop| {
        while (send_queue.popFrom(loop)) |entry| {
            queue_entries += 1;
            deliveries += if (entry.items) |items| items.len else 1;
            entry.deinit();
        }
    }
    return .{ .queue_entries = queue_entries, .deliveries = deliveries };
}

fn runIteration(
    worker: *PresenceWorker,
    manager: *PresenceManager,
    send_queue: *SendQueueType,
    patch: msgpack.Payload,
) !IterationResult {
    var last_ns = std.Io.Clock.awake.now(testing.io).toNanoseconds();
    for (0..update_count) |i| {
        const user_id: typed_doc_id.DocId = @intCast(i + 1);
        try manager.setUser(namespace_id, user_id, 1, patch);
    }
    var now_ns = std.Io.Clock.awake.now(testing.io).toNanoseconds();
    const update_ns: u64 = @intCast(now_ns - last_ns);
    last_ns = now_ns;

    worker.flush();
    now_ns = std.Io.Clock.awake.now(testing.io).toNanoseconds();
    const flush_ns: u64 = @intCast(now_ns - last_ns);
    last_ns = now_ns;

    const drained = drainQueue(send_queue);
    now_ns = std.Io.Clock.awake.now(testing.io).toNanoseconds();

    return .{
        .update_ns = update_ns,
        .flush_ns = flush_ns,
        .drain_ns = @intCast(now_ns - last_ns),
        .queue_entries = drained.queue_entries,
        .deliveries = drained.deliveries,
    };
}

fn expectWorkload(result: IterationResult) !void {
    try testing.expectEqual(subscriber_count, result.deliveries);
    try testing.expectEqual(@as(usize, 1), result.queue_entries);
}

test "PresenceWorker: batched user update fanout throughput" {
    var memory_strategy: MemoryStrategy = undefined;
    try memory_strategy.init();
    defer memory_strategy.deinit();
    const allocator = memory_strategy.generalAllocator();

    const user_fields = try makeTestUserFields(allocator);
    defer freeTestFields(allocator, user_fields);
    const shared_fields = try makeTestSharedSingleField(allocator);
    defer freeTestFields(allocator, shared_fields);

    var manager: PresenceManager = undefined;
    manager.init(testing.io, allocator, user_fields, shared_fields);
    defer manager.deinit();

    var send_queue = try SendQueueType.init(allocator);
    defer {
        _ = drainQueue(&send_queue);
        send_queue.deinit();
    }

    var notifier: TestNotifier = .{};
    var worker: PresenceWorker = undefined;
    try worker.init(allocator, &memory_strategy, &manager, &send_queue, .{}, TestNotifier.notify, &notifier);
    defer worker.deinit();

    for (0..subscriber_count) |i| {
        _ = try manager.onSubscribeUser(namespace_id, @intCast(i + 1), 0);
    }

    var patch = try makePresencePatch(allocator, &.{
        .{ .idx = 0, .value = .{ .float = 100.0 } },
        .{ .idx = 1, .value = .{ .float = 200.0 } },
        .{ .idx = 2, .value = try msgpack.Payload.strToPayload("active", allocator) },
    });
    defer patch.free(allocator);

    // Seed users, then flush and drain their join batch so timed iterations
    // exercise updates. Reset the notifier so only timed flushes count.
    for (0..update_count) |i| {
        try manager.setUser(namespace_id, @intCast(i + 1), 1, patch);
    }
    worker.flush();
    _ = drainQueue(&send_queue);
    notifier.called.store(0, .monotonic);

    for (0..5) |_| {
        const result = try runIteration(&worker, &manager, &send_queue, patch);
        try expectWorkload(result);
    }

    const iterations: usize = if (builtin.sanitize_thread) 50 else if (builtin.mode == .debug) 100 else 500;
    var total_update: u64 = 0;
    var total_flush: u64 = 0;
    var total_drain: u64 = 0;

    for (0..iterations) |_| {
        const result = try runIteration(&worker, &manager, &send_queue, patch);
        try expectWorkload(result);
        total_update += result.update_ns;
        total_flush += result.flush_ns;
        total_drain += result.drain_ns;
    }
    try testing.expectEqual(@as(u32, @intCast(iterations + 5)), notifier.called.load(.monotonic));

    const inv_iterations = 1.0 / @as(f64, @floatFromInt(iterations));
    const avg_update = @as(f64, @floatFromInt(total_update)) / 1e6 * inv_iterations;
    const avg_flush = @as(f64, @floatFromInt(total_flush)) / 1e6 * inv_iterations;
    const avg_drain = @as(f64, @floatFromInt(total_drain)) / 1e6 * inv_iterations;
    const avg_total = avg_update + avg_flush + avg_drain;

    std.debug.print(
        "Presence fanout (1k subscribers / 10 updates) per stage [ms]: update(A)={d:.3} flush(B)={d:.3} drain(C)={d:.3} total={d:.3}\n",
        .{ avg_update, avg_flush, avg_drain, avg_total },
    );

    const is_debug = builtin.mode == .debug;
    const is_tsan = builtin.sanitize_thread;
    // 3x local median (CI variance budget), release bucket sized for ReleaseSafe.
    // TSan targets sized for Docker-on-macOS TSan overhead (~3x native).
    const target_update: f64 = if (is_tsan) 0.8 else if (is_debug) 0.08 else 0.012;
    const target_flush: f64 = if (is_tsan) 1.3 else if (is_debug) 0.12 else 0.025;
    const target_drain: f64 = if (is_tsan) 0.03 else if (is_debug) 0.01 else 0.005;
    const target_total: f64 = if (is_tsan) 2.2 else if (is_debug) 0.25 else 0.05;

    try testing.expect(avg_update < target_update);
    try testing.expect(avg_flush < target_flush);
    try testing.expect(avg_drain < target_drain);
    try testing.expect(avg_total < target_total);
}

test "PresenceWorker: high-density multi-loop fanout (500 writers x 2 ticks, 5k subscribers)" {
    var memory_strategy: MemoryStrategy = undefined;
    try memory_strategy.init();
    defer memory_strategy.deinit();
    const allocator = memory_strategy.generalAllocator();

    const user_fields = try makeTestUserFields(allocator);
    defer freeTestFields(allocator, user_fields);
    const shared_fields = try makeTestSharedSingleField(allocator);
    defer freeTestFields(allocator, shared_fields);

    var manager: PresenceManager = undefined;
    manager.init(testing.io, allocator, user_fields, shared_fields);
    defer manager.deinit();

    var send_queue = try SendQueueType.init(allocator);
    defer {
        _ = drainQueue(&send_queue);
        send_queue.deinit();
    }

    var notifier: TestNotifier = .{};
    var worker: PresenceWorker = undefined;
    try worker.init(allocator, &memory_strategy, &manager, &send_queue, .{}, TestNotifier.notify, &notifier);
    defer worker.deinit();

    for (0..5_000) |i| {
        _ = try manager.onSubscribeUser(namespace_id, @intCast(i + 1), @intCast(i % 4));
    }

    var seed_patch = try makePresencePatch(allocator, &.{
        .{ .idx = 0, .value = .{ .float = 1.0 } },
    });
    defer seed_patch.free(allocator);
    for (0..500) |i| {
        try manager.setUser(namespace_id, @intCast(i + 1), 1, seed_patch);
    }
    worker.flush();
    _ = drainQueue(&send_queue);
    notifier.called.store(0, .monotonic);

    const iterations: usize = if (builtin.sanitize_thread) 5 else if (builtin.mode == .debug) 10 else 50;
    var total_update: u64 = 0;
    var total_flush: u64 = 0;
    var total_drain: u64 = 0;

    for (0..iterations) |_| {
        var last_ns = std.Io.Clock.awake.now(testing.io).toNanoseconds();
        for (0..500) |j| {
            const user_id: typed_doc_id.DocId = @intCast((j % 500) + 1);
            var patch_a = try makePresencePatch(allocator, &.{
                .{ .idx = 0, .value = .{ .float = @floatFromInt(j + 1) } },
            });
            defer patch_a.free(allocator);
            try manager.setUser(namespace_id, user_id, 1, patch_a);
            var patch_b = try makePresencePatch(allocator, &.{
                .{ .idx = 1, .value = .{ .float = @floatFromInt(j + 2) } },
            });
            defer patch_b.free(allocator);
            try manager.setUser(namespace_id, user_id, 1, patch_b);
        }
        var now_ns = std.Io.Clock.awake.now(testing.io).toNanoseconds();
        total_update += @intCast(now_ns - last_ns);
        last_ns = now_ns;

        worker.flush();
        now_ns = std.Io.Clock.awake.now(testing.io).toNanoseconds();
        total_flush += @intCast(now_ns - last_ns);
        last_ns = now_ns;

        const drained = drainQueue(&send_queue);
        now_ns = std.Io.Clock.awake.now(testing.io).toNanoseconds();
        total_drain += @intCast(now_ns - last_ns);
        try testing.expectEqual(@as(usize, 5_000), drained.deliveries);
        try testing.expectEqual(@as(usize, 4), drained.queue_entries);
    }

    const inv_iterations = 1.0 / @as(f64, @floatFromInt(iterations));
    const avg_update = @as(f64, @floatFromInt(total_update)) / 1e6 * inv_iterations;
    const avg_flush = @as(f64, @floatFromInt(total_flush)) / 1e6 * inv_iterations;
    const avg_drain = @as(f64, @floatFromInt(total_drain)) / 1e6 * inv_iterations;
    const avg_total = avg_update + avg_flush + avg_drain;

    std.debug.print(
        "Presence high-density fanout (5k subscribers / 500 writers x 2 ticks) per stage [ms]: update(A)={d:.3} flush(B)={d:.3} drain(C)={d:.3} total={d:.3}\n",
        .{ avg_update, avg_flush, avg_drain, avg_total },
    );

    const is_debug = builtin.mode == .debug;
    const is_tsan = builtin.sanitize_thread;
    const target_update: f64 = if (is_tsan) 60.0 else if (is_debug) 6.0 else 1.0;
    const target_flush: f64 = if (is_tsan) 25.0 else if (is_debug) 2.5 else 0.5;
    const target_drain: f64 = if (is_tsan) 0.8 else if (is_debug) 0.05 else 0.02;
    const target_total: f64 = if (is_tsan) 85.0 else if (is_debug) 9.0 else 1.6;

    try testing.expect(avg_update < target_update);
    try testing.expect(avg_flush < target_flush);
    try testing.expect(avg_drain < target_drain);
    try testing.expect(avg_total < target_total);

    // One untimed pass to decode a delivery and confirm coalescing: 1,000
    // setUser calls collapse to exactly 500 unique-user entries.
    for (0..500) |j| {
        const user_id: typed_doc_id.DocId = @intCast((j % 500) + 1);
        var patch_a = try makePresencePatch(allocator, &.{
            .{ .idx = 0, .value = .{ .float = @floatFromInt(j + 1) } },
        });
        defer patch_a.free(allocator);
        try manager.setUser(namespace_id, user_id, 1, patch_a);
        var patch_b = try makePresencePatch(allocator, &.{
            .{ .idx = 1, .value = .{ .float = @floatFromInt(j + 2) } },
        });
        defer patch_b.free(allocator);
        try manager.setUser(namespace_id, user_id, 1, patch_b);
    }
    worker.flush();

    var validated = false;
    for (0..4) |loop| {
        while (send_queue.popFrom(loop)) |entry| {
            defer entry.deinit();
            if (validated) continue;
            const items = entry.items orelse continue;
            if (items.len == 0) continue;
            var reader: std.Io.Reader = .fixed(items[0].data);
            const decoded = try msgpack.decode(allocator, &reader);
            defer decoded.free(allocator);
            try testing.expectEqual(@as(usize, 500), decoded.arr[1].arr.len);
            validated = true;
        }
    }
    try testing.expect(validated);
}

test "PresenceWorker: sparse update latency" {
    var memory_strategy: MemoryStrategy = undefined;
    try memory_strategy.init();
    defer memory_strategy.deinit();
    const allocator = memory_strategy.generalAllocator();

    const user_fields = try makeTestUserFields(allocator);
    defer freeTestFields(allocator, user_fields);
    const shared_fields = try makeTestSharedSingleField(allocator);
    defer freeTestFields(allocator, shared_fields);

    var manager: PresenceManager = undefined;
    manager.init(testing.io, allocator, user_fields, shared_fields);
    defer manager.deinit();

    var send_queue = try SendQueueType.init(allocator);
    defer {
        _ = drainQueue(&send_queue);
        send_queue.deinit();
    }

    _ = try manager.onSubscribeUser(namespace_id, 1, 0);

    // Sparse updates flush at the age-window boundary: the window (not the
    // old fixed 2 ms tick) governs how long a lone update waits for company.
    var notifier: LatencyNotifier = .{};
    var worker: PresenceWorker = undefined;
    try worker.init(allocator, &memory_strategy, &manager, &send_queue, .{
        .timeout_ms = 40,
        .max_updates = 512,
    }, LatencyNotifier.notify, &notifier);
    try worker.spawn();
    defer {
        worker.stop();
        worker.deinit();
    }

    const patch = try makePresencePatch(allocator, &.{
        .{ .idx = 0, .value = .{ .float = 100.0 } },
    });
    defer patch.free(allocator);

    const iterations: usize = if (builtin.sanitize_thread) 10 else if (builtin.mode == .debug) 20 else 100;
    var samples: [iterations]u64 = undefined;
    const timeout: std.Io.Timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } };

    for (&samples) |*sample| {
        notifier.completion.reset();
        const started_ns = std.Io.Clock.awake.now(testing.io).toNanoseconds();
        try worker.enqueue(.{
            .op = .{ .set_user = .{
                .namespace_id = namespace_id,
                .conn_id = 1,
                .user_id = 1,
                .patch = try patch.deepClone(allocator),
            } },
            .allocator = allocator,
        });
        try notifier.completion.waitTimeout(testing.io, timeout);
        sample.* = @intCast(std.Io.Clock.awake.now(testing.io).toNanoseconds() - started_ns);

        const drained = drainQueue(&send_queue);
        try testing.expectEqual(@as(usize, 1), drained.deliveries);
        try testing.expectEqual(@as(usize, 1), drained.queue_entries);
    }

    std.mem.sort(u64, &samples, {}, comptime std.sort.asc(u64));
    const median_ns = samples[iterations / 2];
    const p95_ns = samples[(iterations * 95 - 1) / 100];
    std.debug.print("Presence worker enqueue-to-broadcast [ms]: median={d:.3} p95={d:.3}\n", .{
        @as(f64, @floatFromInt(median_ns)) / 1e6,
        @as(f64, @floatFromInt(p95_ns)) / 1e6,
    });

    // A lone update waits for company at least half the window, and the window
    // bounds it; the slack absorbs CI scheduling noise.
    try testing.expect(median_ns >= 20 * std.time.ns_per_ms);
    try testing.expect(p95_ns < 250 * std.time.ns_per_ms);
}
