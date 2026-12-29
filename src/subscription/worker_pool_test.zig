const std = @import("std");

const msgpack = @import("../msgpack_utils.zig");
const query_ast = @import("../query/ast.zig");
const qth = @import("../query/test_helpers.zig");
const schema_helpers = @import("../schema/test_helpers.zig");
const sth = @import("../storage_engine_test_helpers.zig");
const typed_doc_id = @import("../typed/doc_id.zig");
const tth = @import("../typed/test_helpers.zig");
const typed = @import("../typed/types.zig");
const wire_encode = @import("../wire/encode.zig");
const sub_test_helpers = @import("test_helpers.zig");
const SendQueueType = @import("../connection/send_queue.zig").SendQueue;
const MemoryStrategy = @import("../memory/strategy.zig").MemoryStrategy;
const ChangeQueue = @import("change_queue.zig").ChangeQueue;
const OwnedRecordChange = @import("change_queue.zig").OwnedRecordChange;
const computeShard = @import("change_queue.zig").computeShard;
const SubscriptionEngine = @import("engine.zig").SubscriptionEngine;
const SubscriptionWorker = @import("worker_pool.zig").SubscriptionWorker;
const SubscriptionWorkerPool = @import("worker_pool.zig").SubscriptionWorkerPool;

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

fn makeRecordWithId(allocator: std.mem.Allocator, id: typed_doc_id.DocId, status: []const u8) !typed.Record {
    var record = try tth.recordFromValues(allocator, &.{tth.valText(status)});
    // Set the id field at index 0
    record.values[0].deinit(allocator);
    record.values[0] = .{ .scalar = .{ .doc_id = id } };
    return record;
}

test "SubscriptionWorkerPool: matching change is processed and pushed to send_queue" {
    const allocator = std.heap.smp_allocator;
    var ctx: TestContext = undefined;
    try ctx.init(allocator);
    defer ctx.deinit();

    // Subscribe to items where status = "active"
    var filter = try qth.makeFilterWithConditions(allocator, &[_]query_ast.Condition{
        .{ .field_index = 3, .op = .eq, .value = tth.valText("active"), .field_type = .text, .items_type = null },
    });
    defer filter.deinit(allocator);

    const table = ctx.schema.table("items") orelse return error.TestExpectedValue;
    const sub_id: u64 = 100;
    const conn_id: u64 = 1;
    _ = try ctx.subscription_engine.subscribe(conn_id, table.index, filter, conn_id, sub_id, 0);

    var pool = try SubscriptionWorkerPool.init(
        allocator,
        1,
        &ctx.change_queue,
        &ctx.subscription_engine,
        &ctx.memory_strategy,
        &ctx.schema,
        &ctx.send_queue,
        TestContext.notifierFn,
        &ctx.notifier_called,
    );
    defer pool.deinit();
    defer pool.stop();

    try pool.start();

    // Push a matching change (status = "active")
    const doc_id: typed_doc_id.DocId = 42;
    const new_record = try makeRecordWithId(allocator, doc_id, "active");
    defer new_record.deinit(allocator);

    const change = OwnedRecordChange{
        .table_index = table.index,
        .namespace_id = 1,
        .doc_id = doc_id,
        .old_record = null,
        .new_record = new_record,
    };
    try sub_test_helpers.pushChange(&ctx.change_queue, &ctx.memory_strategy, change, null);

    // stop() shuts down the queue and joins the worker after its final drain.
    pool.stop();

    // Verify send_queue received the delta
    try testing.expect(ctx.send_queue.hasItems());

    // Verify notifier was called
    try testing.expect(ctx.notifier_called.load(.monotonic) > 0);

    // Drain and release the batched send_queue entry.
    const entry = ctx.send_queue.popFrom(0) orelse return error.MissingResponse;
    defer entry.deinit();
    const items = entry.items orelse return error.TestExpectedValue;
    try testing.expectEqual(@as(usize, 1), items.len);
    try testing.expectEqual(conn_id, items[0].conn_id);
}

test "SubscriptionWorkerPool: non-matching change does not push to send_queue" {
    const allocator = std.heap.smp_allocator;
    var ctx: TestContext = undefined;
    try ctx.init(allocator);
    defer ctx.deinit();

    // Subscribe to items where status = "active"
    var filter = try qth.makeFilterWithConditions(allocator, &[_]query_ast.Condition{
        .{ .field_index = 3, .op = .eq, .value = tth.valText("active"), .field_type = .text, .items_type = null },
    });
    defer filter.deinit(allocator);

    const table = ctx.schema.table("items") orelse return error.TestExpectedValue;
    _ = try ctx.subscription_engine.subscribe(1, table.index, filter, 1, 100, 0);

    var pool = try SubscriptionWorkerPool.init(
        allocator,
        1,
        &ctx.change_queue,
        &ctx.subscription_engine,
        &ctx.memory_strategy,
        &ctx.schema,
        &ctx.send_queue,
        TestContext.notifierFn,
        &ctx.notifier_called,
    );
    defer pool.deinit();
    defer pool.stop();

    try pool.start();

    // Push a non-matching change (status = "inactive")
    const doc_id: typed_doc_id.DocId = 43;
    const new_record = try makeRecordWithId(allocator, doc_id, "inactive");
    defer new_record.deinit(allocator);

    const change = OwnedRecordChange{
        .table_index = table.index,
        .namespace_id = 1,
        .doc_id = doc_id,
        .old_record = null,
        .new_record = new_record,
    };
    try sub_test_helpers.pushChange(&ctx.change_queue, &ctx.memory_strategy, change, null);

    // stop() is the production drain acknowledgment for a non-notifying job.
    pool.stop();

    // Verify send_queue is empty (no match)
    try testing.expect(!ctx.send_queue.hasItems());

    // Verify notifier was NOT called
    try testing.expectEqual(@as(u32, 0), ctx.notifier_called.load(.monotonic));
}

test "SubscriptionWorkerPool: multi-change batch delivers each change independently" {
    const allocator = std.heap.smp_allocator;
    var ctx: TestContext = undefined;
    try ctx.init(allocator);
    defer ctx.deinit();

    var filter = try qth.makeDefaultFilter(allocator);
    defer filter.deinit(allocator);

    const table = ctx.schema.table("items") orelse return error.TestExpectedValue;
    _ = try ctx.subscription_engine.subscribe(1, table.index, filter, 1, 100, 0);
    _ = try ctx.subscription_engine.subscribe(1, table.index, filter, 2, 100, 0);

    var pool = try SubscriptionWorkerPool.init(
        allocator,
        1,
        &ctx.change_queue,
        &ctx.subscription_engine,
        &ctx.memory_strategy,
        &ctx.schema,
        &ctx.send_queue,
        TestContext.notifierFn,
        &ctx.notifier_called,
    );
    defer pool.deinit();
    defer pool.stop();
    try pool.start();

    const entries = [_]struct { id: typed_doc_id.DocId, status: []const u8 }{
        .{ .id = 42, .status = "doc-42" },
        .{ .id = 43, .status = "doc-43" },
    };
    const handle = try ctx.memory_strategy.acquireArenaDeferred();
    defer handle.release();
    const changes = try handle.allocator().alloc(OwnedRecordChange, entries.len);
    for (changes, entries) |*change, entry| {
        change.* = .{
            .table_index = table.index,
            .namespace_id = 1,
            .doc_id = entry.id,
            .old_record = null,
            .new_record = try makeRecordWithId(handle.allocator(), entry.id, entry.status),
        };
    }
    handle.retain();
    ctx.change_queue.push(computeShard(1, table.index, entries[0].id, ctx.change_queue.shardCount()), changes, handle, null);

    pool.stop();

    var seen = [_][2]usize{ .{ 0, 0 }, .{ 0, 0 } };
    var deliveries: usize = 0;
    while (ctx.send_queue.popFrom(0)) |queue_entry| {
        defer queue_entry.deinit();
        const items = queue_entry.items orelse return error.TestExpectedValue;
        for (items) |item| {
            deliveries += 1;
            const conn_idx: usize = item.conn_id - 1;
            try testing.expect(conn_idx < seen.len);
            for (entries, 0..) |entry, doc_idx| {
                if (std.mem.indexOf(u8, item.data, entry.status) != null) seen[conn_idx][doc_idx] += 1;
            }
        }
    }
    try testing.expectEqual(@as(usize, 4), deliveries);
    for (seen) |conn_seen| {
        try testing.expectEqual(@as(usize, 1), conn_seen[0]);
        try testing.expectEqual(@as(usize, 1), conn_seen[1]);
    }
}

test "SubscriptionWorkerPool: mixed matching and non-matching changes in one batch" {
    const allocator = std.heap.smp_allocator;
    var ctx: TestContext = undefined;
    try ctx.init(allocator);
    defer ctx.deinit();

    var filter = try qth.makeFilterWithConditions(allocator, &[_]query_ast.Condition{
        .{ .field_index = 3, .op = .eq, .value = tth.valText("active"), .field_type = .text, .items_type = null },
    });
    defer filter.deinit(allocator);

    const table = ctx.schema.table("items") orelse return error.TestExpectedValue;
    _ = try ctx.subscription_engine.subscribe(1, table.index, filter, 1, 100, 0);

    var pool = try SubscriptionWorkerPool.init(
        allocator,
        1,
        &ctx.change_queue,
        &ctx.subscription_engine,
        &ctx.memory_strategy,
        &ctx.schema,
        &ctx.send_queue,
        TestContext.notifierFn,
        &ctx.notifier_called,
    );
    defer pool.deinit();
    defer pool.stop();
    try pool.start();

    const entries = [_]struct { id: typed_doc_id.DocId, status: []const u8 }{
        .{ .id = 1, .status = "active" },
        .{ .id = 2, .status = "inactive" },
        .{ .id = 3, .status = "active" },
    };
    const handle = try ctx.memory_strategy.acquireArenaDeferred();
    defer handle.release();
    const changes = try handle.allocator().alloc(OwnedRecordChange, entries.len);
    for (changes, entries) |*change, entry| {
        change.* = .{
            .table_index = table.index,
            .namespace_id = 1,
            .doc_id = entry.id,
            .old_record = null,
            .new_record = try makeRecordWithId(handle.allocator(), entry.id, entry.status),
        };
    }
    handle.retain();
    ctx.change_queue.push(computeShard(1, table.index, entries[0].id, ctx.change_queue.shardCount()), changes, handle, null);

    pool.stop();

    var deliveries: usize = 0;
    while (ctx.send_queue.popFrom(0)) |queue_entry| {
        defer queue_entry.deinit();
        const items = queue_entry.items orelse return error.TestExpectedValue;
        deliveries += items.len;
    }
    try testing.expectEqual(@as(usize, 2), deliveries);
    try testing.expectEqual(@as(u32, 2), ctx.notifier_called.load(.monotonic));
}

fn deltaOp(allocator: std.mem.Allocator, data: []const u8) !u64 {
    var reader: std.Io.Reader = .fixed(data);
    const message = try msgpack.decode(allocator, &reader);
    defer message.free(allocator);
    const arr = switch (message) {
        .arr => |items| items,
        else => return error.TestUnexpectedResult,
    };
    return switch (arr[2]) {
        .uint => |v| v,
        .int => |v| @intCast(v),
        else => return error.TestUnexpectedResult,
    };
}

test "SubscriptionWorker: multi-loop fanout pushes one entry per active loop" {
    const allocator = std.heap.smp_allocator;
    var ctx: TestContext = undefined;
    try ctx.init(allocator);
    defer ctx.deinit();

    const table = ctx.schema.table("items") orelse return error.TestExpectedValue;
    var filter = try qth.makeFilterWithConditions(allocator, &[_]query_ast.Condition{
        .{ .field_index = 3, .op = .eq, .value = tth.valText("active"), .field_type = .text, .items_type = null },
    });
    defer filter.deinit(allocator);

    const subs = [_]struct { conn_id: u64, loop_id: u8 }{
        .{ .conn_id = 101, .loop_id = 0 },
        .{ .conn_id = 102, .loop_id = 0 },
        .{ .conn_id = 103, .loop_id = 0 },
        .{ .conn_id = 201, .loop_id = 1 },
        .{ .conn_id = 202, .loop_id = 1 },
        .{ .conn_id = 301, .loop_id = 3 },
        .{ .conn_id = 302, .loop_id = 3 },
        .{ .conn_id = 303, .loop_id = 3 },
    };
    for (subs) |s| _ = try ctx.subscription_engine.subscribe(1, table.index, filter, s.conn_id, 1, s.loop_id);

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

    var new_record = try makeRecordWithId(allocator, 42, "active");
    defer new_record.deinit(allocator);

    const handle = try ctx.memory_strategy.acquireArenaDeferred();
    const matches = try ctx.subscription_engine.handleRecordChange(.{
        .namespace_id = 1,
        .table_index = table.index,
        .new_record = new_record,
        .old_record = null,
    }, handle.allocator());
    try testing.expectEqual(@as(usize, 8), matches.len);
    const set_suffix = try wire_encode.encodeSetDeltaSuffix(handle.allocator(), table.index, new_record, table);
    worker.dispatchDeltasToMatches(matches, set_suffix, null, handle); // consumes handle

    try testing.expectEqual(@as(u32, 1), ctx.notifier_called.load(.monotonic));
    try testing.expect(ctx.send_queue.popFrom(2) == null);

    var seen: std.AutoHashMapUnmanaged(u64, void) = .empty;
    defer seen.deinit(allocator);
    const expected_per_loop = [4]usize{ 3, 2, 0, 3 };
    for (expected_per_loop, 0..) |expected, loop| {
        if (expected == 0) {
            try testing.expect(ctx.send_queue.popFrom(loop) == null);
            continue;
        }
        const entry = ctx.send_queue.popFrom(loop) orelse return error.TestExpectedValue;
        defer entry.deinit();
        try testing.expect(ctx.send_queue.popFrom(loop) == null);
        try testing.expect(entry.items != null);
        try testing.expectEqual(@as(usize, 0), entry.data.len);
        const items = entry.items.?;
        try testing.expectEqual(expected, items.len);
        for (items) |item| {
            try testing.expectEqual(@as(u8, @intCast(loop)), item.loop_id);
            try testing.expect(item.data.len > 0);
            try seen.put(allocator, item.conn_id, {});
        }
    }
    try testing.expectEqual(@as(u32, 8), seen.count());
    for (subs) |s| try testing.expect(seen.contains(s.conn_id));
}

test "SubscriptionWorker: multi-loop fanout sends set_op and remove deltas to matching loops" {
    const allocator = std.heap.smp_allocator;
    var ctx: TestContext = undefined;
    try ctx.init(allocator);
    defer ctx.deinit();

    const table = ctx.schema.table("items") orelse return error.TestExpectedValue;
    var old_filter = try qth.makeFilterWithConditions(allocator, &[_]query_ast.Condition{
        .{ .field_index = 3, .op = .eq, .value = tth.valText("old"), .field_type = .text, .items_type = null },
    });
    defer old_filter.deinit(allocator);
    var new_filter = try qth.makeFilterWithConditions(allocator, &[_]query_ast.Condition{
        .{ .field_index = 3, .op = .eq, .value = tth.valText("new"), .field_type = .text, .items_type = null },
    });
    defer new_filter.deinit(allocator);

    try ctx.subscription_engine.subscribe(1, table.index, old_filter, 101, 1, 1);
    try ctx.subscription_engine.subscribe(1, table.index, new_filter, 303, 1, 3);

    var old_record = try makeRecordWithId(allocator, 42, "old");
    defer old_record.deinit(allocator);
    var new_record = try makeRecordWithId(allocator, 42, "new");
    defer new_record.deinit(allocator);

    const handle = try ctx.memory_strategy.acquireArenaDeferred();
    const matches = try ctx.subscription_engine.handleRecordChange(.{
        .namespace_id = 1,
        .table_index = table.index,
        .new_record = new_record,
        .old_record = old_record,
    }, handle.allocator());
    try testing.expectEqual(@as(usize, 2), matches.len);
    const set_suffix = try wire_encode.encodeSetDeltaSuffix(handle.allocator(), table.index, new_record, table);
    const remove_suffix = try wire_encode.encodeDeleteDeltaSuffix(handle.allocator(), table.index, .{ .scalar = .{ .doc_id = 42 } });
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
    worker.dispatchDeltasToMatches(matches, set_suffix, remove_suffix, handle);

    try testing.expectEqual(@as(u32, 1), ctx.notifier_called.load(.monotonic));
    for ([_]struct { loop: usize, conn_id: u64, op: u64 }{
        .{ .loop = 1, .conn_id = 101, .op = 1 }, // DeltaOp.remove
        .{ .loop = 3, .conn_id = 303, .op = 0 }, // DeltaOp.set
    }) |case| {
        const entry = ctx.send_queue.popFrom(case.loop) orelse return error.TestExpectedValue;
        defer entry.deinit();
        try testing.expect(ctx.send_queue.popFrom(case.loop) == null);
        const items = entry.items orelse return error.TestExpectedValue;
        try testing.expectEqual(@as(usize, 1), items.len);
        try testing.expectEqual(case.conn_id, items[0].conn_id);
        try testing.expectEqual(case.op, try deltaOp(allocator, items[0].data));
    }
    try testing.expect(ctx.send_queue.popFrom(0) == null);
    try testing.expect(ctx.send_queue.popFrom(2) == null);
}
