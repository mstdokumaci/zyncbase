const builtin = @import("builtin");
const std = @import("std");

const msgpack = @import("../msgpack_utils.zig");
const typed_doc_id = @import("../typed/doc_id.zig");
const wire_encode = @import("../wire/encode.zig");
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
    batch_ns: u64,
    dispatch_ns: u64,
    drain_ns: u64,
    batch_count: usize,
    batch_namespace_id: i64,
    shared_batch_count: usize,
    update_count: usize,
    subscriber_count: usize,
    message_count: usize,
};

fn deinitBatches(comptime Batch: type, batches: *std.ArrayList(Batch), allocator: std.mem.Allocator) void {
    for (batches.items) |*batch| {
        for (batch.updates.items) |*update| update.patch.free(allocator);
        batch.updates.deinit(allocator);
        batch.subscribers.deinit(allocator);
    }
    batches.deinit(allocator);
}

fn discardPending(manager: *PresenceManager) !void {
    var user_batches = std.ArrayList(PresenceManager.UserUpdateBatch).empty;
    defer deinitBatches(PresenceManager.UserUpdateBatch, &user_batches, manager.allocator);
    var shared_batches = std.ArrayList(PresenceManager.SharedUpdateBatch).empty;
    defer deinitBatches(PresenceManager.SharedUpdateBatch, &shared_batches, manager.allocator);
    try manager.drainPendingBatches(&user_batches, &shared_batches);
}

fn runIteration(
    allocator: std.mem.Allocator,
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

    manager.evictExpiredGracePeriods();

    var user_batches = std.ArrayList(PresenceManager.UserUpdateBatch).empty;
    var shared_batches = std.ArrayList(PresenceManager.SharedUpdateBatch).empty;
    var batches_owned = true;
    defer if (batches_owned) {
        deinitBatches(PresenceManager.UserUpdateBatch, &user_batches, allocator);
        deinitBatches(PresenceManager.SharedUpdateBatch, &shared_batches, allocator);
    };
    try manager.drainPendingBatches(&user_batches, &shared_batches);
    now_ns = std.Io.Clock.awake.now(testing.io).toNanoseconds();
    const batch_ns: u64 = @intCast(now_ns - last_ns);
    last_ns = now_ns;

    const batch_count = user_batches.items.len;
    const batch_namespace_id = if (batch_count == 1) user_batches.items[0].namespace_id else 0;
    const shared_batch_count = shared_batches.items.len;
    const drained_update_count = if (batch_count == 1) user_batches.items[0].updates.items.len else 0;
    const drained_subscriber_count = if (batch_count == 1) user_batches.items[0].subscribers.items.len else 0;

    const pushed_user = worker.dispatchBatches(
        user_batches.items,
        &wire_encode.presence_broadcast_header,
        wire_encode.encodePresenceBroadcastSuffix,
        "user",
    );
    const pushed_shared = worker.dispatchBatches(
        shared_batches.items,
        &wire_encode.shared_state_broadcast_header,
        wire_encode.encodeSharedStateBroadcastSuffix,
        "shared",
    );
    if (pushed_user or pushed_shared) worker.notifier.notify();
    now_ns = std.Io.Clock.awake.now(testing.io).toNanoseconds();
    const dispatch_ns: u64 = @intCast(now_ns - last_ns);

    deinitBatches(PresenceManager.UserUpdateBatch, &user_batches, allocator);
    deinitBatches(PresenceManager.SharedUpdateBatch, &shared_batches, allocator);
    batches_owned = false;
    // Batch cleanup follows production ordering but is excluded from stage timings.
    last_ns = std.Io.Clock.awake.now(testing.io).toNanoseconds();

    var message_count: usize = 0;
    while (send_queue.popFrom(0)) |entry| {
        entry.deinit();
        message_count += 1;
    }
    now_ns = std.Io.Clock.awake.now(testing.io).toNanoseconds();

    return .{
        .update_ns = update_ns,
        .batch_ns = batch_ns,
        .dispatch_ns = dispatch_ns,
        .drain_ns = @intCast(now_ns - last_ns),
        .batch_count = batch_count,
        .batch_namespace_id = batch_namespace_id,
        .shared_batch_count = shared_batch_count,
        .update_count = drained_update_count,
        .subscriber_count = drained_subscriber_count,
        .message_count = message_count,
    };
}

fn expectWorkload(result: IterationResult) !void {
    try testing.expectEqual(@as(usize, 1), result.batch_count);
    try testing.expectEqual(namespace_id, result.batch_namespace_id);
    try testing.expectEqual(@as(usize, 0), result.shared_batch_count);
    try testing.expectEqual(update_count, result.update_count);
    try testing.expectEqual(subscriber_count, result.subscriber_count);
    try testing.expectEqual(subscriber_count, result.message_count);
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
        while (send_queue.popFrom(0)) |entry| entry.deinit();
        send_queue.deinit();
    }

    var notifier: TestNotifier = .{};
    var worker: PresenceWorker = undefined;
    try worker.init(allocator, &memory_strategy, &manager, &send_queue, .{}, TestNotifier.notify, &notifier);
    defer worker.deinit();

    for (0..subscriber_count) |i| {
        var snapshot = try manager.onSubscribeUser(namespace_id, @intCast(i + 1), @intCast(i + 1), 0);
        snapshot.deinit(allocator);
    }

    var patch = try makePresencePatch(allocator, &.{
        .{ .idx = 0, .value = .{ .float = 100.0 } },
        .{ .idx = 1, .value = .{ .float = 200.0 } },
        .{ .idx = 2, .value = try msgpack.Payload.strToPayload("active", allocator) },
    });
    defer patch.free(allocator);

    // Seed users, then discard their join batch so timed iterations exercise updates.
    for (0..update_count) |i| {
        try manager.setUser(namespace_id, @intCast(i + 1), 1, patch);
    }
    try discardPending(&manager);

    for (0..5) |_| {
        const result = try runIteration(allocator, &worker, &manager, &send_queue, patch);
        try expectWorkload(result);
    }

    const iterations: usize = if (builtin.sanitize_thread) 50 else if (builtin.mode == .debug) 100 else 500;
    var total_update: u64 = 0;
    var total_batch: u64 = 0;
    var total_dispatch: u64 = 0;
    var total_drain: u64 = 0;

    for (0..iterations) |_| {
        const result = try runIteration(allocator, &worker, &manager, &send_queue, patch);
        try expectWorkload(result);
        total_update += result.update_ns;
        total_batch += result.batch_ns;
        total_dispatch += result.dispatch_ns;
        total_drain += result.drain_ns;
    }
    try testing.expectEqual(@as(u32, @intCast(iterations + 5)), notifier.called.load(.monotonic));

    const inv_iterations = 1.0 / @as(f64, @floatFromInt(iterations));
    const avg_update = @as(f64, @floatFromInt(total_update)) / 1e6 * inv_iterations;
    const avg_batch = @as(f64, @floatFromInt(total_batch)) / 1e6 * inv_iterations;
    const avg_dispatch = @as(f64, @floatFromInt(total_dispatch)) / 1e6 * inv_iterations;
    const avg_drain = @as(f64, @floatFromInt(total_drain)) / 1e6 * inv_iterations;
    const avg_total = avg_update + avg_batch + avg_dispatch + avg_drain;

    std.debug.print(
        "Presence fanout (1k subscribers / 10 updates) per stage [ms]: update(A)={d:.3} batch(B)={d:.3} dispatch(C)={d:.3} drain(D)={d:.3} total={d:.3}\n",
        .{ avg_update, avg_batch, avg_dispatch, avg_drain, avg_total },
    );

    const is_debug = builtin.mode == .debug;
    const is_tsan = builtin.sanitize_thread;
    // 3x local median (CI variance budget), release bucket sized for ReleaseSafe.
    // TSan targets sized for Docker-on-macOS TSan overhead (~3x native).
    const target_update: f64 = if (is_tsan) 0.9 else if (is_debug) 0.12 else 0.022;
    const target_batch: f64 = if (is_tsan) 0.89 else if (is_debug) 0.69 else 0.29;
    const target_dispatch: f64 = if (is_tsan) 23 else if (is_debug) 4.9 else 0.84;
    const target_drain: f64 = if (is_tsan) 3.0 else if (is_debug) 0.26 else 0.058;
    const target_total: f64 = if (is_tsan) 27 else if (is_debug) 5.3 else 1.2;

    try testing.expect(avg_update < target_update);
    try testing.expect(avg_batch < target_batch);
    try testing.expect(avg_dispatch < target_dispatch);
    try testing.expect(avg_drain < target_drain);
    try testing.expect(avg_total < target_total);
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
        while (send_queue.popFrom(0)) |entry| entry.deinit();
        send_queue.deinit();
    }

    var snapshot = try manager.onSubscribeUser(namespace_id, 1, 1, 0);
    defer snapshot.deinit(allocator);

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

        var message_count: usize = 0;
        while (send_queue.popFrom(0)) |entry| {
            entry.deinit();
            message_count += 1;
        }
        try testing.expectEqual(@as(usize, 1), message_count);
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
