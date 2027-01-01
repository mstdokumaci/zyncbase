const std = @import("std");

const app_test_helpers = @import("app_test_helpers.zig");
const send_queue_mod = @import("connection/send_queue.zig");
const msgpack = @import("msgpack_utils.zig");
const query_ast = @import("query/ast.zig");
const query_parser = @import("query/parser.zig");
const qth = @import("query/test_helpers.zig");
const schema_parse = @import("schema/parse.zig");
const schema_system = @import("schema/system.zig");
const schema_helpers = @import("schema/test_helpers.zig");
const schema_types = @import("schema/types.zig");
const storage_mod = @import("storage_engine.zig");
const sth = @import("storage_engine_test_helpers.zig");
const typed_doc_id = @import("typed/doc_id.zig");
const tth = @import("typed/test_helpers.zig");
const typed = @import("typed/types.zig");
const MessageType = @import("wire/message_type.zig").MessageType;

const testing = std.testing;
const SendQueueEntry = send_queue_mod.Entry;
const StorageEngine = sth.StorageEngine;

// Wire marker for the "type" key + numeric message ID, e.g. type:"WriteError"
fn typeMarker(comptime t: MessageType) [2]u8 {
    const arity: u8 = switch (t) {
        .write_committed => 2,
        .write_error => 5,
        else => @compileError("unsupported outcome type"),
    };
    return .{ 0x90 | arity, @backingInt(t) };
}

test "StorageEngine: init and deinit" {
    const allocator = std.heap.smp_allocator;

    var fields_arr = [_]sth.Field{schema_helpers.makeField("val", .text)};
    const table = schema_helpers.makeTable("_dummy", &fields_arr);
    var ctx: sth.EngineTestContext = undefined;
    try sth.setupEngineWithOptions(&ctx, allocator, "engine-init", table, .{ .in_memory = false });
    defer ctx.deinit();

    // Verify database file was created
    const db_path = try std.fs.path.join(allocator, &.{ ctx.test_context.test_dir, "zyncbase.db" });
    defer allocator.free(db_path);
    const file = try std.Io.Dir.cwd().openFile(std.testing.io, db_path, .{});
    file.close(std.testing.io);
}
test "StorageEngine: insert and select basic" {
    const allocator = std.heap.smp_allocator;

    var fields_arr = [_]sth.Field{
        schema_helpers.makeField("name", .text),
        schema_helpers.makeField("age", .integer),
    };
    const table = schema_helpers.makeTable("people", &fields_arr);

    var ctx: sth.EngineTestContext = undefined;
    try sth.setupEngine(&ctx, allocator, "crud-basic", table);
    defer ctx.deinit();
    const people = try ctx.table("people");

    // Insert
    try people.insertNamed(1, 1, .{
        sth.named("name", tth.valText("Alice")),
        sth.named("age", tth.valInt(30)),
    });
    try people.flush();

    // Select
    var doc = try people.getOne(allocator, 1, 1);
    defer doc.deinit();
    _ = try doc.expectFieldString("name", "Alice");
    _ = try doc.expectFieldInt("age", 30);
}
test "StorageEngine: update document" {
    const allocator = std.heap.smp_allocator;

    var fields_arr = [_]sth.Field{
        schema_helpers.makeField("val", .text),
    };
    const table = schema_helpers.makeTable("test", &fields_arr);

    var ctx: sth.EngineTestContext = undefined;
    try sth.setupEngine(&ctx, allocator, "crud-update", table);
    defer ctx.deinit();
    const docs = try ctx.table("test");

    try docs.insertText(1, 1, "val", "v1");
    try docs.flush();

    try docs.insertText(1, 1, "val", "v2");
    try docs.flush();

    var doc = try docs.getOne(allocator, 1, 1);
    defer doc.deinit();
    _ = try doc.expectFieldString("val", "v2");
}
test "StorageEngine: delete document" {
    const allocator = std.heap.smp_allocator;

    var fields_arr = [_]sth.Field{
        schema_helpers.makeField("val", .text),
    };
    const table = schema_helpers.makeTable("test", &fields_arr);

    var ctx: sth.EngineTestContext = undefined;
    try sth.setupEngine(&ctx, allocator, "crud-delete", table);
    defer ctx.deinit();
    const docs = try ctx.table("test");

    try docs.insertText(1, 1, "val", "foo");
    try docs.flush();

    try docs.deleteDocument(1, 1);
    try docs.flush();

    const record = try docs.readDoc(allocator, 1, 1);
    defer if (record) |r| r.deinit(allocator);
    try testing.expect(record == null);
}
test "StorageEngine: upsertDocument and selectDocument" {
    const allocator = std.heap.smp_allocator;
    var fields_arr = [_]sth.Field{schema_helpers.makeField("val", .text)};
    const table = schema_helpers.makeTable("items", &fields_arr);
    var ctx: sth.EngineTestContext = undefined;
    try sth.setupEngine(&ctx, allocator, "engine-crud", table);
    defer ctx.deinit();
    const items = try ctx.table("items");

    // Set a value
    try items.insertText(1, 2, "val", "test");
    // Flush writes
    try items.flush();
    // Get the value
    var doc = try items.getOne(allocator, 1, 2);
    defer doc.deinit();
    _ = try doc.expectFieldString("val", "test");
}
test "StorageEngine: selectDocument non-existent key" {
    const allocator = std.heap.smp_allocator;
    var fields_arr = [_]sth.Field{schema_helpers.makeField("val", .text)};
    const table = schema_helpers.makeTable("items", &fields_arr);
    var ctx: sth.EngineTestContext = undefined;
    try sth.setupEngine(&ctx, allocator, "engine-nonexistent", table);
    defer ctx.deinit();
    const items = try ctx.table("items");

    const record = try items.readDoc(allocator, 999, 2);
    defer if (record) |r| r.deinit(allocator);
    try testing.expect(record == null);
}
test "StorageEngine: update existing document" {
    const allocator = std.heap.smp_allocator;
    var fields_arr = [_]sth.Field{schema_helpers.makeField("val", .text)};
    const table = schema_helpers.makeTable("items", &fields_arr);
    var ctx: sth.EngineTestContext = undefined;
    try sth.setupEngine(&ctx, allocator, "engine-update", table);
    defer ctx.deinit();
    const items = try ctx.table("items");

    // Set initial value
    try items.insertText(1, 2, "val", "initial");
    try items.flush();
    // Update value
    try items.insertText(1, 2, "val", "updated");
    try items.flush();
    // Get the value
    var doc = try items.getOne(allocator, 1, 2);
    defer doc.deinit();
    _ = try doc.expectFieldString("val", "updated");
}
test "StorageEngine: query collection" {
    const allocator = std.heap.smp_allocator;
    var fields_arr = [_]sth.Field{schema_helpers.makeField("name", .text)};
    const table = schema_helpers.makeTable("people", &fields_arr);
    var ctx: sth.EngineTestContext = undefined;
    try sth.setupEngine(&ctx, allocator, "engine-query", table);
    defer ctx.deinit();
    const people = try ctx.table("people");

    // Set multiple documents
    try people.insertText(1, 2, "name", "Alice");
    try people.insertText(2, 2, "name", "Bob");
    try people.flush();
    // Query for collection using empty filter
    var filter = try qth.makeDefaultFilter(allocator);
    defer filter.deinit(allocator);
    const qres = try people.queryDocs(allocator, 2, &filter);
    defer qres.deinit(allocator);
    try testing.expectEqual(@as(usize, 2), qres.records.len);
}

test "StorageEngine: multi-field keyset pagination preserves total order" {
    const engine_allocator = std.heap.smp_allocator;
    const query_allocator = std.testing.allocator;
    var fields_arr = [_]sth.Field{
        schema_helpers.makeField("priority", .integer),
        schema_helpers.makeField("rank", .integer),
    };
    const table = schema_helpers.makeTable("items", &fields_arr);
    var ctx: sth.EngineTestContext = undefined;
    try sth.setupEngine(&ctx, engine_allocator, "engine-multi-sort-pagination", table);
    defer ctx.deinit();
    const items = try ctx.table("items");

    try items.insertNamed(1, 2, .{ sth.named("priority", tth.valInt(2)), sth.named("rank", tth.valInt(1)) });
    try items.insertNamed(2, 2, .{ sth.named("priority", tth.valInt(2)), sth.named("rank", tth.valInt(1)) });
    try items.insertNamed(3, 2, .{ sth.named("priority", tth.valInt(2)), sth.named("rank", tth.valInt(2)) });
    try items.insertNamed(4, 2, .{ sth.named("priority", tth.valInt(1)), sth.named("rank", tth.valInt(0)) });
    try items.insertNamed(5, 2, .{sth.named("priority", tth.valInt(1))});
    try items.flush();

    const Expect = struct {
        fn ids(records: []const typed.Record, expected: []const typed_doc_id.DocId) !void {
            try testing.expectEqual(expected.len, records.len);
            for (records, expected) |record, expected_id| {
                const value = record.values[schema_system.id_field_index];
                if (value != .scalar or value.scalar != .doc_id) return error.TestExpectedValue;
                try testing.expectEqual(expected_id, value.scalar.doc_id);
            }
        }
    };

    const filter_payload = try qth.createQueryFilterPayload(query_allocator, items.metadata, .{
        .orderBy = .{ .{ "priority", 1 }, .{ "rank", 0 } },
        .limit = 2,
    });
    defer filter_payload.free(query_allocator);
    var filter = try query_parser.parseQueryFilter(query_allocator, &ctx.schema, items.metadata.index, qth.fieldsOf(filter_payload));
    defer filter.deinit(query_allocator);

    {
        const page = try items.queryDocs(query_allocator, 2, &filter);
        defer page.deinit(query_allocator);
        try Expect.ids(page.records, &.{ 1, 2 });
        const token = page.next_cursor orelse return error.TestExpectedValue;
        filter.after = try query_parser.decodeCursorToken(
            query_allocator,
            token,
            items.metadata.index,
            items.metadata,
            filter.order_by,
        );
    }
    {
        const page = try items.queryDocs(query_allocator, 2, &filter);
        defer page.deinit(query_allocator);
        try Expect.ids(page.records, &.{ 3, 4 });
        const token = page.next_cursor orelse return error.TestExpectedValue;
        const next = try query_parser.decodeCursorToken(
            query_allocator,
            token,
            items.metadata.index,
            items.metadata,
            filter.order_by,
        );
        if (filter.after) |*old| old.deinit(query_allocator);
        filter.after = next;
    }
    {
        const page = try items.queryDocs(query_allocator, 2, &filter);
        defer page.deinit(query_allocator);
        try Expect.ids(page.records, &.{5});
        try testing.expectEqual(@as(?[]const u8, null), page.next_cursor);
    }

    const id_filter_payload = try qth.createQueryFilterPayload(query_allocator, items.metadata, .{
        .orderBy = .{.{ "id", 1 }},
        .limit = 3,
    });
    defer id_filter_payload.free(query_allocator);
    var id_filter = try query_parser.parseQueryFilter(query_allocator, &ctx.schema, items.metadata.index, qth.fieldsOf(id_filter_payload));
    defer id_filter.deinit(query_allocator);

    {
        const page = try items.queryDocs(query_allocator, 2, &id_filter);
        defer page.deinit(query_allocator);
        try Expect.ids(page.records, &.{ 5, 4, 3 });
        const token = page.next_cursor orelse return error.TestExpectedValue;
        id_filter.after = try query_parser.decodeCursorToken(
            query_allocator,
            token,
            items.metadata.index,
            items.metadata,
            id_filter.order_by,
        );
    }
    {
        const page = try items.queryDocs(query_allocator, 2, &id_filter);
        defer page.deinit(query_allocator);
        try Expect.ids(page.records, &.{ 2, 1 });
        try testing.expectEqual(@as(?[]const u8, null), page.next_cursor);
    }
}
test "StorageEngine: duplicate ids across namespaces are rejected" {
    const allocator = std.heap.smp_allocator;
    var fields_arr = [_]sth.Field{schema_helpers.makeField("val", .text)};
    const table = schema_helpers.makeTable("items", &fields_arr);
    var ctx: sth.EngineTestContext = undefined;
    try sth.setupEngine(&ctx, allocator, "engine-namespaces", table);
    defer ctx.deinit();
    const items = try ctx.table("items");

    // Insert the initial document.
    try items.insertText(1, 3, "val", "ns1");
    try items.flush();

    // Reusing the same id from another namespace must fail instead of mutating
    // the existing hidden row.
    try items.insertText(1, 4, "val", "ns2");
    try items.flush();

    var doc1 = try items.getOne(allocator, 1, 3);
    defer doc1.deinit();
    _ = try doc1.expectFieldString("val", "ns1");

    const record = try items.readDoc(allocator, 1, 4);
    defer if (record) |r| r.deinit(allocator);
    try testing.expect(record == null);
}

test "StorageEngine: batchWrites false flushes single write without timeout delay" {
    const allocator = std.heap.smp_allocator;
    var fields_arr = [_]sth.Field{schema_helpers.makeField("val", .text)};
    const table = schema_helpers.makeTable("items", &fields_arr);
    var ctx: sth.EngineTestContext = undefined;
    try sth.setupEngineWithPerformance(
        &ctx,
        allocator,
        "engine-batch-writes-disabled",
        table,
        .{ .batch_writes = false, .batch_timeout = 5_000 },
        .{ .in_memory = true, .reader_pool_size = 1 },
    );
    defer ctx.deinit();

    const start_ns = std.Io.Clock.awake.now(std.testing.io).toNanoseconds();
    try ctx.insertText("items", 1, 5, "val", "value1");
    try ctx.engine.flushPendingWrites();
    const elapsed = std.Io.Clock.awake.now(std.testing.io).toNanoseconds() - start_ns;
    try testing.expect(elapsed < std.time.ns_per_s);

    const record = try (try ctx.table("items")).readDoc(allocator, 1, 5);
    defer if (record) |r| r.deinit(allocator);
    try testing.expect(record != null);
}

test "StorageEngine: concurrent reads" {
    const allocator = std.heap.smp_allocator;
    var fields_arr = [_]sth.Field{schema_helpers.makeField("val", .integer)};
    const table = schema_helpers.makeTable("items", &fields_arr);
    var ctx: sth.EngineTestContext = undefined;
    try sth.setupEngine(&ctx, allocator, "engine-concurrent", table);
    defer ctx.deinit();
    const engine = &ctx.engine;

    // Set some values
    try ctx.insertInt("items", 1, 2, "val", 1);
    try ctx.insertInt("items", 2, 2, "val", 1);
    try engine.flushPendingWrites();
    // Perform multiple concurrent reads
    const items_table_index = ctx.tableIndex("items");
    const Thread = struct {
        fn readKey(eng: *sth.StorageEngine, alloc: std.mem.Allocator, table_index: usize, id: u128) !void {
            const record = try sth.readDoc(alloc, eng, table_index, id, 2);
            defer if (record) |r| r.deinit(alloc);
            try testing.expect(record != null);
        }
    };
    var threads: [4]std.Thread = undefined;
    for (&threads, 0..) |*thread, i| {
        const id: u128 = if (i % 2 == 0) 1 else 2;
        thread.* = try std.Thread.spawn(.{}, Thread.readKey, .{ engine, allocator, items_table_index, id });
    }
    for (threads) |thread| {
        thread.join();
    }
}
test "StorageEngine: all pending writes are flushed before deinit returns" {
    // Regression test for brittle shutdown synchronization.
    // Previously deinit() used a fixed 50ms sleep before joining the write
    // thread, which could race and lose in-flight writes. Now it signals
    // work_cond and joins cleanly, guaranteeing the write thread has flushed
    // its remaining batch before deinit returns.
    const allocator = std.heap.smp_allocator;

    var fields_arr = [_]sth.Field{schema_helpers.makeField("val", .integer)};
    const table = schema_helpers.makeTable("items", &fields_arr);
    const num_keys = 50;
    var test_dir: []const u8 = undefined;

    {
        // Enqueue a burst of writes without waiting: deinit must flush them.
        var ctx: sth.EngineTestContext = undefined;
        try sth.setupEngineWithOptions(&ctx, allocator, "engine-deinit-flush", table, .{ .in_memory = false });
        errdefer ctx.deinit();
        // We dupe the test_dir because deinitNoCleanup will free the copy in ctx,
        // but we need it for the second part of the test.
        test_dir = try allocator.dupe(u8, ctx.test_context.test_dir);
        for (0..num_keys) |i| {
            const id: u128 = i + 1;
            try ctx.insertInt("items", id, 1, "val", @intCast(i));
        }
        // deinitNoCleanup will stop the engine but NOT delete the files.
        ctx.deinitNoCleanup();
    }
    defer allocator.free(test_dir);
    defer if (std.Io.Dir.cwd().deleteTree(std.testing.io, test_dir)) |_| {} else |_| {};

    // Reopen the same database and verify every key is present.
    // We use setupEngineWithDir which reuses the existing data.
    var verify_ctx: sth.EngineTestContext = undefined;
    try sth.setupEngineWithDir(&verify_ctx, allocator, test_dir, table, .{
        .in_memory = false,
    });
    defer verify_ctx.deinit();

    for (0..num_keys) |i| {
        const id: u128 = i + 1;
        const record = try (try verify_ctx.table("items")).readDoc(allocator, id, 1);
        defer if (record) |r| r.deinit(allocator);
        try testing.expect(record != null);
    }
}
test "StorageEngine: engine healthy after start" {
    const allocator = std.heap.smp_allocator;
    var fields_arr = [_]sth.Field{schema_helpers.makeField("val", .text)};
    const table = schema_helpers.makeTable("items", &fields_arr);
    var ctx: sth.EngineTestContext = undefined;
    try sth.setupEngine(&ctx, allocator, "engine-healthy-start", table);
    defer ctx.deinit();

    try testing.expect(ctx.engine.isHealthy());
    try testing.expect(ctx.engine.write_worker.isHealthy());
}
test "StorageEngine: writes rejected when engine unhealthy" {
    const allocator = std.heap.smp_allocator;
    var fields_arr = [_]sth.Field{schema_helpers.makeField("val", .text)};
    const table = schema_helpers.makeTable("items", &fields_arr);
    var ctx: sth.EngineTestContext = undefined;
    try sth.setupEngine(&ctx, allocator, "engine-unhealthy-reject", table);
    defer ctx.deinit();
    const engine = &ctx.engine;

    engine.write_worker.is_healthy.store(false, .release);
    defer engine.write_worker.is_healthy.store(true, .release);

    try testing.expect(!engine.isHealthy());

    const err1 = ctx.insertField("items", 1, 1, "val", tth.valInt(1));
    try testing.expectError(sth.StorageError.EngineUnhealthy, err1);

    const err2 = (try ctx.table("items")).deleteDocument(1, 1);
    try testing.expectError(sth.StorageError.EngineUnhealthy, err2);
}
test "StorageEngine: writes are refused while the writer holds max_pending_writes ops" {
    const allocator = std.heap.smp_allocator;
    var fields_arr = [_]sth.Field{schema_helpers.makeField("val", .text)};
    const table = schema_helpers.makeTable("items", &fields_arr);
    var ctx: sth.EngineTestContext = undefined;
    try sth.setupEngine(&ctx, allocator, "engine-write-admission", table);
    defer ctx.deinit();
    const engine = &ctx.engine;

    // Pretend the queue is full; the writer never sees these phantom ops.
    engine.write_worker.flush_wg.add(StorageEngine.max_pending_writes);
    const refused = ctx.insertField("items", 1, 1, "val", tth.valText("a"));
    engine.write_worker.flush_wg.done(StorageEngine.max_pending_writes);
    try testing.expectError(sth.StorageError.WriteQueueFull, refused);

    try ctx.insertField("items", 1, 1, "val", tth.valText("a"));
    try engine.flushPendingWrites();
    const record = try sth.readDoc(allocator, engine, ctx.tableIndex("items"), 1, 1);
    defer if (record) |r| r.deinit(allocator);
    try testing.expect(record != null);
}

test "StorageEngine: reads are refused while the reader queue holds max_pending_reads requests" {
    const allocator = std.heap.smp_allocator;
    var fields_arr = [_]sth.Field{schema_helpers.makeField("val", .text)};
    const table = schema_helpers.makeTable("items", &fields_arr);
    var ctx: sth.EngineTestContext = undefined;
    try sth.setupEngine(&ctx, allocator, "engine-read-admission", table);
    defer ctx.deinit();
    const engine = &ctx.engine;

    // Same phantom-count trick: the reader pool never pops these.
    const queue = &engine.read_request_queue;
    queue.mutex.lockUncancelable(queue.io);
    const before = queue.count.load(.monotonic);
    queue.count.store(before + StorageEngine.max_pending_reads, .monotonic);
    queue.mutex.unlock(queue.io);
    defer {
        queue.mutex.lockUncancelable(queue.io);
        queue.count.store(queue.count.load(.monotonic) - StorageEngine.max_pending_reads, .monotonic);
        queue.mutex.unlock(queue.io);
    }

    // Refused requests stay owned by the caller, so an empty filter needs no cleanup.
    const request: storage_mod.ReadRequest = .{
        .conn_id = 1,
        .loop_id = 0,
        .msg_id = 1,
        .table_index = ctx.tableIndex("items"),
        .namespace_id = 1,
        .filter = .{ .order_by = &.{} },
    };
    try testing.expectError(sth.StorageError.ReadQueueFull, engine.enqueueRead(request));
}

test "StorageEngine: a query without a limit is capped at max_query_limit rows" {
    const allocator = std.heap.smp_allocator;
    var fields_arr = [_]sth.Field{schema_helpers.makeField("val", .text)};
    const table = schema_helpers.makeTable("items", &fields_arr);
    var ctx: sth.EngineTestContext = undefined;
    try sth.setupEngine(&ctx, allocator, "engine-no-limit-cap", table);
    defer ctx.deinit();
    const items = try ctx.table("items");
    const cap = query_parser.max_query_limit;

    const pending = try allocator.alloc(sth.PendingUpsert, cap + 1);
    defer allocator.free(pending);
    for (pending, 0..) |*p, i| p.* = .{ .table_index = items.metadata.index, .id = @intCast(i + 1), .columns = &.{} };

    var filter = try qth.makeDefaultFilter(allocator);
    defer filter.deinit(allocator);

    // Exactly at the cap: every row, and no cursor.
    try sth.flushUpsertsNow(&ctx.engine, 1, pending[0..cap]);
    {
        const all = try items.queryDocs(allocator, 1, &filter);
        defer all.deinit(allocator);
        try testing.expectEqual(@as(usize, cap), all.records.len);
        try testing.expect(all.next_cursor == null);
    }

    // One past the cap: no cursor to page with, so the read fails instead.
    try sth.flushUpsertsNow(&ctx.engine, 1, pending[cap..]);
    try testing.expectError(error.ResponseTooLarge, items.queryDocs(allocator, 1, &filter));

    // A client limit still pages.
    filter.limit = cap;
    const page = try items.queryDocs(allocator, 1, &filter);
    defer page.deinit(allocator);
    try testing.expectEqual(@as(usize, cap), page.records.len);
    try testing.expect(page.next_cursor != null);
}

test "StorageEngine: a query stops reading once its rows exceed the response budget" {
    const allocator = std.heap.smp_allocator;
    var fields_arr = [_]sth.Field{schema_helpers.makeField("val", .text)};
    const table = schema_helpers.makeTable("items", &fields_arr);
    var ctx: sth.EngineTestContext = undefined;
    try sth.setupEngineWithOptions(&ctx, allocator, "engine-byte-budget", table, .{
        .in_memory = true,
        .reader_pool_size = 1,
        .max_query_response_size = 4096,
    });
    defer ctx.deinit();
    const items = try ctx.table("items");
    const val_idx = items.metadata.fieldIndex("val") orelse return error.TestExpectedValue;

    const text = try allocator.alloc(u8, 1000);
    defer allocator.free(text);
    @memset(text, 'x');
    const columns = [_]sth.ColumnValue{.{ .index = val_idx, .value = tth.valText(text) }};
    var pending: [5]sth.PendingUpsert = undefined;
    for (&pending, 0..) |*p, i| p.* = .{ .table_index = items.metadata.index, .id = @intCast(i + 1), .columns = &columns };

    var filter = try qth.makeDefaultFilter(allocator);
    defer filter.deinit(allocator);

    // 3,000 text bytes fit the 4 KiB budget.
    try sth.flushUpsertsNow(&ctx.engine, 1, pending[0..3]);
    {
        const fits = try items.queryDocs(allocator, 1, &filter);
        defer fits.deinit(allocator);
        try testing.expectEqual(@as(usize, 3), fits.records.len);
    }

    // 5,000 do not, whatever the row count.
    try sth.flushUpsertsNow(&ctx.engine, 1, pending[3..]);
    try testing.expectError(error.ResponseTooLarge, items.queryDocs(allocator, 1, &filter));
}

test "StorageEngine: ensureHealthy returns error when unhealthy" {
    const allocator = std.heap.smp_allocator;
    var fields_arr = [_]sth.Field{schema_helpers.makeField("val", .text)};
    const table = schema_helpers.makeTable("items", &fields_arr);
    var ctx: sth.EngineTestContext = undefined;
    try sth.setupEngine(&ctx, allocator, "engine-ensure-healthy", table);
    defer ctx.deinit();
    const engine = &ctx.engine;

    try engine.ensureHealthy();

    engine.write_worker.is_healthy.store(false, .release);
    defer engine.write_worker.is_healthy.store(true, .release);

    try testing.expectError(sth.StorageError.EngineUnhealthy, engine.ensureHealthy());
}

test "StorageEngine: conditional update with failing precondition is rejected and leaves the row untouched" {
    const allocator = std.heap.smp_allocator;
    var fields_arr = [_]sth.Field{schema_helpers.makeField("val", .text)};
    const table = schema_helpers.makeTable("items", &fields_arr);
    var ctx: sth.EngineTestContext = undefined;
    try sth.setupEngine(&ctx, allocator, "precondition-fail", table);
    defer ctx.deinit();

    const table_meta = try ctx.tableMetadata("items");
    const val_idx = table_meta.fieldIndex("val") orelse return error.TestExpectedValue;
    const ns: i64 = 1;
    const id: typed_doc_id.DocId = 1;

    const seed = [_]sth.ColumnValue{.{ .index = val_idx, .value = .{ .scalar = .{ .text = "original" } } }};
    try sth.enqueueUpsert(&ctx.engine, table_meta.index, id, ns, 1, &seed, null, null);
    try ctx.engine.flushPendingWrites();

    var precondition = try makeGuardPredicate(allocator, val_idx, .text, try tth.valTextOwned(allocator, "different"));
    defer precondition.deinit(allocator);

    const update = [_]sth.ColumnValue{.{ .index = val_idx, .value = .{ .scalar = .{ .text = "updated" } } }};
    const conn_id: u64 = 7001;
    const msg_id: u64 = 7;
    try sth.enqueueUpdateConditional(&ctx.engine, table_meta.index, id, ns, &update, null, precondition, .{ .conn_id = conn_id, .loop_id = 0, .msg_id = msg_id });
    try ctx.engine.flushPendingWrites();

    const rec = try sth.readDoc(allocator, &ctx.engine, table_meta.index, id, ns);
    defer if (rec) |r| r.deinit(allocator);
    try testing.expect(rec != null);
    try testing.expectEqualStrings("original", rec.?.values[val_idx].scalar.text);

    const entries = try drainOutcomes(&(ctx.test_context.send_queue orelse return error.TestExpectedValue));
    defer {
        for (entries) |e| e.deinit();
        allocator.free(entries);
    }
    try testing.expectEqual(@as(usize, 1), entries.len);
    try testing.expectEqual(conn_id, entries[0].conn_id);
    try testing.expect(std.mem.indexOf(u8, entries[0].data, &typeMarker(.write_error)) != null);
    try testing.expect(std.mem.indexOf(u8, entries[0].data, "PRECONDITION_FAILED") != null);
}

test "StorageEngine: conditional update with passing precondition applies" {
    const allocator = std.heap.smp_allocator;
    var fields_arr = [_]sth.Field{schema_helpers.makeField("val", .text)};
    const table = schema_helpers.makeTable("items", &fields_arr);
    var ctx: sth.EngineTestContext = undefined;
    try sth.setupEngine(&ctx, allocator, "precondition-pass", table);
    defer ctx.deinit();

    const table_meta = try ctx.tableMetadata("items");
    const val_idx = table_meta.fieldIndex("val") orelse return error.TestExpectedValue;
    const ns: i64 = 1;
    const id: typed_doc_id.DocId = 1;

    const seed = [_]sth.ColumnValue{.{ .index = val_idx, .value = .{ .scalar = .{ .text = "original" } } }};
    try sth.enqueueUpsert(&ctx.engine, table_meta.index, id, ns, 1, &seed, null, null);
    try ctx.engine.flushPendingWrites();

    var precondition = try makeGuardPredicate(allocator, val_idx, .text, try tth.valTextOwned(allocator, "original"));
    defer precondition.deinit(allocator);

    const update = [_]sth.ColumnValue{.{ .index = val_idx, .value = .{ .scalar = .{ .text = "updated" } } }};
    const conn_id: u64 = 7002;
    const msg_id: u64 = 8;
    try sth.enqueueUpdateConditional(&ctx.engine, table_meta.index, id, ns, &update, null, precondition, .{ .conn_id = conn_id, .loop_id = 0, .msg_id = msg_id });
    try ctx.engine.flushPendingWrites();

    const rec = try sth.readDoc(allocator, &ctx.engine, table_meta.index, id, ns);
    defer if (rec) |r| r.deinit(allocator);
    try testing.expect(rec != null);
    try testing.expectEqualStrings("updated", rec.?.values[val_idx].scalar.text);

    const entries = try drainOutcomes(&(ctx.test_context.send_queue orelse return error.TestExpectedValue));
    defer {
        for (entries) |e| e.deinit();
        allocator.free(entries);
    }
    try testing.expectEqual(@as(usize, 1), entries.len);
    try testing.expectEqual(conn_id, entries[0].conn_id);
    try testing.expect(std.mem.indexOf(u8, entries[0].data, &typeMarker(.write_error)) == null);
    try testing.expect(std.mem.indexOf(u8, entries[0].data, &typeMarker(.write_committed)) != null);
}

test "StorageEngine: conditional update on a missing row returns PreconditionFailed" {
    const allocator = std.heap.smp_allocator;
    var fields_arr = [_]sth.Field{schema_helpers.makeField("val", .text)};
    const table = schema_helpers.makeTable("items", &fields_arr);
    var ctx: sth.EngineTestContext = undefined;
    try sth.setupEngine(&ctx, allocator, "precondition-missing", table);
    defer ctx.deinit();

    const table_meta = try ctx.tableMetadata("items");
    const val_idx = table_meta.fieldIndex("val") orelse return error.TestExpectedValue;
    const ns: i64 = 1;
    const id: typed_doc_id.DocId = 42;

    var precondition = try makeGuardPredicate(allocator, val_idx, .text, try tth.valTextOwned(allocator, "original"));
    defer precondition.deinit(allocator);

    const update = [_]sth.ColumnValue{.{ .index = val_idx, .value = .{ .scalar = .{ .text = "updated" } } }};
    const conn_id: u64 = 7003;
    const msg_id: u64 = 9;
    try sth.enqueueUpdateConditional(&ctx.engine, table_meta.index, id, ns, &update, null, precondition, .{ .conn_id = conn_id, .loop_id = 0, .msg_id = msg_id });
    try ctx.engine.flushPendingWrites();

    const rec = try sth.readDoc(allocator, &ctx.engine, table_meta.index, id, ns);
    defer if (rec) |r| r.deinit(allocator);
    try testing.expect(rec == null);

    const entries = try drainOutcomes(&(ctx.test_context.send_queue orelse return error.TestExpectedValue));
    defer {
        for (entries) |e| e.deinit();
        allocator.free(entries);
    }
    try testing.expectEqual(@as(usize, 1), entries.len);
    try testing.expect(std.mem.indexOf(u8, entries[0].data, "PRECONDITION_FAILED") != null);
}

test "StorageEngine: auth rejection is classified before a failed precondition" {
    const allocator = std.heap.smp_allocator;
    var fields_arr = [_]sth.Field{
        schema_helpers.makeField("author_id", .doc_id),
        schema_helpers.makeField("val", .text),
    };
    const table = schema_helpers.makeTable("items", &fields_arr);
    var ctx: sth.EngineTestContext = undefined;
    try sth.setupEngine(&ctx, allocator, "precondition-auth-first", table);
    defer ctx.deinit();

    const table_meta = try ctx.tableMetadata("items");
    const author_idx = table_meta.fieldIndex("author_id") orelse return error.TestExpectedValue;
    const val_idx = table_meta.fieldIndex("val") orelse return error.TestExpectedValue;
    const ns: i64 = 1;
    const id: typed_doc_id.DocId = 1;
    const author_a: typed_doc_id.DocId = 100;
    const author_b: typed_doc_id.DocId = 200;

    const seed = [_]sth.ColumnValue{
        .{ .index = author_idx, .value = .{ .scalar = .{ .doc_id = author_a } } },
        .{ .index = val_idx, .value = .{ .scalar = .{ .text = "original" } } },
    };
    try sth.enqueueUpsert(&ctx.engine, table_meta.index, id, ns, author_a, &seed, null, null);
    try ctx.engine.flushPendingWrites();

    var guard = try makeGuardPredicate(allocator, author_idx, .doc_id, .{ .scalar = .{ .doc_id = author_b } });
    defer guard.deinit(allocator);
    var precondition = try makeGuardPredicate(allocator, val_idx, .text, try tth.valTextOwned(allocator, "different"));
    defer precondition.deinit(allocator);

    const update = [_]sth.ColumnValue{.{ .index = val_idx, .value = .{ .scalar = .{ .text = "updated" } } }};
    const conn_id: u64 = 7004;
    const msg_id: u64 = 10;
    try sth.enqueueUpdateConditional(&ctx.engine, table_meta.index, id, ns, &update, guard, precondition, .{ .conn_id = conn_id, .loop_id = 0, .msg_id = msg_id });
    try ctx.engine.flushPendingWrites();

    const entries = try drainOutcomes(&(ctx.test_context.send_queue orelse return error.TestExpectedValue));
    defer {
        for (entries) |e| e.deinit();
        allocator.free(entries);
    }
    try testing.expectEqual(@as(usize, 1), entries.len);
    try testing.expect(std.mem.indexOf(u8, entries[0].data, "PERMISSION_DENIED") != null);
    try testing.expect(std.mem.indexOf(u8, entries[0].data, "PRECONDITION_FAILED") == null);
}

test "StorageEngine: atomic increment applies and enforces min/max" {
    const allocator = std.heap.smp_allocator;
    var balance_field = schema_helpers.makeField("balance", .integer);
    balance_field.constraints = .{ .minimum = .{ .integer = 0 }, .maximum = .{ .integer = 100 } };
    var fields_arr = [_]sth.Field{balance_field};
    const table = schema_helpers.makeTable("accounts", &fields_arr);
    var ctx: sth.EngineTestContext = undefined;
    try sth.setupEngine(&ctx, allocator, "increment-bounds", table);
    defer ctx.deinit();

    const table_meta = try ctx.tableMetadata("accounts");
    const balance_idx = table_meta.fieldIndex("balance") orelse return error.TestExpectedValue;
    const ns: i64 = 1;
    const id: typed_doc_id.DocId = 1;

    const seed = [_]sth.ColumnValue{.{ .index = balance_idx, .value = .{ .scalar = .{ .integer = 10 } } }};
    try sth.enqueueUpsert(&ctx.engine, table_meta.index, id, ns, 1, &seed, null, null);
    try ctx.engine.flushPendingWrites();

    try sth.enqueueIncrement(&ctx.engine, table_meta.index, id, ns, balance_idx, -3, null, .{ .conn_id = 7101, .loop_id = 0, .msg_id = 11 });
    try ctx.engine.flushPendingWrites();
    {
        const rec = try sth.readDoc(allocator, &ctx.engine, table_meta.index, id, ns);
        defer if (rec) |r| r.deinit(allocator);
        try testing.expectEqual(@as(i64, 7), rec.?.values[balance_idx].scalar.integer);
    }

    try sth.enqueueIncrement(&ctx.engine, table_meta.index, id, ns, balance_idx, 100, null, .{ .conn_id = 7102, .loop_id = 0, .msg_id = 12 });
    try ctx.engine.flushPendingWrites();
    {
        const rec = try sth.readDoc(allocator, &ctx.engine, table_meta.index, id, ns);
        defer if (rec) |r| r.deinit(allocator);
        try testing.expectEqual(@as(i64, 7), rec.?.values[balance_idx].scalar.integer);
    }

    try sth.enqueueIncrement(&ctx.engine, table_meta.index, id, ns, balance_idx, -100, null, .{ .conn_id = 7103, .loop_id = 0, .msg_id = 13 });
    try ctx.engine.flushPendingWrites();
    {
        const rec = try sth.readDoc(allocator, &ctx.engine, table_meta.index, id, ns);
        defer if (rec) |r| r.deinit(allocator);
        try testing.expectEqual(@as(i64, 7), rec.?.values[balance_idx].scalar.integer);
    }

    try sth.enqueueIncrement(&ctx.engine, table_meta.index, id, ns, balance_idx, -7, null, .{ .conn_id = 7104, .loop_id = 0, .msg_id = 14 });
    try ctx.engine.flushPendingWrites();
    {
        const rec = try sth.readDoc(allocator, &ctx.engine, table_meta.index, id, ns);
        defer if (rec) |r| r.deinit(allocator);
        try testing.expectEqual(@as(i64, 0), rec.?.values[balance_idx].scalar.integer);
    }

    const entries = try drainOutcomes(&(ctx.test_context.send_queue orelse return error.TestExpectedValue));
    defer {
        for (entries) |e| e.deinit();
        allocator.free(entries);
    }
    try testing.expectEqual(@as(usize, 4), entries.len);
    for (entries) |e| {
        if (e.conn_id == 7101 or e.conn_id == 7104) {
            try testing.expect(std.mem.indexOf(u8, e.data, &typeMarker(.write_error)) == null);
        } else {
            try testing.expect(std.mem.indexOf(u8, e.data, "PRECONDITION_FAILED") != null);
        }
    }
}

test "StorageEngine: increment combines with a precondition atomically" {
    const allocator = std.heap.smp_allocator;
    var fields_arr = [_]sth.Field{schema_helpers.makeField("balance", .integer)};
    const table = schema_helpers.makeTable("accounts", &fields_arr);
    var ctx: sth.EngineTestContext = undefined;
    try sth.setupEngine(&ctx, allocator, "increment-precondition", table);
    defer ctx.deinit();

    const table_meta = try ctx.tableMetadata("accounts");
    const balance_idx = table_meta.fieldIndex("balance") orelse return error.TestExpectedValue;
    const ns: i64 = 1;
    const id: typed_doc_id.DocId = 1;

    const seed = [_]sth.ColumnValue{.{ .index = balance_idx, .value = .{ .scalar = .{ .integer = 10 } } }};
    try sth.enqueueUpsert(&ctx.engine, table_meta.index, id, ns, 1, &seed, null, null);
    try ctx.engine.flushPendingWrites();

    var sufficient = try makeOpPredicate(allocator, balance_idx, .integer, .gte, .{ .scalar = .{ .integer = 5 } });
    defer sufficient.deinit(allocator);
    try sth.enqueueIncrement(&ctx.engine, table_meta.index, id, ns, balance_idx, -5, sufficient, .{ .conn_id = 7201, .loop_id = 0, .msg_id = 21 });
    try ctx.engine.flushPendingWrites();
    {
        const rec = try sth.readDoc(allocator, &ctx.engine, table_meta.index, id, ns);
        defer if (rec) |r| r.deinit(allocator);
        try testing.expectEqual(@as(i64, 5), rec.?.values[balance_idx].scalar.integer);
    }

    var insufficient = try makeOpPredicate(allocator, balance_idx, .integer, .gte, .{ .scalar = .{ .integer = 6 } });
    defer insufficient.deinit(allocator);
    try sth.enqueueIncrement(&ctx.engine, table_meta.index, id, ns, balance_idx, -6, insufficient, .{ .conn_id = 7202, .loop_id = 0, .msg_id = 22 });
    try ctx.engine.flushPendingWrites();
    {
        const rec = try sth.readDoc(allocator, &ctx.engine, table_meta.index, id, ns);
        defer if (rec) |r| r.deinit(allocator);
        try testing.expectEqual(@as(i64, 5), rec.?.values[balance_idx].scalar.integer);
    }

    const entries = try drainOutcomes(&(ctx.test_context.send_queue orelse return error.TestExpectedValue));
    defer {
        for (entries) |e| e.deinit();
        allocator.free(entries);
    }
    try testing.expectEqual(@as(usize, 2), entries.len);
    for (entries) |e| {
        if (e.conn_id == 7201) {
            try testing.expect(std.mem.indexOf(u8, e.data, &typeMarker(.write_error)) == null);
        } else {
            try testing.expect(std.mem.indexOf(u8, e.data, "PRECONDITION_FAILED") != null);
        }
    }
}

test "StorageEngine: increment rejects NULL and overflowing results" {
    const allocator = std.heap.smp_allocator;
    var fields_arr = [_]sth.Field{schema_helpers.makeField("balance", .integer)};
    const table = schema_helpers.makeTable("accounts", &fields_arr);
    var ctx: sth.EngineTestContext = undefined;
    try sth.setupEngine(&ctx, allocator, "increment-edge", table);
    defer ctx.deinit();

    const table_meta = try ctx.tableMetadata("accounts");
    const balance_idx = table_meta.fieldIndex("balance") orelse return error.TestExpectedValue;
    const ns: i64 = 1;

    // Missing field (NULL) cannot be incremented.
    const empty_seed = [_]sth.ColumnValue{};
    try sth.enqueueUpsert(&ctx.engine, table_meta.index, 1, ns, 1, &empty_seed, null, null);
    // i64 max + 1 overflows.
    const max_seed = [_]sth.ColumnValue{.{ .index = balance_idx, .value = .{ .scalar = .{ .integer = std.math.maxInt(i64) } } }};
    try sth.enqueueUpsert(&ctx.engine, table_meta.index, 2, ns, 1, &max_seed, null, null);
    // i64 min - 1 overflows.
    const min_seed = [_]sth.ColumnValue{.{ .index = balance_idx, .value = .{ .scalar = .{ .integer = std.math.minInt(i64) } } }};
    try sth.enqueueUpsert(&ctx.engine, table_meta.index, 3, ns, 1, &min_seed, null, null);
    try ctx.engine.flushPendingWrites();

    try sth.enqueueIncrement(&ctx.engine, table_meta.index, 1, ns, balance_idx, 1, null, .{ .conn_id = 7301, .loop_id = 0, .msg_id = 31 });
    try sth.enqueueIncrement(&ctx.engine, table_meta.index, 2, ns, balance_idx, 1, null, .{ .conn_id = 7302, .loop_id = 0, .msg_id = 32 });
    try sth.enqueueIncrement(&ctx.engine, table_meta.index, 3, ns, balance_idx, -1, null, .{ .conn_id = 7303, .loop_id = 0, .msg_id = 33 });
    try ctx.engine.flushPendingWrites();

    const entries = try drainOutcomes(&(ctx.test_context.send_queue orelse return error.TestExpectedValue));
    defer {
        for (entries) |e| e.deinit();
        allocator.free(entries);
    }
    try testing.expectEqual(@as(usize, 3), entries.len);
    for (entries) |e| {
        try testing.expect(std.mem.indexOf(u8, e.data, "PRECONDITION_FAILED") != null);
    }

    const rec1 = try sth.readDoc(allocator, &ctx.engine, table_meta.index, 1, ns);
    defer if (rec1) |r| r.deinit(allocator);
    try testing.expect(rec1.?.values[balance_idx] == .nil);

    const rec2 = try sth.readDoc(allocator, &ctx.engine, table_meta.index, 2, ns);
    defer if (rec2) |r| r.deinit(allocator);
    try testing.expectEqual(std.math.maxInt(i64), rec2.?.values[balance_idx].scalar.integer);

    const rec3 = try sth.readDoc(allocator, &ctx.engine, table_meta.index, 3, ns);
    defer if (rec3) |r| r.deinit(allocator);
    try testing.expectEqual(std.math.minInt(i64), rec3.?.values[balance_idx].scalar.integer);
}

fn drainOutcomes(sq: *send_queue_mod.SendQueue) ![]SendQueueEntry {
    var entries = std.ArrayList(SendQueueEntry).empty;
    errdefer {
        for (entries.items) |entry| entry.deinit();
        entries.deinit(std.heap.smp_allocator);
    }
    while (sq.popFrom(0)) |entry| {
        errdefer entry.deinit();
        try entries.append(std.heap.smp_allocator, entry);
    }
    return try entries.toOwnedSlice(std.heap.smp_allocator);
}

fn expectSingleWriteError(ctx: *sth.EngineTestContext, code: []const u8) !void {
    const allocator = std.heap.smp_allocator;
    const entries = try drainOutcomes(&(ctx.test_context.send_queue orelse return error.TestExpectedValue));
    defer {
        for (entries) |entry| entry.deinit();
        allocator.free(entries);
    }
    try testing.expectEqual(@as(usize, 1), entries.len);
    try testing.expect(std.mem.indexOf(u8, entries[0].data, &typeMarker(.write_error)) != null);
    try testing.expect(std.mem.indexOf(u8, entries[0].data, code) != null);
}

fn makeOpPredicate(
    allocator: std.mem.Allocator,
    field_index: usize,
    field_type: sth.FieldType,
    op: query_ast.Operator,
    value: typed.Value,
) !query_ast.FilterPredicate {
    const conditions = try allocator.alloc(query_ast.Condition, 1);
    conditions[0] = .{
        .field_index = field_index,
        .op = op,
        .value = value,
        .field_type = field_type,
        .items_type = null,
    };
    return .{ .conditions = conditions };
}

fn makeGuardPredicate(allocator: std.mem.Allocator, field_index: usize, field_type: sth.FieldType, value: typed.Value) !query_ast.FilterPredicate {
    return makeOpPredicate(allocator, field_index, field_type, .eq, value);
}

test "StorageEngine: upsert with rejecting guard returns PermissionDenied" {
    const allocator = std.heap.smp_allocator;
    var fields_arr = [_]sth.Field{
        schema_helpers.makeField("author_id", .doc_id),
        schema_helpers.makeField("val", .text),
    };
    const table = schema_helpers.makeTable("items", &fields_arr);
    var ctx: sth.EngineTestContext = undefined;
    try sth.setupEngine(&ctx, allocator, "guard-upsert-reject", table);
    defer ctx.deinit();

    const table_meta = try ctx.tableMetadata("items");
    const author_field_idx = table_meta.fieldIndex("author_id") orelse return error.TestExpectedValue;
    const val_field_idx = table_meta.fieldIndex("val") orelse return error.TestExpectedValue;
    const doc_id: typed_doc_id.DocId = 42;
    const namespace_id: i64 = 1;
    const author_a: typed_doc_id.DocId = 100;
    const author_b: typed_doc_id.DocId = 200;

    const columns = [_]sth.ColumnValue{
        .{ .index = author_field_idx, .value = .{ .scalar = .{ .doc_id = author_a } } },
        .{ .index = val_field_idx, .value = .{ .scalar = .{ .text = "original" } } },
    };
    try sth.enqueueUpsert(&ctx.engine, table_meta.index, doc_id, namespace_id, author_a, &columns, null, null);
    try ctx.engine.flushPendingWrites();

    var guard = try makeGuardPredicate(allocator, author_field_idx, .doc_id, .{ .scalar = .{ .doc_id = author_b } });
    defer guard.deinit(allocator);

    const update_columns = [_]sth.ColumnValue{.{ .index = val_field_idx, .value = .{ .scalar = .{ .text = "updated" } } }};
    const conn_id: u64 = 999;
    const msg_id: u64 = 1;
    try sth.enqueueUpsert(&ctx.engine, table_meta.index, doc_id, namespace_id, author_a, &update_columns, guard, .{ .conn_id = conn_id, .loop_id = 0, .msg_id = msg_id });
    try ctx.engine.flushPendingWrites();

    const entries = try drainOutcomes(&(ctx.test_context.send_queue orelse return error.TestExpectedValue));
    defer {
        for (entries) |e| e.deinit();
        allocator.free(entries);
    }

    try testing.expectEqual(@as(usize, 1), entries.len);
    try testing.expectEqual(conn_id, entries[0].conn_id);
    try testing.expect(std.mem.indexOf(u8, entries[0].data, &typeMarker(.write_error)) != null);
    try testing.expect(std.mem.indexOf(u8, entries[0].data, "PERMISSION_DENIED") != null);
}

test "StorageEngine: mixed flush batch commits passing op and rejects guarded op independently" {
    const allocator = std.heap.smp_allocator;
    var fields_arr = [_]sth.Field{
        schema_helpers.makeField("author_id", .doc_id),
        schema_helpers.makeField("val", .text),
    };
    const table = schema_helpers.makeTable("items", &fields_arr);
    var ctx: sth.EngineTestContext = undefined;
    try sth.setupEngine(&ctx, allocator, "guard-mixed-batch", table);
    defer ctx.deinit();

    const table_meta = try ctx.tableMetadata("items");
    const author_field_idx = table_meta.fieldIndex("author_id") orelse return error.TestExpectedValue;
    const val_field_idx = table_meta.fieldIndex("val") orelse return error.TestExpectedValue;
    const namespace_id: i64 = 1;
    const doc_ok: typed_doc_id.DocId = 1;
    const doc_reject: typed_doc_id.DocId = 2;
    const author_a: typed_doc_id.DocId = 100;
    const author_b: typed_doc_id.DocId = 200;

    // Pre-create both documents owned by author_a.
    const seed_ok = [_]sth.ColumnValue{
        .{ .index = author_field_idx, .value = .{ .scalar = .{ .doc_id = author_a } } },
        .{ .index = val_field_idx, .value = .{ .scalar = .{ .text = "original" } } },
    };
    try sth.enqueueUpsert(&ctx.engine, table_meta.index, doc_ok, namespace_id, author_a, &seed_ok, null, null);
    const seed_reject = [_]sth.ColumnValue{
        .{ .index = author_field_idx, .value = .{ .scalar = .{ .doc_id = author_a } } },
        .{ .index = val_field_idx, .value = .{ .scalar = .{ .text = "original" } } },
    };
    try sth.enqueueUpsert(&ctx.engine, table_meta.index, doc_reject, namespace_id, author_a, &seed_reject, null, null);
    try ctx.engine.flushPendingWrites();
    for ((ctx.test_context.change_queue orelse return error.TestExpectedValue).shards) |*shard| {
        while (shard.popTimed(0)) |job| {
            var owned = job;
            owned.deinit(ctx.engine.allocator);
        }
    }

    var guard = try makeGuardPredicate(allocator, author_field_idx, .doc_id, .{ .scalar = .{ .doc_id = author_b } });
    defer guard.deinit(allocator);

    // Enqueue two tracked writes, then flush once so they share a batch:
    // op #1 has no guard (must commit), op #2 has a rejecting guard (must fail).
    const conn_ok: u64 = 1001;
    const ok_columns = [_]sth.ColumnValue{.{ .index = val_field_idx, .value = .{ .scalar = .{ .text = "updated" } } }};
    try sth.enqueueUpsert(&ctx.engine, table_meta.index, doc_ok, namespace_id, author_a, &ok_columns, null, .{ .conn_id = conn_ok, .loop_id = 0, .msg_id = 1 });

    const conn_reject: u64 = 1002;
    const reject_columns = [_]sth.ColumnValue{.{ .index = val_field_idx, .value = .{ .scalar = .{ .text = "updated" } } }};
    try sth.enqueueUpsert(&ctx.engine, table_meta.index, doc_reject, namespace_id, author_a, &reject_columns, guard, .{ .conn_id = conn_reject, .loop_id = 0, .msg_id = 2 });
    try ctx.engine.flushPendingWrites();

    const entries = try drainOutcomes(&(ctx.test_context.send_queue orelse return error.TestExpectedValue));
    defer {
        for (entries) |e| e.deinit();
        allocator.free(entries);
    }

    try testing.expectEqual(@as(usize, 2), entries.len);
    for (entries) |e| {
        var reader: std.Io.Reader = .fixed(e.data);
        const outcome = try msgpack.decode(allocator, &reader);
        defer outcome.free(allocator);
        const id = (switch (outcome) {
            .arr => |a| a[1],
            else => return error.MissingId,
        });
        if (e.conn_id == conn_reject) {
            try testing.expect(std.mem.indexOf(u8, e.data, &typeMarker(.write_error)) != null);
            try testing.expect(std.mem.indexOf(u8, e.data, "PERMISSION_DENIED") != null);
            try testing.expectEqual(@as(u64, 2), id.uint);
        } else {
            try testing.expectEqual(conn_ok, e.conn_id);
            try testing.expect(std.mem.indexOf(u8, e.data, &typeMarker(.write_committed)) != null);
            try testing.expectEqual(@as(u64, 1), id.uint);
        }
    }

    // The passing op committed; the rejected op left its row untouched.
    const rec_ok = try sth.readDoc(allocator, &ctx.engine, table_meta.index, doc_ok, namespace_id);
    defer if (rec_ok) |r| r.deinit(allocator);
    try testing.expect(rec_ok != null);
    try testing.expectEqualStrings("updated", rec_ok.?.values[val_field_idx].scalar.text);

    const rec_reject = try sth.readDoc(allocator, &ctx.engine, table_meta.index, doc_reject, namespace_id);
    defer if (rec_reject) |r| r.deinit(allocator);
    try testing.expect(rec_reject != null);
    try testing.expectEqualStrings("original", rec_reject.?.values[val_field_idx].scalar.text);

    var change_count: usize = 0;
    for ((ctx.test_context.change_queue orelse return error.TestExpectedValue).shards) |*shard| {
        while (shard.popTimed(0)) |job| {
            var owned = job;
            defer owned.deinit(ctx.engine.allocator);
            for (owned.changes) |change| {
                change_count += 1;
                try testing.expectEqual(doc_ok, change.doc_id);
                try testing.expect(change.old_record != null);
                try testing.expect(change.new_record != null);
            }
        }
    }
    try testing.expectEqual(@as(usize, 1), change_count);
}

// static fixture slices must outlive buildRuntimeTable's clone.
const unique_slug_fields = [_]sth.Field{schema_helpers.makeField("slug", .text)};
const unique_slug_constraints = [_]schema_types.UniqueConstraint{.{ .field_indexes = &.{0} }};

fn uniqueSlugTable() sth.Table {
    var table = schema_helpers.makeTable("projects", &unique_slug_fields);
    table.unique_constraints = &unique_slug_constraints;
    return table;
}

fn drainChangeCount(ctx: *sth.EngineTestContext) usize {
    var change_count: usize = 0;
    for ((ctx.test_context.change_queue orelse @panic("change queue missing")).shards) |*shard| {
        while (shard.popTimed(0)) |job| {
            var owned = job;
            defer owned.deinit(ctx.engine.allocator);
            change_count += owned.changes.len;
        }
    }
    return change_count;
}

fn expectDocPresence(ctx: *sth.EngineTestContext, table_index: usize, id: typed_doc_id.DocId, namespace_id: i64, expected: bool) !void {
    const record = try sth.readDoc(ctx.allocator, &ctx.engine, table_index, id, namespace_id);
    defer if (record) |r| r.deinit(ctx.allocator);
    try testing.expectEqual(expected, record != null);
}

/// Assert one outcome per connection; `failed_conn` carries `failed_code`, every other is committed.
fn expectFlushOutcomes(ctx: *sth.EngineTestContext, expected_count: usize, failed_conn: u64, failed_code: []const u8) !void {
    const entries = try drainOutcomes(&(ctx.test_context.send_queue orelse return error.TestExpectedValue));
    defer {
        for (entries) |e| e.deinit();
        std.heap.smp_allocator.free(entries);
    }
    try testing.expectEqual(expected_count, entries.len);
    for (entries) |e| {
        const is_error = std.mem.indexOf(u8, e.data, &typeMarker(.write_error)) != null;
        try testing.expectEqual(e.conn_id == failed_conn, is_error);
        if (is_error) try testing.expect(std.mem.indexOf(u8, e.data, failed_code) != null);
    }
}

test "StorageEngine: unique violation in a flush fails only its own write" {
    const allocator = std.heap.smp_allocator;
    var ctx: sth.EngineTestContext = undefined;
    try ctx.init(allocator, "unique-flush-isolation", uniqueSlugTable());
    defer ctx.deinit();

    const table_meta = try ctx.tableMetadata("projects");
    const slug_idx = table_meta.fieldIndex("slug") orelse return error.TestExpectedValue;
    const ns: i64 = 1;

    const slug_seed = [_]sth.ColumnValue{.{ .index = slug_idx, .value = tth.valText("seed") }};
    try sth.flushUpsertsNow(&ctx.engine, ns, &.{
        .{ .table_index = table_meta.index, .id = 99, .columns = &slug_seed },
    });
    _ = drainChangeCount(&ctx);

    const slug_a = [_]sth.ColumnValue{.{ .index = slug_idx, .value = tth.valText("a") }};
    const slug_b = [_]sth.ColumnValue{.{ .index = slug_idx, .value = tth.valText("b") }};
    try sth.flushUpsertsNow(&ctx.engine, ns, &.{
        .{ .table_index = table_meta.index, .id = 1, .conn_id = 1001, .columns = &slug_a },
        .{ .table_index = table_meta.index, .id = 2, .conn_id = 1002, .columns = &slug_a },
        .{ .table_index = table_meta.index, .id = 3, .conn_id = 1003, .columns = &slug_b },
    });

    try expectFlushOutcomes(&ctx, 3, 1002, "UNIQUE_CONSTRAINT_VIOLATED");
    try expectDocPresence(&ctx, table_meta.index, 1, ns, true);
    try expectDocPresence(&ctx, table_meta.index, 2, ns, false);
    try expectDocPresence(&ctx, table_meta.index, 3, ns, true);
    try testing.expectEqual(@as(usize, 2), drainChangeCount(&ctx));
}

test "StorageEngine: orphan reference in a flush fails only its own write" {
    const allocator = std.heap.smp_allocator;
    const schema_json =
        \\{"version":"1.0.0","store":{
        \\  "parents":{"fields":{}},
        \\  "children":{"fields":{"parent_id":{"type":"string","references":"parents"}}}
        \\}}
    ;
    var ctx: sth.EngineTestContext = undefined;
    try ctx.initFromJsonWithPerformance(allocator, "fk-flush-isolation", schema_json, .{}, .{ .in_memory = true, .reader_pool_size = 1 });
    defer ctx.deinit();

    const parents = try ctx.tableMetadata("parents");
    const children = try ctx.tableMetadata("children");
    const parent_idx = children.fieldIndex("parent_id") orelse return error.TestExpectedValue;
    const ns: i64 = 1;

    try sth.flushUpsertsNow(&ctx.engine, ns, &.{
        .{ .table_index = parents.index, .id = 1, .columns = &.{} },
    });
    _ = drainChangeCount(&ctx);

    // Parent 2, a child of the missing parent 999, then a child of parent 2.
    const orphan = [_]sth.ColumnValue{.{ .index = parent_idx, .value = fkDocId(999) }};
    const child = [_]sth.ColumnValue{.{ .index = parent_idx, .value = fkDocId(2) }};
    try sth.flushUpsertsNow(&ctx.engine, ns, &.{
        .{ .table_index = parents.index, .id = 2, .conn_id = 2001, .columns = &.{} },
        .{ .table_index = children.index, .id = 10, .conn_id = 2002, .columns = &orphan },
        .{ .table_index = children.index, .id = 11, .conn_id = 2003, .columns = &child },
    });

    try expectFlushOutcomes(&ctx, 3, 2002, "SCHEMA_VALIDATION_FAILED");
    try expectDocPresence(&ctx, parents.index, 2, ns, true);
    try expectDocPresence(&ctx, children.index, 10, ns, false);
    try expectDocPresence(&ctx, children.index, 11, ns, true);
    try testing.expectEqual(@as(usize, 2), drainChangeCount(&ctx));
}

test "StorageEngine: a reference to a parent in another namespace fails like a missing parent" {
    const allocator = std.heap.smp_allocator;
    const schema_json =
        \\{"version":"1.0.0","store":{
        \\  "parents":{"fields":{}},
        \\  "labels":{"namespaced":false,"fields":{}},
        \\  "children":{"fields":{
        \\    "parent_id":{"type":"string","references":"parents"},
        \\    "label_id":{"type":"string","references":"labels"}
        \\  }}
        \\}}
    ;
    var ctx: sth.EngineTestContext = undefined;
    try ctx.initFromJsonWithPerformance(allocator, "fk-namespace-isolation", schema_json, .{}, .{ .in_memory = true, .reader_pool_size = 1 });
    defer ctx.deinit();

    const parents = try ctx.tableMetadata("parents");
    const labels = try ctx.tableMetadata("labels");
    const children = try ctx.tableMetadata("children");
    const parent_idx = children.fieldIndex("parent_id") orelse return error.TestExpectedValue;
    const label_idx = children.fieldIndex("label_id") orelse return error.TestExpectedValue;

    try sth.flushUpsertsNow(&ctx.engine, 1, &.{.{ .table_index = parents.index, .id = 1, .columns = &.{} }});
    try sth.flushUpsertsNow(&ctx.engine, 2, &.{
        .{ .table_index = parents.index, .id = 2, .columns = &.{} },
        .{ .table_index = labels.index, .id = 5, .columns = &.{} },
    });
    _ = drainChangeCount(&ctx);

    // From namespace 2: parent 1 lives in namespace 1, label 5 is global, parent 2 is local.
    const foreign_parent = [_]sth.ColumnValue{.{ .index = parent_idx, .value = fkDocId(1) }};
    const global_label = [_]sth.ColumnValue{.{ .index = label_idx, .value = fkDocId(5) }};
    const local_parent = [_]sth.ColumnValue{.{ .index = parent_idx, .value = fkDocId(2) }};
    try sth.flushUpsertsNow(&ctx.engine, 2, &.{
        .{ .table_index = children.index, .id = 10, .conn_id = 3001, .columns = &foreign_parent },
        .{ .table_index = children.index, .id = 11, .conn_id = 3002, .columns = &global_label },
        .{ .table_index = children.index, .id = 12, .conn_id = 3003, .columns = &local_parent },
    });
    try expectFlushOutcomes(&ctx, 3, 3001, "SCHEMA_VALIDATION_FAILED");
    try expectDocPresence(&ctx, children.index, 10, 2, false);
    try expectDocPresence(&ctx, children.index, 11, 2, true);
    try expectDocPresence(&ctx, children.index, 12, 2, true);
    _ = drainChangeCount(&ctx);

    // The update path is checked too: repointing child 12 at parent 1 fails.
    try sth.flushUpsertsNow(&ctx.engine, 2, &.{
        .{ .table_index = children.index, .id = 12, .conn_id = 3004, .columns = &foreign_parent },
    });
    try expectFlushOutcomes(&ctx, 1, 3004, "SCHEMA_VALIDATION_FAILED");
    const child = try sth.readDoc(allocator, &ctx.engine, children.index, 12, 2);
    defer if (child) |r| r.deinit(allocator);
    try testing.expectEqual(@as(u128, 2), child.?.values[parent_idx].scalar.doc_id);
}

test "StorageEngine: reference namespace failures do not preempt update outcomes" {
    const allocator = std.heap.smp_allocator;
    const schema_json =
        \\{"version":"1.0.0","store":{
        \\  "parents":{"fields":{}},
        \\  "children":{"fields":{
        \\    "parent_id":{"type":"string","references":"parents"},
        \\    "val":{"type":"string"}
        \\  }}
        \\}}
    ;
    var ctx: sth.EngineTestContext = undefined;
    try ctx.initFromJsonWithPerformance(allocator, "fk-namespace-update-order", schema_json, .{}, .{ .in_memory = true, .reader_pool_size = 1 });
    defer ctx.deinit();

    const parents = try ctx.tableMetadata("parents");
    const children = try ctx.tableMetadata("children");
    const parent_idx = children.fieldIndex("parent_id") orelse return error.TestExpectedValue;
    const val_idx = children.fieldIndex("val") orelse return error.TestExpectedValue;
    const ns: i64 = 1;
    const child_id: typed_doc_id.DocId = 10;

    const seed = [_]sth.ColumnValue{
        .{ .index = parent_idx, .value = fkDocId(1) },
        .{ .index = val_idx, .value = .{ .scalar = .{ .text = "original" } } },
    };
    try sth.flushUpsertsNow(&ctx.engine, ns, &.{
        .{ .table_index = parents.index, .id = 1, .columns = &.{} },
        .{ .table_index = children.index, .id = child_id, .columns = &seed },
    });
    try sth.flushUpsertsNow(&ctx.engine, 2, &.{.{ .table_index = parents.index, .id = 2, .columns = &.{} }});
    _ = drainChangeCount(&ctx);

    const update = [_]sth.ColumnValue{
        .{ .index = parent_idx, .value = fkDocId(2) },
        .{ .index = val_idx, .value = .{ .scalar = .{ .text = "updated" } } },
    };

    // Row-existence outcome: the row is missing, so PRECONDITION_FAILED wins.
    var precondition = try makeGuardPredicate(allocator, val_idx, .text, try tth.valTextOwned(allocator, "original"));
    defer precondition.deinit(allocator);
    try sth.enqueueUpdateConditional(&ctx.engine, children.index, 99, ns, &update, null, precondition, .{ .conn_id = 4001, .loop_id = 0, .msg_id = 1 });
    try ctx.engine.flushPendingWrites();
    try expectSingleWriteError(&ctx, "PRECONDITION_FAILED");

    // Auth/guard outcome: the failing guard wins over the bad reference.
    var guard = try makeGuardPredicate(allocator, val_idx, .text, try tth.valTextOwned(allocator, "different"));
    defer guard.deinit(allocator);
    try sth.enqueueUpdateConditional(&ctx.engine, children.index, child_id, ns, &update, guard, null, .{ .conn_id = 4002, .loop_id = 0, .msg_id = 2 });
    try ctx.engine.flushPendingWrites();
    try expectSingleWriteError(&ctx, "PERMISSION_DENIED");

    // Client-precondition outcome: the false precondition wins too.
    var failed_precondition = try makeGuardPredicate(allocator, val_idx, .text, try tth.valTextOwned(allocator, "different"));
    defer failed_precondition.deinit(allocator);
    try sth.enqueueUpdateConditional(&ctx.engine, children.index, child_id, ns, &update, null, failed_precondition, .{ .conn_id = 4003, .loop_id = 0, .msg_id = 3 });
    try ctx.engine.flushPendingWrites();
    try expectSingleWriteError(&ctx, "PRECONDITION_FAILED");

    // With every earlier outcome passing, the namespace constraint still fails.
    var passing_guard = try makeGuardPredicate(allocator, val_idx, .text, try tth.valTextOwned(allocator, "original"));
    defer passing_guard.deinit(allocator);
    try sth.enqueueUpdateConditional(&ctx.engine, children.index, child_id, ns, &update, passing_guard, null, .{ .conn_id = 4004, .loop_id = 0, .msg_id = 4 });
    try ctx.engine.flushPendingWrites();
    try expectSingleWriteError(&ctx, "SCHEMA_VALIDATION_FAILED");

    const record = try sth.readDoc(allocator, &ctx.engine, children.index, child_id, ns);
    defer if (record) |r| r.deinit(allocator);
    try testing.expectEqual(@as(u128, 1), record.?.values[parent_idx].scalar.doc_id);
    try testing.expectEqualStrings("original", record.?.values[val_idx].scalar.text);
}

fn makeSlugUpsertOp(allocator: std.mem.Allocator, table: *const sth.TableMetadata, id: typed_doc_id.DocId, slug: []const u8) !storage_mod.WriteOp {
    const columns = try allocator.alloc(sth.ColumnValue, 1);
    errdefer allocator.free(columns);
    columns[0] = .{
        .index = table.fieldIndex("slug") orelse return error.TestExpectedValue,
        .value = try tth.valText(slug).clone(allocator),
    };
    return .{ .upsert = .{
        .table_index = table.index,
        .id = id,
        .namespace_id = 1,
        .owner_doc_id = typed_doc_id.zero,
        .columns = columns,
        .timestamp = std.Io.Clock.real.now(std.testing.io).toMicroseconds(),
    } };
}

test "StorageEngine: unique violation in an explicit batch rolls back the batch and reports batchIndex" {
    const allocator = std.heap.smp_allocator;
    var ctx: sth.EngineTestContext = undefined;
    try ctx.initWithOptions(allocator, "unique-explicit-batch", &.{uniqueSlugTable()}, .{ .in_memory = true, .reader_pool_size = 1 });
    defer ctx.deinit();

    const table_meta = try ctx.tableMetadata("projects");
    const write_allocator = ctx.engine.allocator;
    const entries = try write_allocator.alloc(storage_mod.WriteOp, 2);
    var initialized: usize = 0;
    var enqueued = false;
    errdefer if (!enqueued) {
        for (entries[0..initialized]) |entry| entry.deinit(write_allocator);
        write_allocator.free(entries);
    };
    entries[0] = try makeSlugUpsertOp(write_allocator, table_meta, 1, "dup");
    initialized += 1;
    entries[1] = try makeSlugUpsertOp(write_allocator, table_meta, 2, "dup");
    initialized += 1;

    const conn_id: u64 = 3001;
    try ctx.engine.enqueueWriteOp(.{ .batch = .{ .entries = entries, .ack = .{ .conn_id = conn_id, .loop_id = 0, .msg_id = 7 } } });
    enqueued = true;
    try ctx.engine.flushPendingWrites();

    const outcomes = try drainOutcomes(&(ctx.test_context.send_queue orelse return error.TestExpectedValue));
    defer {
        for (outcomes) |e| e.deinit();
        allocator.free(outcomes);
    }
    try testing.expectEqual(@as(usize, 1), outcomes.len);
    try testing.expectEqual(conn_id, outcomes[0].conn_id);

    var reader: std.Io.Reader = .fixed(outcomes[0].data);
    const outcome = try msgpack.decode(allocator, &reader);
    defer outcome.free(allocator);
    const code = outcome.arr[2];
    try testing.expectEqualStrings("UNIQUE_CONSTRAINT_VIOLATED", code.str.value());
    const batch_index = outcome.arr[4];
    try testing.expectEqual(@as(u64, 1), batch_index.uint);

    try expectDocPresence(&ctx, table_meta.index, 1, 1, false);
    try expectDocPresence(&ctx, table_meta.index, 2, 1, false);
    try testing.expectEqual(@as(usize, 0), drainChangeCount(&ctx));
}

test "StorageEngine: delete with rejecting guard returns PermissionDenied" {
    const allocator = std.heap.smp_allocator;
    var fields_arr = [_]sth.Field{
        schema_helpers.makeField("author_id", .doc_id),
        schema_helpers.makeField("val", .text),
    };
    const table = schema_helpers.makeTable("items", &fields_arr);
    var ctx: sth.EngineTestContext = undefined;
    try sth.setupEngine(&ctx, allocator, "guard-delete-reject", table);
    defer ctx.deinit();

    const table_meta = try ctx.tableMetadata("items");
    const author_field_idx = table_meta.fieldIndex("author_id") orelse return error.TestExpectedValue;
    const val_field_idx = table_meta.fieldIndex("val") orelse return error.TestExpectedValue;
    const doc_id: typed_doc_id.DocId = 42;
    const namespace_id: i64 = 1;
    const author_a: typed_doc_id.DocId = 100;
    const author_b: typed_doc_id.DocId = 200;

    const columns = [_]sth.ColumnValue{
        .{ .index = author_field_idx, .value = .{ .scalar = .{ .doc_id = author_a } } },
        .{ .index = val_field_idx, .value = .{ .scalar = .{ .text = "hello" } } },
    };
    try sth.enqueueUpsert(&ctx.engine, table_meta.index, doc_id, namespace_id, author_a, &columns, null, null);
    try ctx.engine.flushPendingWrites();

    var guard = try makeGuardPredicate(allocator, author_field_idx, .doc_id, .{ .scalar = .{ .doc_id = author_b } });
    defer guard.deinit(allocator);

    const conn_id: u64 = 888;
    const msg_id: u64 = 2;
    try sth.enqueueDelete(&ctx.engine, table_meta.index, doc_id, namespace_id, guard, .{ .conn_id = conn_id, .loop_id = 0, .msg_id = msg_id });
    try ctx.engine.flushPendingWrites();

    const entries = try drainOutcomes(&(ctx.test_context.send_queue orelse return error.TestExpectedValue));
    defer {
        for (entries) |e| e.deinit();
        allocator.free(entries);
    }

    try testing.expectEqual(@as(usize, 1), entries.len);
    try testing.expect(std.mem.indexOf(u8, entries[0].data, &typeMarker(.write_error)) != null);
    try testing.expect(std.mem.indexOf(u8, entries[0].data, "PERMISSION_DENIED") != null);

    const record = try sth.readDoc(allocator, &ctx.engine, table_meta.index, doc_id, namespace_id);
    defer if (record) |r| r.deinit(allocator);
    try testing.expect(record != null);
}

test "StorageEngine: delete of non-existent row succeeds" {
    const allocator = std.heap.smp_allocator;
    var fields_arr = [_]sth.Field{
        schema_helpers.makeField("author_id", .doc_id),
        schema_helpers.makeField("val", .text),
    };
    const table = schema_helpers.makeTable("items", &fields_arr);
    var ctx: sth.EngineTestContext = undefined;
    try sth.setupEngine(&ctx, allocator, "guard-delete-missing", table);
    defer ctx.deinit();

    const table_meta = try ctx.tableMetadata("items");
    const author_field_idx = table_meta.fieldIndex("author_id") orelse return error.TestExpectedValue;
    const doc_id: typed_doc_id.DocId = 999;
    const namespace_id: i64 = 1;
    const author_b: typed_doc_id.DocId = 200;

    var guard = try makeGuardPredicate(allocator, author_field_idx, .doc_id, .{ .scalar = .{ .doc_id = author_b } });
    defer guard.deinit(allocator);

    const conn_id: u64 = 777;
    const msg_id: u64 = 3;
    try sth.enqueueDelete(&ctx.engine, table_meta.index, doc_id, namespace_id, guard, .{ .conn_id = conn_id, .loop_id = 0, .msg_id = msg_id });
    try ctx.engine.flushPendingWrites();

    const entries = try drainOutcomes(&(ctx.test_context.send_queue orelse return error.TestExpectedValue));
    defer {
        for (entries) |e| e.deinit();
        allocator.free(entries);
    }

    try testing.expectEqual(@as(usize, 1), entries.len);
    try testing.expect(std.mem.indexOf(u8, entries[0].data, &typeMarker(.write_committed)) != null);
}

test "StorageEngine: update with guard on non-existent row succeeds" {
    const allocator = std.heap.smp_allocator;
    var fields_arr = [_]sth.Field{
        schema_helpers.makeField("author_id", .doc_id),
        schema_helpers.makeField("val", .text),
    };
    const table = schema_helpers.makeTable("items", &fields_arr);
    var ctx: sth.EngineTestContext = undefined;
    try sth.setupEngine(&ctx, allocator, "guard-update-missing", table);
    defer ctx.deinit();

    const table_meta = try ctx.tableMetadata("items");
    const author_field_idx = table_meta.fieldIndex("author_id") orelse return error.TestExpectedValue;
    const val_field_idx = table_meta.fieldIndex("val") orelse return error.TestExpectedValue;
    const doc_id: typed_doc_id.DocId = 42;
    const namespace_id: i64 = 1;
    const author_b: typed_doc_id.DocId = 200;

    var guard = try makeGuardPredicate(allocator, author_field_idx, .doc_id, .{ .scalar = .{ .doc_id = author_b } });
    defer guard.deinit(allocator);

    const update_columns = [_]sth.ColumnValue{.{ .index = val_field_idx, .value = .{ .scalar = .{ .text = "updated" } } }};
    const conn_id: u64 = 555;
    const msg_id: u64 = 4;
    try sth.enqueueUpdate(&ctx.engine, table_meta.index, doc_id, namespace_id, &update_columns, guard, .{ .conn_id = conn_id, .loop_id = 0, .msg_id = msg_id });
    try ctx.engine.flushPendingWrites();

    const entries = try drainOutcomes(&(ctx.test_context.send_queue orelse return error.TestExpectedValue));
    defer {
        for (entries) |e| e.deinit();
        allocator.free(entries);
    }

    try testing.expectEqual(@as(usize, 1), entries.len);
    try testing.expectEqual(conn_id, entries[0].conn_id);
    try testing.expect(std.mem.indexOf(u8, entries[0].data, &typeMarker(.write_committed)) != null);
}

test "StorageEngine: upsert with guard on non-existent row succeeds" {
    const allocator = std.heap.smp_allocator;
    var fields_arr = [_]sth.Field{
        schema_helpers.makeField("author_id", .doc_id),
        schema_helpers.makeField("val", .text),
    };
    const table = schema_helpers.makeTable("items", &fields_arr);
    var ctx: sth.EngineTestContext = undefined;
    try sth.setupEngine(&ctx, allocator, "guard-upsert-missing", table);
    defer ctx.deinit();

    const table_meta = try ctx.tableMetadata("items");
    const author_field_idx = table_meta.fieldIndex("author_id") orelse return error.TestExpectedValue;
    const val_field_idx = table_meta.fieldIndex("val") orelse return error.TestExpectedValue;
    const doc_id: typed_doc_id.DocId = 42;
    const namespace_id: i64 = 1;
    const author_a: typed_doc_id.DocId = 100;

    var guard = try makeGuardPredicate(allocator, author_field_idx, .doc_id, .{ .scalar = .{ .doc_id = author_a } });
    defer guard.deinit(allocator);

    const columns = [_]sth.ColumnValue{
        .{ .index = author_field_idx, .value = .{ .scalar = .{ .doc_id = author_a } } },
        .{ .index = val_field_idx, .value = .{ .scalar = .{ .text = "new" } } },
    };
    const conn_id: u64 = 666;
    const msg_id: u64 = 5;
    try sth.enqueueUpsert(&ctx.engine, table_meta.index, doc_id, namespace_id, author_a, &columns, guard, .{ .conn_id = conn_id, .loop_id = 0, .msg_id = msg_id });
    try ctx.engine.flushPendingWrites();

    const entries = try drainOutcomes(&(ctx.test_context.send_queue orelse return error.TestExpectedValue));
    defer {
        for (entries) |e| e.deinit();
        allocator.free(entries);
    }

    try testing.expectEqual(@as(usize, 1), entries.len);
    try testing.expectEqual(conn_id, entries[0].conn_id);
    try testing.expect(std.mem.indexOf(u8, entries[0].data, &typeMarker(.write_committed)) != null);

    const record = try sth.readDoc(allocator, &ctx.engine, table_meta.index, doc_id, namespace_id);
    defer if (record) |r| r.deinit(allocator);
    try testing.expect(record != null);
    const val = record.?.values[val_field_idx];
    try testing.expectEqualStrings("new", val.scalar.text);
}

test "StorageEngine: update with rejecting guard on existing row returns PermissionDenied" {
    const allocator = std.heap.smp_allocator;
    var fields_arr = [_]sth.Field{
        schema_helpers.makeField("author_id", .doc_id),
        schema_helpers.makeField("val", .text),
    };
    const table = schema_helpers.makeTable("items", &fields_arr);
    var ctx: sth.EngineTestContext = undefined;
    try sth.setupEngine(&ctx, allocator, "guard-update-reject", table);
    defer ctx.deinit();

    const table_meta = try ctx.tableMetadata("items");
    const author_field_idx = table_meta.fieldIndex("author_id") orelse return error.TestExpectedValue;
    const val_field_idx = table_meta.fieldIndex("val") orelse return error.TestExpectedValue;
    const doc_id: typed_doc_id.DocId = 42;
    const namespace_id: i64 = 1;
    const author_a: typed_doc_id.DocId = 100;
    const author_b: typed_doc_id.DocId = 200;

    const columns = [_]sth.ColumnValue{
        .{ .index = author_field_idx, .value = .{ .scalar = .{ .doc_id = author_a } } },
        .{ .index = val_field_idx, .value = .{ .scalar = .{ .text = "original" } } },
    };
    try sth.enqueueUpsert(&ctx.engine, table_meta.index, doc_id, namespace_id, author_a, &columns, null, null);
    try ctx.engine.flushPendingWrites();

    var guard = try makeGuardPredicate(allocator, author_field_idx, .doc_id, .{ .scalar = .{ .doc_id = author_b } });
    defer guard.deinit(allocator);

    const update_columns = [_]sth.ColumnValue{.{ .index = val_field_idx, .value = .{ .scalar = .{ .text = "updated" } } }};
    const conn_id: u64 = 444;
    const msg_id: u64 = 6;
    try sth.enqueueUpdate(&ctx.engine, table_meta.index, doc_id, namespace_id, &update_columns, guard, .{ .conn_id = conn_id, .loop_id = 0, .msg_id = msg_id });
    try ctx.engine.flushPendingWrites();

    const entries = try drainOutcomes(&(ctx.test_context.send_queue orelse return error.TestExpectedValue));
    defer {
        for (entries) |e| e.deinit();
        allocator.free(entries);
    }

    try testing.expectEqual(@as(usize, 1), entries.len);
    try testing.expectEqual(conn_id, entries[0].conn_id);
    try testing.expect(std.mem.indexOf(u8, entries[0].data, &typeMarker(.write_error)) != null);
    try testing.expect(std.mem.indexOf(u8, entries[0].data, "PERMISSION_DENIED") != null);

    const record = try sth.readDoc(allocator, &ctx.engine, table_meta.index, doc_id, namespace_id);
    defer if (record) |r| r.deinit(allocator);
    try testing.expect(record != null);
    const val = record.?.values[val_field_idx];
    try testing.expectEqualStrings("original", val.scalar.text);
}

test "storage: engine init rejects empty data dir" {
    const allocator = std.heap.smp_allocator;
    var ms: sth.MemoryStrategy = undefined;
    try ms.init();
    defer ms.deinit();

    const invalid_dir = "";
    var sm = try sth.createDummySchema(allocator);
    defer sm.deinit();
    var engine: StorageEngine = undefined;
    const result = engine.init(std.testing.io, allocator, &ms, invalid_dir, &sm, .{}, .{ .in_memory = false }, null, null);
    try testing.expectError(error.InvalidDataDir, result);
}

test "storage: engine init rejects file path as data dir" {
    const allocator = std.heap.smp_allocator;
    var ms: sth.MemoryStrategy = undefined;
    try ms.init();
    defer ms.deinit();

    var context = try sth.TestContext.init(allocator, "storage-not-dir");
    defer context.deinit();
    const test_file = try std.fs.path.join(allocator, &.{ context.test_dir, "test_file_not_dir.txt" });
    defer allocator.free(test_file);

    const file = try std.Io.Dir.cwd().createFile(std.testing.io, test_file, .{});
    file.close(std.testing.io);

    var sm = try sth.createDummySchema(allocator);
    defer sm.deinit();
    var engine: StorageEngine = undefined;
    const result = engine.init(std.testing.io, allocator, &ms, test_file, &sm, .{}, .{ .in_memory = false }, null, null);
    try testing.expectError(error.NotDir, result);
}

// Storage engine thread safety properties
test "storage: thread-safe engine access" {
    const allocator = std.heap.smp_allocator;
    var fields_arr = [_]sth.Field{schema_helpers.makeField("val", .text)};
    const table = schema_helpers.makeTable("test", &fields_arr);
    var ctx: sth.EngineTestContext = undefined;
    try sth.setupEngine(&ctx, allocator, "storage-thread-safe", table);
    defer ctx.deinit();
    const engine = &ctx.engine;

    // Concurrent writes and reads
    const num_threads = 10;
    const ops_per_thread = 50;
    const ThreadContext = struct {
        ctx: *sth.EngineTestContext,
        result: *?anyerror,
    };
    const WriteThread = struct {
        fn run(t_ctx: ThreadContext, thread_id: usize) void {
            if (runErr(t_ctx, thread_id)) |_| {} else |err| {
                t_ctx.result.* = err;
            }
        }
        fn runErr(t_ctx: ThreadContext, thread_id: usize) !void {
            var i: usize = 0;
            while (i < ops_per_thread) : (i += 1) {
                const key: u128 = thread_id * 1_000 + i + 1;
                const value = try std.fmt.allocPrint(
                    std.heap.smp_allocator,
                    "{{\"thread\":{d},\"op\":{d}}}",
                    .{ thread_id, i },
                );
                defer std.heap.smp_allocator.free(value);
                try t_ctx.ctx.insertField("test", key, 1, "val", tth.valText(value));
            }
        }
    };
    const ReadThread = struct {
        fn run(eng: *StorageEngine, table_index: usize, thread_id: usize, result: *?anyerror) void {
            if (runErr(eng, table_index, thread_id)) |_| {} else |err| {
                result.* = err;
            }
        }
        fn runErr(eng: *StorageEngine, table_index: usize, thread_id: usize) !void {
            var i: usize = 0;
            while (i < ops_per_thread) : (i += 1) {
                const key: u128 = (thread_id % (num_threads / 2)) * 1_000 + i + 1;
                const record = try sth.readDoc(std.heap.smp_allocator, eng, table_index, key, 1);
                defer if (record) |r| r.deinit(std.heap.smp_allocator);
            }
        }
    };

    var write_results: [(num_threads / 2)]?anyerror = @splat(null);
    var read_results: [(num_threads / 2)]?anyerror = @splat(null);

    // Spawn write threads
    var write_threads: [num_threads / 2]std.Thread = undefined;
    var write_spawned: usize = 0;
    errdefer for (write_threads[0..write_spawned]) |thread| thread.join();
    for (&write_threads, 0..) |*thread, i| {
        thread.* = try std.Thread.spawn(.{}, WriteThread.run, .{ ThreadContext{ .ctx = &ctx, .result = &write_results[i] }, i });
        write_spawned += 1;
    }
    // Spawn read threads
    var read_threads: [num_threads / 2]std.Thread = undefined;
    const test_table = try ctx.table("test");
    var read_spawned: usize = 0;
    errdefer for (read_threads[0..read_spawned]) |thread| thread.join();
    for (&read_threads, 0..) |*thread, i| {
        thread.* = try std.Thread.spawn(.{}, ReadThread.run, .{ engine, test_table.metadata.index, i, &read_results[i] });
        read_spawned += 1;
    }
    // Wait for all threads
    for (write_threads) |thread| {
        thread.join();
    }
    for (read_threads) |thread| {
        thread.join();
    }
    // All workers must have completed without error
    for (write_results) |r| try testing.expect(r == null);
    for (read_results) |r| try testing.expect(r == null);
    // Flush writes and verify data
    try engine.flushPendingWrites();
    // Verify some data was written
    const record = try test_table.readDoc(allocator, 1, 1);
    defer if (record) |r| r.deinit(allocator);
    try testing.expect(record != null);
    _ = try sth.expectFieldString(record.?, test_table.metadata, "val", "{\"thread\":0,\"op\":0}");
}

test "storage: connection pool reuse and release" {
    const allocator = std.heap.smp_allocator;
    var fields_arr = [_]sth.Field{schema_helpers.makeField("val", .text)};
    const table = schema_helpers.makeTable("test", &fields_arr);
    var ctx: sth.EngineTestContext = undefined;
    try sth.setupEngine(&ctx, allocator, "storage-conn-pool", table);
    defer ctx.deinit();
    const engine = &ctx.engine;

    // Set some initial data
    {
        try ctx.insertText("test", 1, 1, "val", "test1");
        try ctx.insertText("test", 2, 1, "val", "test2");
    }
    try engine.flushPendingWrites();
    // Perform many read operations to ensure connections are being reused
    // If connections weren't released, we'd run out of connections
    const num_operations = 1000;
    var i: usize = 0;
    const test_table = try ctx.table("test");
    while (i < num_operations) : (i += 1) {
        const key: u128 = if (i % 2 == 0) 1 else 2;
        const record = try test_table.readDoc(allocator, key, 1);
        defer if (record) |r| r.deinit(allocator);
        try testing.expect(record != null);
    }
    // If we got here, connections were properly released and reused
}

test "storage: persistence round-trip (various types)" {
    const allocator = std.heap.smp_allocator;
    var fields_arr = [_]sth.Field{schema_helpers.makeField("val", .text)};
    const table = schema_helpers.makeTable("test", &fields_arr);
    var ctx: sth.EngineTestContext = undefined;
    try sth.setupEngine(&ctx, allocator, "storage-persistence", table);
    defer ctx.deinit();
    const engine = &ctx.engine;

    // Test various data types and values
    const test_cases = [_]struct {
        namespace_id: i64,
        id: u128,
        value: []const u8,
    }{
        .{ .namespace_id = 1, .id = 1, .value = "{\"data\":\"simple\"}" },
        .{ .namespace_id = 1, .id = 2, .value = "{\"user\":{\"name\":\"Alice\",\"age\":30}}" },
        .{ .namespace_id = 2, .id = 3, .value = "[1,2,3,4,5]" },
        .{ .namespace_id = 2, .id = 4, .value = "{}" },
        .{ .namespace_id = 3, .id = 5, .value = "{\"text\":\"Hello 世界 🌍\"}" },
        .{ .namespace_id = 3, .id = 6, .value = "{\"chars\":\"\\\"\\n\\t\\r\"}" },
    };
    // Insert all test cases
    for (test_cases) |tc| {
        try ctx.insertText("test", tc.id, tc.namespace_id, "val", tc.value);
    }
    // Flush writes
    try engine.flushPendingWrites();
    const test_table = try ctx.table("test");
    // Retrieve and verify all test cases
    for (test_cases) |tc| {
        const record = try test_table.readDoc(allocator, tc.id, tc.namespace_id);
        defer if (record) |r| r.deinit(allocator);
        try testing.expect(record != null);
        _ = try sth.expectFieldString(record.?, test_table.metadata, "val", tc.value);
    }
}

test "storage: insert/delete inverse consistency" {
    const allocator = std.heap.smp_allocator;
    var fields_arr = [_]sth.Field{schema_helpers.makeField("val", .text)};
    const table = schema_helpers.makeTable("test", &fields_arr);
    var ctx: sth.EngineTestContext = undefined;
    try sth.setupEngine(&ctx, allocator, "storage-inverse", table);
    defer ctx.deinit();
    const engine = &ctx.engine;

    const test_cases = [_]struct {
        namespace_id: i64,
        id: u128,
        value: []const u8,
    }{
        .{ .namespace_id = 1, .id = 1, .value = "{\"data\":\"value1\"}" },
        .{ .namespace_id = 1, .id = 2, .value = "{\"data\":\"value2\"}" },
        .{ .namespace_id = 2, .id = 3, .value = "{\"data\":\"value3\"}" },
    };
    const test_table = try ctx.table("test");
    for (test_cases) |tc| {
        // Insert
        try ctx.insertText("test", tc.id, tc.namespace_id, "val", tc.value);
        try engine.flushPendingWrites();
        // Verify it exists
        const record1 = try test_table.readDoc(allocator, tc.id, tc.namespace_id);
        defer if (record1) |r| r.deinit(allocator);
        try testing.expect(record1 != null);

        // Delete
        try engine.enqueueWriteOp(.{ .delete = .{ .table_index = test_table.metadata.index, .id = tc.id, .namespace_id = tc.namespace_id } });
        try engine.flushPendingWrites();
        // Verify it's gone
        const record2 = try test_table.readDoc(allocator, tc.id, tc.namespace_id);
        defer if (record2) |r| r.deinit(allocator);
        try testing.expect(record2 == null);
    }
}

test "storage: batched writes commit consistently" {
    const allocator = std.heap.smp_allocator;
    var fields_arr = [_]sth.Field{schema_helpers.makeField("val", .text)};
    const table = schema_helpers.makeTable("test", &fields_arr);
    var ctx: sth.EngineTestContext = undefined;
    try sth.setupEngine(&ctx, allocator, "storage-txn-isolation", table);
    defer ctx.deinit();
    const engine = &ctx.engine;

    // The write thread uses transactions internally to ensure atomicity
    // Set up initial state
    {
        try ctx.insertText("test", 1, 1, "val", "initial1");
        try ctx.insertText("test", 2, 1, "val", "initial2");
    }
    try engine.flushPendingWrites();
    const test_table = try ctx.table("test");
    // Verify initial state
    const record1 = try test_table.readDoc(allocator, 1, 1);
    defer if (record1) |r| r.deinit(allocator);
    try testing.expect(record1 != null);
    const record2 = try test_table.readDoc(allocator, 2, 1);
    defer if (record2) |r| r.deinit(allocator);
    try testing.expect(record2 != null);
    // Queue multiple operations that should execute atomically in a batch
    {
        try ctx.insertText("test", 1, 1, "val", "updated1");
        try ctx.insertText("test", 2, 1, "val", "updated2");
        try ctx.insertText("test", 3, 1, "val", "new3");
    }
    // Flush to ensure operations are processed
    try engine.flushPendingWrites();

    const record_up1 = try test_table.readDoc(allocator, 1, 1);
    defer if (record_up1) |r| r.deinit(allocator);

    const record_up2 = try test_table.readDoc(allocator, 2, 1);
    defer if (record_up2) |r| r.deinit(allocator);

    const record_n3 = try test_table.readDoc(allocator, 3, 1);
    defer if (record_n3) |r| r.deinit(allocator);

    try testing.expect(record_up1 != null);
    try testing.expect(record_up2 != null);
    try testing.expect(record_n3 != null);
    _ = try sth.expectFieldString(record_up1.?, test_table.metadata, "val", "updated1");
    _ = try sth.expectFieldString(record_up2.?, test_table.metadata, "val", "updated2");
    _ = try sth.expectFieldString(record_n3.?, test_table.metadata, "val", "new3");
}

test "storage: multi-batch writes all persist" {
    const allocator = std.heap.smp_allocator;
    var fields_arr = [_]sth.Field{schema_helpers.makeField("val", .text)};
    const table = schema_helpers.makeTable("test", &fields_arr);
    var ctx: sth.EngineTestContext = undefined;
    try sth.setupEngine(&ctx, allocator, "storage-concurrent-batches", table);
    defer ctx.deinit();
    const engine = &ctx.engine;

    // Property: Multiple batches can be queued and will be processed sequentially and atomically
    const num_batches = 5;
    const ops_per_batch = 20;
    var j: usize = 0;
    while (j < num_batches) : (j += 1) {
        var i: usize = 0;
        while (i < ops_per_batch) : (i += 1) {
            const key: u128 = j * 100 + i + 1;
            const value = try std.fmt.allocPrint(allocator, "{{\"batch\":{d},\"op\":{d}}}", .{ j, i });
            defer allocator.free(value);
            try ctx.insertText("test", key, 1, "val", value);
        }
    }
    // Flush and verify all operations succeeded atomically
    try engine.flushPendingWrites();
    const test_table = try ctx.table("test");
    var total_found: usize = 0;
    var k: usize = 0;
    while (k < num_batches) : (k += 1) {
        var i: usize = 0;
        while (i < ops_per_batch) : (i += 1) {
            const key: u128 = k * 100 + i + 1;
            const record = try test_table.readDoc(allocator, key, 1);
            defer if (record) |r| r.deinit(allocator);
            if (record != null) total_found += 1;
        }
    }
    try testing.expectEqual(@as(usize, num_batches * ops_per_batch), total_found);
}

// Property: Database remains consistent after repeated flush operations
test "storage: repeated flush consistency" {
    const allocator = std.heap.smp_allocator;
    var fields_arr = [_]sth.Field{schema_helpers.makeField("val", .text)};
    const table = schema_helpers.makeTable("test", &fields_arr);
    var ctx: sth.EngineTestContext = undefined;
    try sth.setupEngine(&ctx, allocator, "storage-repeated-flush", table);
    defer ctx.deinit();
    const engine = &ctx.engine;

    var i: usize = 0;
    while (i < 50) : (i += 1) {
        try ctx.insertText("test", i + 1, 1, "val", "value");
        if (i % 5 == 0) {
            try engine.flushPendingWrites();
        }
    }
    try engine.flushPendingWrites();
    const test_table = try ctx.table("test");
    var filter = try qth.makeDefaultFilter(allocator);
    defer filter.deinit(allocator);
    const qres = try test_table.queryDocs(allocator, 1, &filter);
    defer qres.deinit(allocator);
    try testing.expectEqual(@as(usize, 50), qres.records.len);
}

// Additional property: Data integrity across engine restarts
test "storage: data persistence across restarts" {
    const allocator = std.heap.smp_allocator;
    var context = try sth.TestContext.init(allocator, "storage-restart-persistence");
    defer context.deinit();
    const test_dir = context.test_dir;

    var fields_arr = [_]sth.Field{schema_helpers.makeField("val", .text)};
    const table = schema_helpers.makeTable("test", &fields_arr);

    // Initial run: Insert data
    {
        var ctx: sth.EngineTestContext = undefined;
        try sth.setupEngineWithDir(&ctx, allocator, test_dir, table, .{ .in_memory = false });
        // Use deinitNoCleanup to preserve the test directory for the second run
        defer ctx.deinitNoCleanup();

        try ctx.insertText("test", 1, 1, "val", "persistent-value");
        try ctx.engine.flushPendingWrites();
    }

    // Second run: Verify data is still there
    {
        var ctx: sth.EngineTestContext = undefined;
        try sth.setupEngineWithDir(&ctx, allocator, test_dir, table, .{ .in_memory = false });
        defer ctx.deinitNoCleanup();

        const test_table = try ctx.table("test");
        const record = try test_table.readDoc(allocator, 1, 1);
        defer if (record) |r| r.deinit(allocator);
        try testing.expect(record != null);
        const missing = try test_table.readDoc(allocator, 2, 1);
        defer if (missing) |r| r.deinit(allocator);
        try testing.expect(missing == null);
    }
}

test "storage: created_at bootstrap continues above persisted future maximum" {
    const allocator = std.heap.smp_allocator;
    var context = try sth.TestContext.init(allocator, "storage-created-at-restart");
    defer context.deinit();
    const test_dir = context.test_dir;

    var fields_arr = [_]sth.Field{schema_helpers.makeField("val", .text)};
    const table = schema_helpers.makeTable("test", &fields_arr);
    const persisted_future: i64 = 8_000_000_000_000_000;

    {
        var ctx: sth.EngineTestContext = undefined;
        try sth.setupEngineWithDir(&ctx, allocator, test_dir, table, .{ .in_memory = false });
        defer ctx.deinitNoCleanup();

        try ctx.insertText("test", 1, 1, "val", "first");
        try ctx.engine.flushPendingWrites();
        try ctx.engine.write_worker.conn.exec(
            "UPDATE test SET created_at = 8000000000000000, updated_at = 8000000000000000",
            .{},
            .{},
        );
    }

    {
        var ctx: sth.EngineTestContext = undefined;
        try sth.setupEngineWithDir(&ctx, allocator, test_dir, table, .{ .in_memory = false });
        defer ctx.deinitNoCleanup();

        try ctx.insertText("test", 2, 1, "val", "second");
        try ctx.engine.flushPendingWrites();

        const test_table = try ctx.table("test");
        const record = (try test_table.readDoc(allocator, 2, 1)) orelse return error.TestExpectedValue;
        defer record.deinit(allocator);
        try testing.expectEqual(persisted_future + 1, try sth.getFieldInt(record, test_table.metadata, "created_at"));
    }
}

// Property: Schema updates are reflected in persistence logic
test "storage: schema update integrity" {
    const allocator = std.heap.smp_allocator;
    var context = try sth.TestContext.init(allocator, "storage-schema-update");
    defer context.deinit();
    const test_dir = context.test_dir;

    // Run 1: Version 1 schema - insert data
    {
        var ctx: sth.EngineTestContext = undefined;
        try sth.setupEngineFromJsonWithDir(&ctx, allocator, test_dir,
            \\{"version":"1.0.0","store":{"test":{"fields":{"val1":{"type":"string"}}}}}
        , .{ .in_memory = false });
        defer ctx.deinitNoCleanup();

        try ctx.insertText("test", 1, 1, "val1", "value1");
        try ctx.engine.flushPendingWrites();
    }

    // Run 2: Version 2 schema (added field) - verify existing data is still readable
    {
        var ctx: sth.EngineTestContext = undefined;
        try sth.setupEngineFromJsonWithDir(&ctx, allocator, test_dir,
            \\{"version":"1.1.0","store":{"test":{"fields":{"val1":{"type":"string"},"val2":{"type":"integer"}}}}}
        , .{ .in_memory = false });
        defer ctx.deinitNoCleanup();

        const test_table = try ctx.table("test");

        // Existing data should be accessible
        const record1 = try test_table.readDoc(allocator, 1, 1);
        defer if (record1) |r| r.deinit(allocator);
        try testing.expect(record1 != null);
        _ = try sth.expectFieldString(record1.?, test_table.metadata, "val1", "value1");

        // New data with new field
        try ctx.insertInt("test", 2, 1, "val2", 42);
        try ctx.engine.flushPendingWrites();

        const record2 = try test_table.readDoc(allocator, 2, 1);
        defer if (record2) |r| r.deinit(allocator);
        try testing.expect(record2 != null);
        _ = try sth.expectFieldInt(record2.?, test_table.metadata, "val2", 42);
    }
}

// Property: a schema snapshot written for a code-built schema reparses on restart
test "storage: nested presence survives a serialized snapshot restart" {
    const allocator = std.heap.smp_allocator;
    var context = try sth.TestContext.init(allocator, "storage-presence-restart");
    defer context.deinit();
    const test_dir = context.test_dir;

    const v1 =
        \\{"version":"1.0.0","presence":{"user":{"profile":{"type":"object","fields":{"status":{"type":"string"}}}}},"store":{"test":{"fields":{"val":{"type":"string"}}}}}
    ;
    var parsed = try schema_parse.initFromJson(allocator, v1);
    defer parsed.deinit();
    const snapshot = try schema_helpers.schemaJsonForTest(allocator, &parsed);
    defer allocator.free(snapshot);
    try testing.expect(std.mem.indexOf(u8, snapshot, "__") == null);

    {
        var ctx: sth.EngineTestContext = undefined;
        try sth.setupEngineFromJsonWithDir(&ctx, allocator, test_dir, snapshot, .{ .in_memory = false });
        defer ctx.deinitNoCleanup();

        try ctx.insertText("test", 1, 1, "val", "kept");
        try ctx.engine.flushPendingWrites();
    }

    const v2 =
        \\{"version":"1.1.0","presence":{"user":{"profile":{"type":"object","fields":{"status":{"type":"string"}}}}},"store":{"test":{"fields":{"val":{"type":"string"},"extra":{"type":"integer"}}}}}
    ;
    {
        var ctx: sth.EngineTestContext = undefined;
        try sth.setupEngineFromJsonWithDir(&ctx, allocator, test_dir, v2, .{ .in_memory = false });
        defer ctx.deinitNoCleanup();

        const test_table = try ctx.table("test");
        const record = (try test_table.readDoc(allocator, 1, 1)) orelse return error.TestExpectedValue;
        defer record.deinit(allocator);
        _ = try sth.expectFieldString(record, test_table.metadata, "val", "kept");
    }
}

// Fuzzy testing of random operations to ensure no crashes
test "storage: random operations fuzzing" {
    const allocator = std.heap.smp_allocator;
    var fields_arr = [_]sth.Field{
        schema_helpers.makeField("title", .text),
        schema_helpers.makeField("score", .integer),
    };
    const table = schema_helpers.makeTable("items", &fields_arr);
    var ctx: sth.EngineTestContext = undefined;
    try sth.setupEngine(&ctx, allocator, "storage-fuzz", table);
    defer ctx.deinit();
    const engine = &ctx.engine;

    var prng = std.Random.DefaultPrng.init(0);
    const rand = prng.random();

    const items_index = ctx.tableIndex("items");
    const test_table = try ctx.table("items");
    var i: usize = 0;
    while (i < 200) : (i += 1) {
        const op = rand.intRangeAtMost(u8, 0, 3);
        const id: u128 = rand.intRangeAtMost(u128, 1, 50);
        const ns: i64 = @intCast(rand.intRangeAtMost(i32, 1, 5));

        switch (op) {
            0 => {
                // Insert/Update
                try ctx.insertText("items", id, ns, "title", "fuzzy");
                try ctx.insertInt("items", id, ns, "score", @intCast(i));
            },
            1 => {
                // Delete
                try engine.enqueueWriteOp(.{ .delete = .{ .table_index = items_index, .id = id, .namespace_id = ns } });
            },
            2 => {
                // Query
                const record = try test_table.readDoc(allocator, id, ns);
                if (record) |r| r.deinit(allocator);
            },
            3 => {
                // Flush
                try engine.flushPendingWrites();
            },
            else => unreachable,
        }
    }
    try engine.flushPendingWrites();
}

fn fkDocId(id: u128) typed.Value {
    return .{ .scalar = .{ .doc_id = id } };
}

fn makeForeignKeyUpsertOp(
    allocator: std.mem.Allocator,
    table: *const sth.TableMetadata,
    id: typed_doc_id.DocId,
    namespace_id: i64,
    reference_field: ?[]const u8,
    reference_id: typed_doc_id.DocId,
) !storage_mod.WriteOp {
    const columns = try allocator.alloc(sth.ColumnValue, if (reference_field == null) 0 else 1);
    errdefer allocator.free(columns);
    if (reference_field) |field| {
        columns[0] = .{
            .index = table.fieldIndex(field) orelse return error.TestExpectedValue,
            .value = fkDocId(reference_id),
        };
    }
    return .{ .upsert = .{
        .table_index = table.index,
        .id = id,
        .namespace_id = namespace_id,
        .owner_doc_id = typed_doc_id.zero,
        .columns = columns,
        .timestamp = std.Io.Clock.real.now(std.testing.io).toMicroseconds(),
    } };
}

fn drainForeignKeyChanges(app: *app_test_helpers.AppTestContext) usize {
    const queue = &(app.test_context.change_queue orelse @panic("change queue missing"));
    var change_count: usize = 0;
    while (queue.shards[0].popTimed(0)) |job| {
        var owned = job;
        defer owned.deinit(app.storage_engine.allocator);
        change_count += owned.changes.len;
    }
    return change_count;
}

fn expectNoForeignKeyChanges(app: *app_test_helpers.AppTestContext) !void {
    try testing.expectEqual(@as(usize, 0), drainForeignKeyChanges(app));
}

test "foreign key writes enforce restrict cascade set null and reconcile runtime state" {
    const allocator = testing.allocator;
    const schema_json =
        \\{"version":"1.0.0","store":{
        \\  "parents":{"fields":{}},
        \\  "restrict_children":{"fields":{"parent_id":{"type":"string","references":"parents"}}},
        \\  "cascade_children":{"fields":{"parent_id":{"type":"string","references":"parents","onDelete":"cascade"}}},
        \\  "grandchildren":{"fields":{"child_id":{"type":"string","references":"cascade_children","onDelete":"cascade"}}},
        \\  "nullable_children":{"fields":{"parent_id":{"type":"string","references":"parents","onDelete":"set_null"}}}
        \\}}
    ;

    var app: app_test_helpers.AppTestContext = undefined;
    try app.initWithSchemaJSON(allocator, "foreign-key-actions", schema_json);
    defer app.deinit();

    const parents = try app.table("parents");
    const restricted = try app.table("restrict_children");
    const cascaded = try app.table("cascade_children");
    const grandchildren = try app.table("grandchildren");
    const nullable = try app.table("nullable_children");

    {
        try restricted.insertNamed(99, 1, .{sth.named("parent_id", fkDocId(999))});
        try restricted.flush();
        try expectNoForeignKeyChanges(&app);
        try testing.expect((try restricted.readDoc(allocator, 99, 1)) == null);
        try testing.expect(app.storage_engine.isHealthy());
    }

    {
        try parents.insertNamed(1, 1, .{});
        try restricted.insertNamed(11, 1, .{sth.named("parent_id", fkDocId(1))});
        try restricted.flush();
        _ = drainForeignKeyChanges(&app);
        try parents.deleteDocument(1, 1);
        try parents.flush();
        try expectNoForeignKeyChanges(&app);
        var retained_parent = try parents.getOne(allocator, 1, 1);
        retained_parent.deinit();
        var retained_child = try restricted.getOne(allocator, 11, 1);
        retained_child.deinit();
    }

    {
        // Parent 7 and its child live in namespace 1. Deleting 7 from
        // namespace 2 removes no row, but the child lookup matches by parent
        // id only and still finds child 77; the writer must drop it.
        try parents.insertNamed(7, 1, .{});
        try cascaded.insertNamed(77, 1, .{sth.named("parent_id", fkDocId(7))});
        try cascaded.flush();
        _ = drainForeignKeyChanges(&app);

        try parents.deleteDocument(7, 2);
        try parents.flush();
        try expectNoForeignKeyChanges(&app);
        try testing.expect(app.storage_engine.isHealthy());
        var kept_parent = try parents.getOne(allocator, 7, 1);
        kept_parent.deinit();
        var kept_child = try cascaded.getOne(allocator, 77, 1);
        kept_child.deinit();
    }

    {
        try parents.insertNamed(2, 1, .{});
        try cascaded.insertNamed(22, 1, .{sth.named("parent_id", fkDocId(2))});
        try grandchildren.insertNamed(33, 1, .{sth.named("child_id", fkDocId(22))});
        try nullable.insertNamed(44, 1, .{sth.named("parent_id", fkDocId(2))});
        try nullable.flush();
        _ = drainForeignKeyChanges(&app);

        var nullable_before = try nullable.getOne(allocator, 44, 1);
        const updated_at_before = try nullable_before.getFieldInt("updated_at");
        nullable_before.deinit();

        try parents.deleteDocument(2, 1);
        try parents.flush();

        try testing.expect((try parents.readDoc(allocator, 2, 1)) == null);
        try testing.expect((try cascaded.readDoc(allocator, 22, 1)) == null);
        try testing.expect((try grandchildren.readDoc(allocator, 33, 1)) == null);
        var nullable_after = try nullable.getOne(allocator, 44, 1);
        defer nullable_after.deinit();
        try testing.expect(nullable_after.getFieldDocIdOrNull("parent_id") == null);
        try testing.expectEqual(updated_at_before, try nullable_after.getFieldInt("updated_at"));

        var delete_count: usize = 0;
        var update_count: usize = 0;
        const queue = &(app.test_context.change_queue orelse return error.TestExpectedValue);
        while (queue.shards[0].popTimed(0)) |job| {
            var owned = job;
            defer owned.deinit(app.storage_engine.allocator);
            for (owned.changes) |change| {
                if (change.new_record == null) {
                    delete_count += 1;
                } else {
                    if (change.old_record == null) return error.TestUnexpectedResult;
                    update_count += 1;
                    try testing.expectEqual(nullable.metadata.index, change.table_index);
                    const parent_field_index = nullable.metadata.fieldIndex("parent_id") orelse return error.TestExpectedValue;
                    try testing.expectEqual(@as(u128, 2), change.old_record.?.values[parent_field_index].scalar.doc_id);
                    try testing.expect(change.new_record.?.values[parent_field_index] == .nil);
                }
            }
        }
        try testing.expectEqual(@as(usize, 3), delete_count);
        try testing.expectEqual(@as(usize, 1), update_count);
    }

    {
        const write_allocator = app.storage_engine.allocator;
        const entries = try write_allocator.alloc(storage_mod.WriteOp, 4);
        var initialized_entries: usize = 0;
        var enqueued = false;
        errdefer if (!enqueued) {
            for (entries[0..initialized_entries]) |entry| entry.deinit(write_allocator);
            write_allocator.free(entries);
        };
        entries[0] = try makeForeignKeyUpsertOp(write_allocator, parents.metadata, 3, 1, null, 0);
        initialized_entries += 1;
        entries[1] = try makeForeignKeyUpsertOp(write_allocator, cascaded.metadata, 55, 1, "parent_id", 3);
        initialized_entries += 1;
        entries[2] = try makeForeignKeyUpsertOp(write_allocator, nullable.metadata, 66, 1, "parent_id", 3);
        initialized_entries += 1;
        entries[3] = .{ .delete = .{ .table_index = parents.metadata.index, .id = 3, .namespace_id = 1 } };
        initialized_entries += 1;
        try app.storage_engine.enqueueWriteOp(.{ .batch = .{ .entries = entries } });
        enqueued = true;
        try app.storage_engine.flushPendingWrites();

        try testing.expect((try parents.readDoc(allocator, 3, 1)) == null);
        try testing.expect((try cascaded.readDoc(allocator, 55, 1)) == null);
        var batch_nullable = try nullable.getOne(allocator, 66, 1);
        defer batch_nullable.deinit();
        try testing.expect(batch_nullable.getFieldDocIdOrNull("parent_id") == null);

        var change_count: usize = 0;
        const queue = &(app.test_context.change_queue orelse return error.TestExpectedValue);
        for (queue.shards) |*shard| {
            while (shard.popTimed(0)) |job| {
                var owned = job;
                defer owned.deinit(app.storage_engine.allocator);
                for (owned.changes) |change| {
                    change_count += 1;
                    try testing.expectEqual(nullable.metadata.index, change.table_index);
                    try testing.expectEqual(@as(u128, 66), change.doc_id);
                    try testing.expect(change.old_record == null);
                    const parent_field_index = nullable.metadata.fieldIndex("parent_id") orelse return error.TestExpectedValue;
                    try testing.expect(change.new_record.?.values[parent_field_index] == .nil);
                }
            }
        }
        try testing.expectEqual(@as(usize, 1), change_count);
    }
}

test "foreign key startup rejects legacy orphaned rows" {
    const allocator = testing.allocator;
    var test_context = try sth.TestContext.initInMemory(allocator);
    defer test_context.deinit();
    var memory_strategy: sth.MemoryStrategy = undefined;
    try memory_strategy.init();
    defer memory_strategy.deinit();
    var schema = try schema_parse.initFromJson(allocator,
        \\{"version":"1.0.0","store":{"parents":{"fields":{}},"children":{"fields":{"parent_id":{"type":"string","references":"parents"}}}}}
    );
    defer schema.deinit();

    var engine: storage_mod.StorageEngine = undefined;
    try engine.init(
        testing.io,
        allocator,
        &memory_strategy,
        test_context.test_dir,
        &schema,
        .{},
        .{ .in_memory = true, .reader_pool_size = 1 },
        null,
        null,
    );
    defer engine.deinit();

    for (schema.tables) |table| {
        const ddl = try schema_helpers.fullDDL(allocator, table);
        defer allocator.free(ddl);
        const ddl_z = try allocator.dupeSentinel(u8, ddl, 0);
        defer allocator.free(ddl_z);
        try sth.execSetupSQL(&engine, ddl_z);
    }

    const setup_conn = try engine.getSetupConn();
    _ = try setup_conn.pragma(void, .{}, "foreign_keys", "off");
    try setup_conn.exec(
        "INSERT INTO children (id, namespace_id, owner_id, parent_id, created_at, updated_at) VALUES (randomblob(16), 1, zeroblob(16), zeroblob(16), 0, 0)",
        .{},
        .{},
    );
    _ = try setup_conn.pragma(void, .{}, "foreign_keys", "on");

    test_context.send_queue = try send_queue_mod.SendQueue.init(allocator);
    try testing.expectError(error.ForeignKeyViolation, engine.start(&test_context.send_queue.?, null, null));
}
