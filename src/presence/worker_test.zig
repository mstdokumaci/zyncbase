const std = @import("std");

const msgpack = @import("../msgpack_utils.zig");
const typed = @import("../typed/doc_id.zig");
const th = @import("test_helpers.zig");
const SendQueueType = @import("../connection/send_queue.zig").SendQueue;
const MemoryStrategy = @import("../memory/strategy.zig").MemoryStrategy;
const MessageType = @import("../wire/message_type.zig").MessageType;
const PresenceManager = @import("manager.zig").PresenceManager;
const BatchConfig = @import("worker.zig").BatchConfig;
const PresenceOp = @import("worker.zig").PresenceOp;
const PresenceWorker = @import("worker.zig").PresenceWorker;

const testing = std.testing;
const freeTestFields = th.freeTestFields;
const makePresencePatch = th.makePresencePatch;
const makeTestSharedSingleField = th.makeTestSharedSingleField;
const makeTestUserFields = th.makeTestUserFields;

const completion_timeout: std.Io.Timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } };

const TestNotifier = struct {
    called: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    completion: std.Io.Event = .unset,

    fn notify(ctx: ?*anyopaque) void {
        const self: *TestNotifier = @ptrCast(@alignCast(ctx));
        _ = self.called.fetchAdd(1, .monotonic);
        self.completion.set(testing.io);
    }
};

fn setupWorker(
    allocator: std.mem.Allocator,
    memory_strategy: *MemoryStrategy,
    presence_manager: *PresenceManager,
    send_queue: *SendQueueType,
    notifier: *TestNotifier,
) !*PresenceWorker {
    return setupWorkerWithBatch(allocator, memory_strategy, presence_manager, send_queue, notifier, .{});
}

fn setupWorkerWithBatch(
    allocator: std.mem.Allocator,
    memory_strategy: *MemoryStrategy,
    presence_manager: *PresenceManager,
    send_queue: *SendQueueType,
    notifier: *TestNotifier,
    batch: BatchConfig,
) !*PresenceWorker {
    const worker = try allocator.create(PresenceWorker);
    try worker.init(allocator, memory_strategy, presence_manager, send_queue, batch, TestNotifier.notify, notifier);
    try worker.spawn();
    return worker;
}

/// Waits until the notifier callback count reaches `count` (one call per flush
/// that pushed at least one message), polling up to ~5s.
fn waitForNotifierCalls(notifier: *TestNotifier, count: u32) !void {
    for (0..5000) |_| {
        if (notifier.called.load(.monotonic) >= count) return;
        try testing.io.sleep(.fromNanoseconds(std.time.ns_per_ms), .awake);
    }
    return error.NotifierTimeout;
}

test "PresenceWorker: set_user op produces broadcast to send_queue" {
    const allocator = std.heap.smp_allocator;
    const user_fields = try makeTestUserFields(allocator);
    defer freeTestFields(allocator, user_fields);
    const shared_fields = try makeTestSharedSingleField(allocator);
    defer freeTestFields(allocator, shared_fields);

    var presence_manager: PresenceManager = undefined;
    presence_manager.init(testing.io, allocator, user_fields, shared_fields);
    defer presence_manager.deinit();

    var memory_strategy: MemoryStrategy = undefined;
    try memory_strategy.init();
    defer memory_strategy.deinit();

    var send_queue = try SendQueueType.init(allocator);
    defer {
        while (send_queue.popFrom(0)) |entry| entry.deinit();
        send_queue.deinit();
    }

    var notifier: TestNotifier = .{};

    const conn_a: u64 = 100;
    const conn_b: u64 = 200;
    const namespace_id: i64 = 1;

    // Subscribe synchronously so the worker has subscribers to broadcast to
    var snapshot_a = try presence_manager.onSubscribeUser(namespace_id, conn_a, 0);
    defer snapshot_a.deinit(allocator);
    var snapshot_b = try presence_manager.onSubscribeUser(namespace_id, conn_b, 0);
    defer snapshot_b.deinit(allocator);

    const worker = try setupWorker(allocator, &memory_strategy, &presence_manager, &send_queue, &notifier);
    defer {
        worker.stop();
        worker.deinit();
        allocator.destroy(worker);
    }

    // Enqueue a set_user op: the patch is cloned into the op's allocator
    const user_id: typed.DocId = 42;
    const patch = try makePresencePatch(allocator, &.{
        .{ .idx = 0, .value = .{ .float = 100.0 } },
    });
    defer patch.free(allocator);

    const cloned_patch = try patch.deepClone(allocator);
    try worker.enqueue(.{
        .op = .{ .set_user = .{
            .namespace_id = namespace_id,
            .conn_id = 1,
            .user_id = user_id,
            .patch = cloned_patch,
        } },
        .allocator = allocator,
    });

    try notifier.completion.waitTimeout(testing.io, completion_timeout);

    // Verify notifier was called
    try testing.expect(notifier.called.load(.monotonic) > 0);

    // Drain both entries only after dispatch completed; decode each while its
    // arena retain is live.
    var routed: usize = 0;
    while (send_queue.popFrom(0)) |entry| {
        defer entry.deinit();

        var reader: std.Io.Reader = .fixed(entry.data);
        const decoded = try msgpack.decode(allocator, &reader);
        defer decoded.free(allocator);

        switch (entry.conn_id) {
            conn_a, conn_b => {},
            else => return error.UnexpectedConnId,
        }
        try testing.expect(decoded == .arr);
        try testing.expectEqual(@as(usize, 2), decoded.arr.len);
        try testing.expectEqual(@as(u64, @backingInt(MessageType.presence_broadcast)), decoded.arr[0].uint);

        const users_val = decoded.arr[1];
        try testing.expect(users_val == .arr);
        try testing.expectEqual(@as(usize, 1), users_val.arr.len);
        const user = users_val.arr[0];
        try testing.expect(user == .arr);
        try testing.expectEqual(@as(usize, 4), user.arr.len);
        try testing.expectEqual(@as(u64, 0), user.arr[1].uint);
        const data_val = user.arr[2];
        try testing.expect(data_val == .arr);
        try testing.expectEqual(@as(f64, 100.0), data_val.arr[1].float);

        routed += 1;
    }
    try testing.expectEqual(@as(usize, 2), routed);
}

test "PresenceWorker: no ops enqueued does not push to send_queue" {
    const allocator = std.heap.smp_allocator;
    const user_fields = try makeTestUserFields(allocator);
    defer freeTestFields(allocator, user_fields);
    const shared_fields = try makeTestSharedSingleField(allocator);
    defer freeTestFields(allocator, shared_fields);

    var presence_manager: PresenceManager = undefined;
    presence_manager.init(testing.io, allocator, user_fields, shared_fields);
    defer presence_manager.deinit();

    var memory_strategy: MemoryStrategy = undefined;
    try memory_strategy.init();
    defer memory_strategy.deinit();

    var send_queue = try SendQueueType.init(allocator);
    defer {
        while (send_queue.popFrom(0)) |entry| entry.deinit();
        send_queue.deinit();
    }

    var notifier: TestNotifier = .{};

    // Add a subscriber but enqueue no ops
    var snapshot = try presence_manager.onSubscribeUser(1, 100, 0);
    defer snapshot.deinit(allocator);

    const worker = try setupWorker(allocator, &memory_strategy, &presence_manager, &send_queue, &notifier);
    defer {
        worker.stop();
        worker.deinit();
        allocator.destroy(worker);
    }

    // Wait briefly: no work enqueued, nothing should happen
    try std.testing.io.sleep(.fromNanoseconds(50 * std.time.ns_per_ms), .awake);

    // Verify send_queue is empty
    try testing.expect(!send_queue.hasItems());

    // Verify notifier was NOT called
    try testing.expectEqual(@as(u32, 0), notifier.called.load(.monotonic));
}

test "PresenceWorker: subscribe_user op sends snapshot via send_queue" {
    const allocator = std.heap.smp_allocator;
    const user_fields = try makeTestUserFields(allocator);
    defer freeTestFields(allocator, user_fields);
    const shared_fields = try makeTestSharedSingleField(allocator);
    defer freeTestFields(allocator, shared_fields);

    var presence_manager: PresenceManager = undefined;
    presence_manager.init(testing.io, allocator, user_fields, shared_fields);
    defer presence_manager.deinit();

    var memory_strategy: MemoryStrategy = undefined;
    try memory_strategy.init();
    defer memory_strategy.deinit();

    var send_queue = try SendQueueType.init(allocator);
    defer {
        while (send_queue.popFrom(0)) |entry| entry.deinit();
        send_queue.deinit();
    }

    var notifier: TestNotifier = .{};

    const worker = try setupWorker(allocator, &memory_strategy, &presence_manager, &send_queue, &notifier);
    defer {
        worker.stop();
        worker.deinit();
        allocator.destroy(worker);
    }

    // Enqueue a subscribe_user op
    const conn_id: u64 = 100;
    const namespace_id: i64 = 1;
    const msg_id: u64 = 42;

    try worker.enqueue(.{
        .op = .{ .subscribe_user = .{
            .namespace_id = namespace_id,
            .conn_id = conn_id,
            .loop_id = 0,
            .msg_id = msg_id,
        } },
        .allocator = allocator,
    });

    try notifier.completion.waitTimeout(testing.io, completion_timeout);

    // Verify send_queue received the snapshot response
    try testing.expect(send_queue.hasItems());
    try testing.expect(notifier.called.load(.monotonic) > 0);

    // Drain and release
    const entry = send_queue.popFrom(0) orelse return error.MissingResponse;
    defer entry.deinit();
}

test "PresenceWorker: multiple ops batched into single flush" {
    const allocator = std.heap.smp_allocator;
    const user_fields = try makeTestUserFields(allocator);
    defer freeTestFields(allocator, user_fields);
    const shared_fields = try makeTestSharedSingleField(allocator);
    defer freeTestFields(allocator, shared_fields);

    var presence_manager: PresenceManager = undefined;
    presence_manager.init(testing.io, allocator, user_fields, shared_fields);
    defer presence_manager.deinit();

    var memory_strategy: MemoryStrategy = undefined;
    try memory_strategy.init();
    defer memory_strategy.deinit();

    var send_queue = try SendQueueType.init(allocator);
    defer {
        while (send_queue.popFrom(0)) |entry| entry.deinit();
        send_queue.deinit();
    }

    var notifier: TestNotifier = .{};

    const conn_id: u64 = 100;
    const namespace_id: i64 = 1;
    const user_id: typed.DocId = 42;

    // Subscribe synchronously
    var snapshot = try presence_manager.onSubscribeUser(namespace_id, conn_id, 0);
    defer snapshot.deinit(allocator);

    const worker = try allocator.create(PresenceWorker);
    try worker.init(allocator, &memory_strategy, &presence_manager, &send_queue, .{}, TestNotifier.notify, &notifier);
    defer {
        worker.stop();
        worker.deinit();
        allocator.destroy(worker);
    }

    // Build first so enqueueing into the running worker happens after spawn and
    // the whole set is drained in the first batch window.
    var ops: [5]PresenceOp = undefined;
    var built: usize = 0;
    var enqueued: usize = 0;
    defer for (ops[enqueued..built]) |*op| op.deinit();

    for (0..5) |i| {
        const patch = try makePresencePatch(allocator, &.{
            .{ .idx = 0, .value = .{ .float = @floatFromInt(i) } },
        });
        defer patch.free(allocator);
        ops[built] = .{
            .op = .{ .set_user = .{
                .namespace_id = namespace_id,
                .conn_id = 1,
                .user_id = user_id,
                .patch = try patch.deepClone(allocator),
            } },
            .allocator = allocator,
        };
        built += 1;
    }

    for (ops[0..built]) |op| {
        try worker.enqueue(op);
        enqueued += 1;
    }
    try worker.spawn();
    try notifier.completion.waitTimeout(testing.io, completion_timeout);

    var broadcast_count: usize = 0;
    while (send_queue.popFrom(0)) |entry| {
        defer entry.deinit();
        var reader: std.Io.Reader = .fixed(entry.data);
        const decoded = try msgpack.decode(allocator, &reader);
        defer decoded.free(allocator);
        try testing.expectEqual(@as(f64, 4.0), decoded.arr[1].arr[0].arr[2].arr[1].float);
        broadcast_count += 1;
    }
    try testing.expectEqual(@as(usize, 1), broadcast_count);
    try testing.expectEqual(@as(u32, 1), notifier.called.load(.monotonic));

    // Shutdown must bypass the window and publish the final pending mutation.
    const final_patch = try makePresencePatch(allocator, &.{
        .{ .idx = 0, .value = .{ .float = 5.0 } },
    });
    defer final_patch.free(allocator);
    try worker.enqueue(.{
        .op = .{ .set_user = .{
            .namespace_id = namespace_id,
            .conn_id = 1,
            .user_id = user_id,
            .patch = try final_patch.deepClone(allocator),
        } },
        .allocator = allocator,
    });
    worker.stop();

    const final_entry = send_queue.popFrom(0) orelse return error.MissingFinalBroadcast;
    defer final_entry.deinit();
    var final_reader: std.Io.Reader = .fixed(final_entry.data);
    const final_decoded = try msgpack.decode(allocator, &final_reader);
    defer final_decoded.free(allocator);
    try testing.expectEqual(@as(f64, 5.0), final_decoded.arr[1].arr[0].arr[2].arr[1].float);
    try testing.expect(send_queue.popFrom(0) == null);
}

test "PresenceWorker: pending-update cap splits broadcasts" {
    const allocator = std.heap.smp_allocator;
    const user_fields = try makeTestUserFields(allocator);
    defer freeTestFields(allocator, user_fields);
    const shared_fields = try makeTestSharedSingleField(allocator);
    defer freeTestFields(allocator, shared_fields);

    var presence_manager: PresenceManager = undefined;
    presence_manager.init(testing.io, allocator, user_fields, shared_fields);
    defer presence_manager.deinit();

    var memory_strategy: MemoryStrategy = undefined;
    try memory_strategy.init();
    defer memory_strategy.deinit();

    var send_queue = try SendQueueType.init(allocator);
    defer {
        while (send_queue.popFrom(0)) |entry| entry.deinit();
        send_queue.deinit();
    }

    var notifier: TestNotifier = .{};
    const conn_id: u64 = 100;
    const namespace_id: i64 = 1;

    var snapshot = try presence_manager.onSubscribeUser(namespace_id, conn_id, 0);
    defer snapshot.deinit(allocator);

    // Only the count cap and age window can flush; every op targets a distinct
    // user, so none of them merge.
    const worker = try allocator.create(PresenceWorker);
    try worker.init(allocator, &memory_strategy, &presence_manager, &send_queue, .{
        .timeout_ms = 30,
        .max_updates = 2,
    }, TestNotifier.notify, &notifier);
    defer {
        worker.stop();
        worker.deinit();
        allocator.destroy(worker);
    }

    var ops: [5]PresenceOp = undefined;
    var enqueued: usize = 0;
    defer for (ops[enqueued..]) |*op| op.deinit();

    for (0..5) |i| {
        const patch = try makePresencePatch(allocator, &.{
            .{ .idx = 0, .value = .{ .float = @floatFromInt(i) } },
        });
        defer patch.free(allocator);
        ops[i] = .{
            .op = .{ .set_user = .{
                .namespace_id = namespace_id,
                .conn_id = 1,
                .user_id = @intCast(100 + i),
                .patch = try patch.deepClone(allocator),
            } },
            .allocator = allocator,
        };
        enqueued += 1;
    }

    for (ops[0..5]) |op| try worker.enqueue(op);
    try worker.spawn();
    // 5 distinct users at a cap of 2 flush as [2, 2, 1]: the final one when the
    // 30 ms age window elapses.
    try waitForNotifierCalls(&notifier, 3);

    var broadcasts: [8]usize = undefined;
    var broadcast_count: usize = 0;
    while (send_queue.popFrom(0)) |entry| {
        defer entry.deinit();
        var reader: std.Io.Reader = .fixed(entry.data);
        const decoded = try msgpack.decode(allocator, &reader);
        defer decoded.free(allocator);
        try testing.expect(broadcast_count < broadcasts.len);
        broadcasts[broadcast_count] = decoded.arr[1].arr.len;
        broadcast_count += 1;
    }

    try testing.expectEqual(@as(usize, 3), broadcast_count);
    try testing.expectEqual(@as(usize, 2), broadcasts[0]);
    try testing.expectEqual(@as(usize, 2), broadcasts[1]);
    try testing.expectEqual(@as(usize, 1), broadcasts[2]);
}

test "PresenceWorker: window absorbs ops that arrive across producer gaps" {
    const allocator = std.heap.smp_allocator;
    const user_fields = try makeTestUserFields(allocator);
    defer freeTestFields(allocator, user_fields);
    const shared_fields = try makeTestSharedSingleField(allocator);
    defer freeTestFields(allocator, shared_fields);

    var presence_manager: PresenceManager = undefined;
    presence_manager.init(testing.io, allocator, user_fields, shared_fields);
    defer presence_manager.deinit();

    var memory_strategy: MemoryStrategy = undefined;
    try memory_strategy.init();
    defer memory_strategy.deinit();

    var send_queue = try SendQueueType.init(allocator);
    defer {
        while (send_queue.popFrom(0)) |entry| entry.deinit();
        send_queue.deinit();
    }

    var notifier: TestNotifier = .{};
    const conn_id: u64 = 100;
    const namespace_id: i64 = 1;

    var snapshot = try presence_manager.onSubscribeUser(namespace_id, conn_id, 0);
    defer snapshot.deinit(allocator);

    // A generous window makes the 5 ms producer gaps land well inside it.
    const worker = try setupWorkerWithBatch(allocator, &memory_strategy, &presence_manager, &send_queue, &notifier, .{
        .timeout_ms = 200,
        .max_updates = 0,
    });
    defer {
        worker.stop();
        worker.deinit();
        allocator.destroy(worker);
    }

    // Enqueue three distinct users with gaps between them: the queue drains
    // between ops, but the window must absorb all of them into one broadcast.
    for (0..3) |i| {
        const patch = try makePresencePatch(allocator, &.{
            .{ .idx = 0, .value = .{ .float = @floatFromInt(i) } },
        });
        defer patch.free(allocator);
        try worker.enqueue(.{
            .op = .{ .set_user = .{
                .namespace_id = namespace_id,
                .conn_id = 1,
                .user_id = @intCast(500 + i),
                .patch = try patch.deepClone(allocator),
            } },
            .allocator = allocator,
        });
        if (i < 2) try testing.io.sleep(.fromNanoseconds(5 * std.time.ns_per_ms), .awake);
    }

    try waitForNotifierCalls(&notifier, 1);

    var broadcast_count: usize = 0;
    while (send_queue.popFrom(0)) |entry| {
        defer entry.deinit();
        var reader: std.Io.Reader = .fixed(entry.data);
        const decoded = try msgpack.decode(allocator, &reader);
        defer decoded.free(allocator);
        try testing.expectEqual(@as(usize, 3), decoded.arr[1].arr.len);
        broadcast_count += 1;
    }
    try testing.expectEqual(@as(usize, 1), broadcast_count);
}

test "PresenceWorker: zero timeout flushes after every op" {
    const allocator = std.heap.smp_allocator;
    const user_fields = try makeTestUserFields(allocator);
    defer freeTestFields(allocator, user_fields);
    const shared_fields = try makeTestSharedSingleField(allocator);
    defer freeTestFields(allocator, shared_fields);

    var presence_manager: PresenceManager = undefined;
    presence_manager.init(testing.io, allocator, user_fields, shared_fields);
    defer presence_manager.deinit();

    var memory_strategy: MemoryStrategy = undefined;
    try memory_strategy.init();
    defer memory_strategy.deinit();

    var send_queue = try SendQueueType.init(allocator);
    defer {
        while (send_queue.popFrom(0)) |entry| entry.deinit();
        send_queue.deinit();
    }

    var notifier: TestNotifier = .{};
    const namespace_id: i64 = 1;

    var snapshot = try presence_manager.onSubscribeUser(namespace_id, 100, 0);
    defer snapshot.deinit(allocator);

    const worker = try allocator.create(PresenceWorker);
    try worker.init(allocator, &memory_strategy, &presence_manager, &send_queue, .{
        .timeout_ms = 0,
        .max_updates = 512,
    }, TestNotifier.notify, &notifier);
    defer {
        worker.stop();
        worker.deinit();
        allocator.destroy(worker);
    }

    var ops: [3]PresenceOp = undefined;
    var enqueued: usize = 0;
    defer for (ops[enqueued..]) |*op| op.deinit();

    for (0..3) |i| {
        const patch = try makePresencePatch(allocator, &.{
            .{ .idx = 0, .value = .{ .float = @floatFromInt(i) } },
        });
        defer patch.free(allocator);
        ops[i] = .{
            .op = .{ .set_user = .{
                .namespace_id = namespace_id,
                .conn_id = 1,
                .user_id = @intCast(300 + i),
                .patch = try patch.deepClone(allocator),
            } },
            .allocator = allocator,
        };
        enqueued += 1;
    }

    for (ops[0..3]) |op| try worker.enqueue(op);
    try worker.spawn();
    try waitForNotifierCalls(&notifier, 3);

    var broadcast_count: usize = 0;
    while (send_queue.popFrom(0)) |entry| {
        defer entry.deinit();
        var reader: std.Io.Reader = .fixed(entry.data);
        const decoded = try msgpack.decode(allocator, &reader);
        defer decoded.free(allocator);
        try testing.expectEqual(@as(usize, 1), decoded.arr[1].arr.len);
        broadcast_count += 1;
    }
    try testing.expectEqual(@as(usize, 3), broadcast_count);
}

test "PresenceWorker: dispatchBatches shares one encoded buffer across all subscribers" {
    var memory_strategy: MemoryStrategy = undefined;
    try memory_strategy.init();
    defer memory_strategy.deinit();
    const allocator = memory_strategy.generalAllocator();

    const user_fields = try makeTestUserFields(allocator);
    defer freeTestFields(allocator, user_fields);
    const shared_fields = try makeTestSharedSingleField(allocator);
    defer freeTestFields(allocator, shared_fields);

    var presence_manager: PresenceManager = undefined;
    presence_manager.init(testing.io, allocator, user_fields, shared_fields);
    defer presence_manager.deinit();

    var send_queue = try SendQueueType.init(allocator);
    defer {
        while (send_queue.popFrom(0)) |entry| entry.deinit();
        send_queue.deinit();
    }

    var notifier: TestNotifier = .{};
    const worker = try setupWorker(allocator, &memory_strategy, &presence_manager, &send_queue, &notifier);
    defer {
        worker.stop();
        worker.deinit();
        allocator.destroy(worker);
    }

    const namespace_id: i64 = 1;

    var s1 = try presence_manager.onSubscribeUser(namespace_id, 10, 0);
    defer s1.deinit(allocator);
    var s2 = try presence_manager.onSubscribeUser(namespace_id, 20, 0);
    defer s2.deinit(allocator);
    var s3 = try presence_manager.onSubscribeUser(namespace_id, 30, 0);
    defer s3.deinit(allocator);

    const patch = try makePresencePatch(allocator, &.{
        .{ .idx = 0, .value = .{ .float = 42.0 } },
    });
    defer patch.free(allocator);

    try worker.enqueue(.{
        .op = .{ .set_user = .{
            .namespace_id = namespace_id,
            .conn_id = 1,
            .user_id = 99,
            .patch = try patch.deepClone(allocator),
        } },
        .allocator = allocator,
    });

    try notifier.completion.waitTimeout(testing.io, completion_timeout);

    const SendQueueEntry = @import("../connection/send_queue.zig").Entry;
    var entry_1: ?SendQueueEntry = null;
    var entry_2: ?SendQueueEntry = null;
    var entry_3: ?SendQueueEntry = null;

    while (send_queue.popFrom(0)) |entry| {
        switch (entry.conn_id) {
            10 => entry_1 = entry,
            20 => entry_2 = entry,
            30 => entry_3 = entry,
            else => {
                entry.deinit();
                return error.UnexpectedConnId;
            },
        }
    }

    defer if (entry_1) |e| e.deinit();
    defer if (entry_2) |e| e.deinit();
    defer if (entry_3) |e| e.deinit();

    const e1 = entry_1 orelse return error.MissingEntry;
    const e2 = entry_2 orelse return error.MissingEntry;
    const e3 = entry_3 orelse return error.MissingEntry;

    try testing.expectEqual(@intFromPtr(e1.data.ptr), @intFromPtr(e2.data.ptr));
    try testing.expectEqual(@intFromPtr(e1.data.ptr), @intFromPtr(e3.data.ptr));
    try testing.expectEqual(e1.data.len, e2.data.len);
    try testing.expectEqual(e1.data.len, e3.data.len);
}

fn expectCatalogErrorFrame(allocator: std.mem.Allocator, send_queue: *SendQueueType, expected_id: u64) !void {
    const entry = send_queue.popFrom(0) orelse return error.MissingResponse;
    defer entry.deinit();
    var reader: std.Io.Reader = .fixed(entry.data);
    const parsed = try msgpack.decode(allocator, &reader);
    defer parsed.free(allocator);
    try testing.expectEqual(@as(u64, 1), (try parsed.mapGet("type")).?.uint);
    try testing.expectEqual(expected_id, (try parsed.mapGet("id")).?.uint);
    try testing.expectEqualStrings("INTERNAL_ERROR", (try parsed.mapGet("code")).?.str.value());
}

test "PresenceWorker: failed repeat subscribe preserves the existing registration" {
    const allocator = std.heap.smp_allocator;
    const user_fields = try makeTestUserFields(allocator);
    defer freeTestFields(allocator, user_fields);
    const shared_fields = try makeTestSharedSingleField(allocator);
    defer freeTestFields(allocator, shared_fields);

    var presence_manager: PresenceManager = undefined;
    presence_manager.init(testing.io, allocator, user_fields, shared_fields);
    defer presence_manager.deinit();

    const namespace_id: i64 = 1;
    const user_patch = try makePresencePatch(allocator, &.{
        .{ .idx = 0, .value = .{ .float = 12.0 } },
    });
    defer user_patch.free(allocator);
    try presence_manager.setUser(namespace_id, 42, 999, user_patch);
    const shared_patch = try makePresencePatch(allocator, &.{
        .{ .idx = 0, .value = .{ .uint = 7 } },
    });
    defer shared_patch.free(allocator);
    try presence_manager.setShared(namespace_id, shared_patch, 999);

    var memory_strategy: MemoryStrategy = undefined;
    try memory_strategy.init();
    defer memory_strategy.deinit();

    var send_queue = try SendQueueType.init(allocator);
    defer {
        while (send_queue.popFrom(0)) |entry| entry.deinit();
        send_queue.deinit();
    }

    var notifier: TestNotifier = .{};
    const worker = try setupWorker(allocator, &memory_strategy, &presence_manager, &send_queue, &notifier);
    defer {
        worker.stop();
        worker.deinit();
        allocator.destroy(worker);
    }

    const conn_id: u64 = 100;
    try worker.enqueue(.{
        .op = .{ .subscribe_user = .{
            .namespace_id = namespace_id,
            .conn_id = conn_id,
            .loop_id = 0,
            .msg_id = 1,
        } },
        .allocator = allocator,
    });
    try waitForNotifierCalls(&notifier, 2); // snapshot + flush broadcast
    while (send_queue.popFrom(0)) |entry| entry.deinit();

    try worker.enqueue(.{
        .op = .{ .subscribe_shared = .{
            .namespace_id = namespace_id,
            .conn_id = conn_id,
            .loop_id = 0,
            .msg_id = 10,
        } },
        .allocator = allocator,
    });
    try waitForNotifierCalls(&notifier, 3);
    while (send_queue.popFrom(0)) |entry| entry.deinit();

    // Snapshot cloning hits OOM on a repeat subscribe; the old subscription stays.
    var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 0 });
    presence_manager.allocator = failing.allocator();
    try worker.enqueue(.{
        .op = .{ .subscribe_user = .{
            .namespace_id = namespace_id,
            .conn_id = conn_id,
            .loop_id = 0,
            .msg_id = 2,
        } },
        .allocator = allocator,
    });
    try waitForNotifierCalls(&notifier, 4);
    try testing.expect(failing.has_induced_failure);
    try expectCatalogErrorFrame(allocator, &send_queue, 2);
    presence_manager.allocator = allocator;
    try testing.expect(presence_manager.namespaces.get(namespace_id).?.user_subs.contains(conn_id));

    failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 0 });
    presence_manager.allocator = failing.allocator();
    try worker.enqueue(.{
        .op = .{ .subscribe_shared = .{
            .namespace_id = namespace_id,
            .conn_id = conn_id,
            .loop_id = 0,
            .msg_id = 3,
        } },
        .allocator = allocator,
    });
    try waitForNotifierCalls(&notifier, 5);
    try testing.expect(failing.has_induced_failure);
    try expectCatalogErrorFrame(allocator, &send_queue, 3);
    presence_manager.allocator = allocator;
    try testing.expect(presence_manager.namespaces.get(namespace_id).?.shared_subs.contains(conn_id));

    // A failed first subscribe for a new connection must not leave a registration.
    failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 0 });
    presence_manager.allocator = failing.allocator();
    try worker.enqueue(.{
        .op = .{ .subscribe_user = .{
            .namespace_id = namespace_id,
            .conn_id = 200,
            .loop_id = 0,
            .msg_id = 4,
        } },
        .allocator = allocator,
    });
    try waitForNotifierCalls(&notifier, 6);
    try expectCatalogErrorFrame(allocator, &send_queue, 4);
    presence_manager.allocator = allocator;
    try testing.expect(!presence_manager.namespaces.get(namespace_id).?.user_subs.contains(200));

    // The original registration still receives broadcasts.
    try worker.enqueue(.{
        .op = .{ .set_user = .{
            .namespace_id = namespace_id,
            .user_id = 42,
            .conn_id = 999,
            .patch = try user_patch.deepClone(allocator),
        } },
        .allocator = allocator,
    });
    try waitForNotifierCalls(&notifier, 7);
    var got_broadcast = false;
    while (send_queue.popFrom(0)) |entry| {
        defer entry.deinit();
        if (entry.conn_id == conn_id) got_broadcast = true;
    }
    try testing.expect(got_broadcast);
}
