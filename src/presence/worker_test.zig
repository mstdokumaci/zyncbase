const std = @import("std");

const msgpack = @import("../msgpack_utils.zig");
const typed = @import("../typed/doc_id.zig");
const th = @import("test_helpers.zig");
const SendQueueEntry = @import("../connection/send_queue.zig").Entry;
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

fn drainQueue(send_queue: *SendQueueType, allocator: std.mem.Allocator) !std.ArrayList(SendQueueEntry) {
    var list: std.ArrayList(SendQueueEntry) = .empty;
    errdefer {
        for (list.items) |e| e.deinit();
        list.deinit(allocator);
    }
    for (0..4) |loop| {
        while (send_queue.popFrom(loop)) |entry| {
            try list.append(allocator, entry); // ownership moves to list; do not deinit here
        }
    }
    return list;
}

fn freeEntries(list: *std.ArrayList(SendQueueEntry), allocator: std.mem.Allocator) void {
    for (list.items) |e| e.deinit();
    list.deinit(allocator);
}

// Convenience for tests expecting a single delivery per queue entry
// (snapshots, errors, 1-subscriber flushes).
fn entryData(entry: SendQueueEntry) []const u8 {
    if (entry.items) |items| return items[0].data;
    return entry.data;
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
    _ = try presence_manager.onSubscribeUser(namespace_id, conn_a, 0);
    _ = try presence_manager.onSubscribeUser(namespace_id, conn_b, 0);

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
    var entries = try drainQueue(&send_queue, allocator);
    defer freeEntries(&entries, allocator);
    try testing.expectEqual(@as(usize, 1), entries.items.len); // batched single entry on loop 0

    var routed: usize = 0;
    for (entries.items) |entry| {
        const items = entry.items orelse return error.TestExpectedValue;
        for (items) |d| {
            var reader: std.Io.Reader = .fixed(d.data);
            const decoded = try msgpack.decode(allocator, &reader);
            defer decoded.free(allocator);

            switch (d.conn_id) {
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
    _ = try presence_manager.onSubscribeUser(1, 100, 0);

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
    _ = try presence_manager.onSubscribeUser(namespace_id, conn_id, 0);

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

    var entries = try drainQueue(&send_queue, allocator);
    defer freeEntries(&entries, allocator);
    var broadcast_count: usize = 0;
    for (entries.items) |entry| {
        var reader: std.Io.Reader = .fixed(entryData(entry));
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

    var final_entries = try drainQueue(&send_queue, allocator);
    defer freeEntries(&final_entries, allocator);
    try testing.expectEqual(@as(usize, 1), final_entries.items.len);
    var final_reader: std.Io.Reader = .fixed(entryData(final_entries.items[0]));
    const final_decoded = try msgpack.decode(allocator, &final_reader);
    defer final_decoded.free(allocator);
    try testing.expectEqual(@as(f64, 5.0), final_decoded.arr[1].arr[0].arr[2].arr[1].float);
    try testing.expect(!send_queue.hasItems());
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

    _ = try presence_manager.onSubscribeUser(namespace_id, conn_id, 0);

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

    var entries = try drainQueue(&send_queue, allocator);
    defer freeEntries(&entries, allocator);
    var broadcasts: [8]usize = undefined;
    var broadcast_count: usize = 0;
    for (entries.items) |entry| {
        var reader: std.Io.Reader = .fixed(entryData(entry));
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

    _ = try presence_manager.onSubscribeUser(namespace_id, conn_id, 0);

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

    var entries = try drainQueue(&send_queue, allocator);
    defer freeEntries(&entries, allocator);
    var broadcast_count: usize = 0;
    for (entries.items) |entry| {
        var reader: std.Io.Reader = .fixed(entryData(entry));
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

    _ = try presence_manager.onSubscribeUser(namespace_id, 100, 0);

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

    var entries = try drainQueue(&send_queue, allocator);
    defer freeEntries(&entries, allocator);
    var broadcast_count: usize = 0;
    for (entries.items) |entry| {
        var reader: std.Io.Reader = .fixed(entryData(entry));
        const decoded = try msgpack.decode(allocator, &reader);
        defer decoded.free(allocator);
        try testing.expectEqual(@as(usize, 1), decoded.arr[1].arr.len);
        broadcast_count += 1;
    }
    try testing.expectEqual(@as(usize, 3), broadcast_count);
}

test "PresenceWorker: fanout shares one encoded buffer across subscribers on a loop" {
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

    _ = try presence_manager.onSubscribeUser(namespace_id, 10, 0);
    _ = try presence_manager.onSubscribeUser(namespace_id, 20, 0);
    _ = try presence_manager.onSubscribeUser(namespace_id, 30, 0);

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

    var entries = try drainQueue(&send_queue, allocator);
    defer freeEntries(&entries, allocator);
    try testing.expectEqual(@as(usize, 1), entries.items.len);
    const items = entries.items[0].items orelse return error.TestExpectedValue;
    try testing.expectEqual(@as(usize, 3), items.len);

    var seen = [_]bool{ false, false, false };
    for (items) |d| {
        switch (d.conn_id) {
            10 => seen[0] = true,
            20 => seen[1] = true,
            30 => seen[2] = true,
            else => return error.UnexpectedConnId,
        }
        try testing.expectEqual(@intFromPtr(items[0].data.ptr), @intFromPtr(d.data.ptr));
        try testing.expectEqual(items[0].data.len, d.data.len);
    }
    for (seen) |was_seen| try testing.expect(was_seen);

    var reader: std.Io.Reader = .fixed(items[0].data);
    const decoded = try msgpack.decode(allocator, &reader);
    defer decoded.free(allocator);
    try testing.expectEqual(@as(u64, @backingInt(MessageType.presence_broadcast)), decoded.arr[0].uint);
}

test "PresenceWorker: fanout splits one namespace batch across loop queues" {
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
        for (0..4) |loop| {
            while (send_queue.popFrom(loop)) |entry| entry.deinit();
        }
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
    _ = try presence_manager.onSubscribeUser(namespace_id, 10, 0);
    _ = try presence_manager.onSubscribeUser(namespace_id, 20, 1);
    _ = try presence_manager.onSubscribeUser(namespace_id, 30, 2);
    _ = try presence_manager.onSubscribeUser(namespace_id, 40, 3);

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

    const expected_conn = [4]u64{ 10, 20, 30, 40 };
    var first_ptr: ?[*]const u8 = null;
    for (0..4) |loop| {
        const entry = send_queue.popFrom(loop) orelse return error.MissingEntry;
        defer entry.deinit();
        try testing.expectEqual(@as(usize, 0), entry.data.len);
        const items = entry.items orelse return error.TestExpectedValue;
        try testing.expectEqual(@as(usize, 1), items.len);
        try testing.expectEqual(expected_conn[loop], items[0].conn_id);
        try testing.expectEqual(@as(u8, @intCast(loop)), items[0].loop_id);
        if (first_ptr) |ptr| {
            try testing.expectEqual(@intFromPtr(ptr), @intFromPtr(items[0].data.ptr));
        } else {
            first_ptr = items[0].data.ptr;
        }

        var reader: std.Io.Reader = .fixed(items[0].data);
        const decoded = try msgpack.decode(allocator, &reader);
        defer decoded.free(allocator);
        try testing.expectEqual(@as(u64, @backingInt(MessageType.presence_broadcast)), decoded.arr[0].uint);
    }
    try testing.expect(!send_queue.hasItems());
}

test "PresenceWorker: retries a retained broadcast after transient flush failure" {
    const allocator = std.heap.smp_allocator;
    const user_fields = try makeTestUserFields(allocator);
    defer freeTestFields(allocator, user_fields);
    const shared_fields = try makeTestSharedSingleField(allocator);
    defer freeTestFields(allocator, shared_fields);

    var presence_manager: PresenceManager = undefined;
    presence_manager.init(testing.io, allocator, user_fields, shared_fields);
    defer presence_manager.deinit();

    var toggle = ToggleFailAllocator{ .inner = allocator };
    // SAFETY: initialized immediately below via initWithAllocator().
    var memory_strategy: MemoryStrategy = undefined;
    try memory_strategy.initWithAllocator(toggle.allocator());
    defer memory_strategy.deinit();

    var send_queue = try SendQueueType.init(allocator);
    defer {
        for (0..4) |loop| {
            while (send_queue.popFrom(loop)) |entry| entry.deinit();
        }
        send_queue.deinit();
    }

    var notifier: TestNotifier = .{};
    _ = try presence_manager.onSubscribeUser(1, 100, 0);

    const worker = try setupWorker(allocator, &memory_strategy, &presence_manager, &send_queue, &notifier);
    defer {
        worker.stop();
        worker.deinit();
        allocator.destroy(worker);
    }

    const patch = try makePresencePatch(allocator, &.{
        .{ .idx = 0, .value = .{ .float = 42.0 } },
    });
    defer patch.free(allocator);

    toggle.fail_enabled.store(true, .release);
    try worker.enqueue(.{
        .op = .{ .set_user = .{
            .namespace_id = 1,
            .conn_id = 1,
            .user_id = 42,
            .patch = try patch.deepClone(allocator),
        } },
        .allocator = allocator,
    });

    // Wait until the worker has actually hit a failed flush allocation, then
    // let its bounded idle retry observe the recovered allocator.
    for (0..5000) |_| {
        if (toggle.failures.load(.monotonic) > 0) break;
        try testing.io.sleep(.fromNanoseconds(std.time.ns_per_ms), .awake);
    }
    try testing.expect(toggle.failures.load(.monotonic) > 0);
    try testing.expect(presence_manager.pendingUpdateCount() > 0);
    toggle.fail_enabled.store(false, .release);

    try waitForNotifierCalls(&notifier, 1);
    try testing.expectEqual(@as(usize, 0), presence_manager.pendingUpdateCount());

    var entries = try drainQueue(&send_queue, allocator);
    defer freeEntries(&entries, allocator);
    try testing.expectEqual(@as(usize, 1), entries.items.len);
    const items = entries.items[0].items orelse return error.TestExpectedValue;
    try testing.expectEqual(@as(usize, 1), items.len);
    try testing.expectEqual(@as(u64, 100), items[0].conn_id);

    var reader: std.Io.Reader = .fixed(items[0].data);
    const decoded = try msgpack.decode(allocator, &reader);
    defer decoded.free(allocator);
    try testing.expectEqual(@as(u64, @backingInt(MessageType.presence_broadcast)), decoded.arr[0].uint);
}

/// Fails exactly one allocation, then delegates everything to `inner` so the
/// error reply after an induced OOM can still allocate. std.testing.FailingAllocator
/// keeps failing forever once tripped.
const FailOnceAllocator = struct {
    inner: std.mem.Allocator,
    fail_once: bool = false,

    fn allocator(self: *FailOnceAllocator) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = alloc,
            .resize = resize,
            .remap = remap,
            .free = free,
        } };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *FailOnceAllocator = @ptrCast(@alignCast(ctx));
        if (self.fail_once) {
            self.fail_once = false;
            return null;
        }
        return self.inner.rawAlloc(len, alignment, ra);
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) bool {
        const self: *FailOnceAllocator = @ptrCast(@alignCast(ctx));
        return self.inner.rawResize(memory, alignment, new_len, ra);
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) ?[*]u8 {
        const self: *FailOnceAllocator = @ptrCast(@alignCast(ctx));
        return self.inner.rawRemap(memory, alignment, new_len, ra);
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self: *FailOnceAllocator = @ptrCast(@alignCast(ctx));
        self.inner.rawFree(memory, alignment, ra);
    }
};

const ToggleFailAllocator = struct {
    inner: std.mem.Allocator,
    fail_enabled: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    failures: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),

    fn allocator(self: *ToggleFailAllocator) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = alloc,
            .resize = resize,
            .remap = remap,
            .free = free,
        } };
    }

    fn shouldFail(self: *ToggleFailAllocator) bool {
        if (!self.fail_enabled.load(.acquire)) return false;
        _ = self.failures.fetchAdd(1, .monotonic);
        return true;
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *ToggleFailAllocator = @ptrCast(@alignCast(ctx));
        if (self.shouldFail()) return null;
        return self.inner.rawAlloc(len, alignment, ra);
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) bool {
        const self: *ToggleFailAllocator = @ptrCast(@alignCast(ctx));
        if (self.shouldFail()) return false;
        return self.inner.rawResize(memory, alignment, new_len, ra);
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) ?[*]u8 {
        const self: *ToggleFailAllocator = @ptrCast(@alignCast(ctx));
        if (self.shouldFail()) return null;
        return self.inner.rawRemap(memory, alignment, new_len, ra);
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self: *ToggleFailAllocator = @ptrCast(@alignCast(ctx));
        self.inner.rawFree(memory, alignment, ra);
    }
};

fn subscribeOp(comptime is_shared: bool, allocator: std.mem.Allocator, namespace_id: i64, conn_id: u64, msg_id: u64) PresenceOp {
    return if (is_shared) .{
        .op = .{ .subscribe_shared = .{
            .namespace_id = namespace_id,
            .conn_id = conn_id,
            .loop_id = 0,
            .msg_id = msg_id,
        } },
        .allocator = allocator,
    } else .{
        .op = .{ .subscribe_user = .{
            .namespace_id = namespace_id,
            .conn_id = conn_id,
            .loop_id = 0,
            .msg_id = msg_id,
        } },
        .allocator = allocator,
    };
}

fn isSubscribed(comptime is_shared: bool, manager: *const PresenceManager, namespace_id: i64, conn_id: u64) bool {
    const ns = manager.namespaces.get(namespace_id) orelse return false;
    return if (is_shared) ns.shared_subs.contains(conn_id) else ns.user_subs.contains(conn_id);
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
    try testing.expect(!send_queue.hasItems());
}

/// Drives processOp synchronously on an unspawned worker: no threads, no
/// notifier polling, and no cross-thread allocator or manager state races.
fn expectSubscribeFailureCleanup(comptime is_shared: bool) !void {
    const allocator = std.heap.smp_allocator;
    const user_fields = try makeTestUserFields(allocator);
    defer freeTestFields(allocator, user_fields);
    const shared_fields = try makeTestSharedSingleField(allocator);
    defer freeTestFields(allocator, shared_fields);

    var fail_alloc = FailOnceAllocator{ .inner = allocator };
    // SAFETY: initialized immediately below via init().
    var presence_manager: PresenceManager = undefined;
    presence_manager.init(testing.io, allocator, user_fields, shared_fields);
    defer presence_manager.deinit();
    defer presence_manager.allocator = allocator;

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

    // SAFETY: initialized immediately below via init().
    var ms: MemoryStrategy = undefined;
    try ms.init();
    defer ms.deinit();

    var send_queue = try SendQueueType.init(allocator);
    defer {
        while (send_queue.popFrom(0)) |entry| entry.deinit();
        send_queue.deinit();
    }

    // SAFETY: initialized immediately below via init().
    var worker: PresenceWorker = undefined;
    try worker.init(allocator, &ms, &presence_manager, &send_queue, .{}, null, null);
    defer worker.deinit();

    const conn_id: u64 = 100;
    worker.processOp(subscribeOp(is_shared, allocator, namespace_id, conn_id, 1));
    try testing.expect(isSubscribed(is_shared, &presence_manager, namespace_id, conn_id));
    {
        const entry = send_queue.popFrom(0) orelse return error.MissingResponse;
        defer entry.deinit();
    }
    try testing.expect(!send_queue.hasItems());

    // A fresh namespace forces getOrCreateNamespace to allocate on the failing
    // allocator, so the subscribe fails before any registration is created.
    const fresh_namespace = namespace_id + 1;
    fail_alloc.fail_once = true;
    presence_manager.allocator = fail_alloc.allocator();
    worker.processOp(subscribeOp(is_shared, allocator, fresh_namespace, 201, 3));
    presence_manager.allocator = allocator;
    try testing.expect(!isSubscribed(is_shared, &presence_manager, fresh_namespace, 201));
    try expectCatalogErrorFrame(allocator, &send_queue, 3);

    // Post-registration arena failure: roll back only a registration created by
    // this attempt. A fresh MemoryStrategy per case guarantees an empty arena
    // pool, so acquireArenaDeferred hits fail_alloc on its first allocation.
    try expectPostRegistrationFailure(is_shared, allocator, &fail_alloc, &presence_manager, conn_id, 4, true);
    try expectPostRegistrationFailure(is_shared, allocator, &fail_alloc, &presence_manager, 202, 5, false);
}

fn expectPostRegistrationFailure(
    comptime is_shared: bool,
    allocator: std.mem.Allocator,
    fail_alloc: *FailOnceAllocator,
    presence_manager: *PresenceManager,
    conn_id: u64,
    msg_id: u64,
    expect_registered: bool,
) !void {
    const namespace_id: i64 = 1;
    // SAFETY: initialized immediately below via initWithAllocator().
    var fail_ms: MemoryStrategy = undefined;
    try fail_ms.initWithAllocator(fail_alloc.allocator());
    defer fail_ms.deinit();
    var send_queue = try SendQueueType.init(allocator);
    defer {
        while (send_queue.popFrom(0)) |entry| entry.deinit();
        send_queue.deinit();
    }
    // SAFETY: initialized immediately below via init().
    var worker: PresenceWorker = undefined;
    try worker.init(allocator, &fail_ms, presence_manager, &send_queue, .{}, null, null);
    defer worker.deinit();

    fail_alloc.fail_once = true;
    worker.processOp(subscribeOp(is_shared, allocator, namespace_id, conn_id, msg_id));
    try testing.expectEqual(expect_registered, isSubscribed(is_shared, presence_manager, namespace_id, conn_id));
    try expectCatalogErrorFrame(allocator, &send_queue, msg_id);
}

test "PresenceWorker: subscribe_user failure rollback preserves repeat subscriptions" {
    try expectSubscribeFailureCleanup(false);
}

test "PresenceWorker: subscribe_shared failure rollback preserves repeat subscriptions" {
    try expectSubscribeFailureCleanup(true);
}
