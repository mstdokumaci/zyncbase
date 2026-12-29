const std = @import("std");

const query_ast = @import("../query/ast.zig");
const qth = @import("../query/test_helpers.zig");
const schema_helpers = @import("../schema/test_helpers.zig");
const sth = @import("../storage_engine_test_helpers.zig");
const typed_doc_id = @import("../typed/doc_id.zig");
const tth = @import("../typed/test_helpers.zig");
const typed = @import("../typed/types.zig");
const sub_test_helpers = @import("test_helpers.zig");
const SendQueueType = @import("../connection/send_queue.zig").SendQueue;
const MemoryStrategy = @import("../memory/strategy.zig").MemoryStrategy;
const ChangeQueue = @import("change_queue.zig").ChangeQueue;
const OwnedRecordChange = @import("change_queue.zig").OwnedRecordChange;
const computeShard = @import("change_queue.zig").computeShard;
const SubscriptionEngine = @import("engine.zig").SubscriptionEngine;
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
        while (self.send_queue.popFrom(0)) |entry| {
            entry.deinit();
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
