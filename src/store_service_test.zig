const std = @import("std");

const helpers = @import("app_test_helpers.zig");
const authorization_parse = @import("authorization/parse.zig");
const msgpack = @import("msgpack_utils.zig");
const query_ast = @import("query/ast.zig");
const query_parser = @import("query/parser.zig");
const qth = @import("query/test_helpers.zig");
const schema_system = @import("schema/system.zig");
const schema_types = @import("schema/types.zig");
const storage_mod = @import("storage_engine.zig");
const sth = @import("storage_engine_test_helpers.zig");
const store_service = @import("store_service.zig");
const store_helpers = @import("store_test_helpers.zig");
const typed_doc_id = @import("typed/doc_id.zig");
const typed = @import("typed/types.zig");
const wire_message_type = @import("wire/message_type.zig");

const testing = std.testing;
const StorageError = storage_mod.StorageError;

test "StoreService: namespace names over 255 chars are rejected" {
    const allocator = std.heap.smp_allocator;
    var app: helpers.AppTestContext = undefined;
    try app.init(allocator, "store-service-namespace-length", &.{
        .{
            .name = "people",
            .fields = &.{"name"},
            .types = &.{.text},
        },
    });
    defer app.deinit();

    const service = &app.store_service;

    const at_limit = try allocator.alloc(u8, 255);
    defer allocator.free(at_limit);
    @memset(at_limit, 'a');
    // At the limit: passes validation, cache miss resolves to null.
    try testing.expect((try service.tryResolveScopeCached(at_limit, "user")) == null);

    const over_limit = try allocator.alloc(u8, 256);
    defer allocator.free(over_limit);
    @memset(over_limit, 'a');
    try testing.expectError(error.InvalidMessageFormat, service.tryResolveScopeCached(over_limit, "user"));
    try testing.expectError(error.InvalidMessageFormat, service.enqueueResolveScope(1, 1, 0, 1, over_limit, "user", false));
}

fn writeCtx(namespace_id: i64) store_service.StoreService.WriteContext {
    return .{
        .request = .{
            .conn_id = 1,
            .loop_id = 0,
            .user_doc_id = typed_doc_id.zero,
            .store_namespace = "public",
            .store_namespace_id = namespace_id,
        },
        .msg_id = 1,
    };
}

fn readCtx(namespace_id: i64) store_service.StoreService.ReadContext {
    return .{
        .request = .{
            .conn_id = 1,
            .loop_id = 0,
            .user_doc_id = typed_doc_id.zero,
            .store_namespace = "public",
            .store_namespace_id = namespace_id,
        },
        .msg_id = 1,
        .allocator = std.heap.smp_allocator,
    };
}

fn storePath(allocator: std.mem.Allocator, table_index: usize, id: typed_doc_id.DocId) !msgpack.Payload {
    const arr = try allocator.alloc(msgpack.Payload, 2);
    errdefer allocator.free(arr);

    arr[0] = msgpack.Payload.uintToPayload(table_index);
    const id_bytes = typed_doc_id.toBytes(id);
    arr[1] = try msgpack.Payload.binToPayload(&id_bytes, allocator);

    return .{ .arr = arr };
}

/// Pops the next write outcome; a null `code` expects write_committed.
fn expectNextOutcome(app: *helpers.AppTestContext, code: ?[]const u8) !void {
    const allocator = std.heap.smp_allocator;
    const send_queue = &(app.test_context.send_queue orelse return error.TestExpectedValue);
    const entry = send_queue.popFrom(0) orelse return error.TestExpectedValue;
    defer entry.deinit();
    const parsed = try helpers.parseResponse(allocator, entry.data);
    defer if (parsed.code) |c| allocator.free(c);
    if (code) |expected| {
        try testing.expectEqual(.write_error, parsed.resp_type);
        try testing.expectEqualStrings(expected, parsed.code orelse return error.TestExpectedValue);
    } else {
        try testing.expectEqual(.write_committed, parsed.resp_type);
    }
}

fn documentPath(allocator: std.mem.Allocator, table_index: usize, id: typed_doc_id.DocId) !msgpack.Payload {
    return storePath(allocator, table_index, id);
}

test "StoreService: set - full document replacement" {
    const allocator = std.heap.smp_allocator;
    var app: helpers.AppTestContext = undefined;
    try app.init(allocator, "store-service-test", &.{
        .{
            .name = "people",
            .fields = &.{ "name", "age", "tags" },
            .types = &.{ .text, .integer, .array },
        },
    });
    defer app.deinit();

    const service = &app.store_service;
    const people = try app.table("people");

    // 1. Success path: Valid document
    {
        const val = try store_helpers.createDocumentMapPayload(allocator, people.metadata, .{
            .{ "name", "Alice" },
            .{ "age", @as(i64, 30) },
        });
        defer val.free(allocator);

        var path = try documentPath(allocator, app.tableIndex("people"), 1);
        defer path.free(allocator);

        try service.setPath(writeCtx(1), path, val, null);
        try app.storage_engine.flushPendingWrites();

        // Verify with storage engine
        var doc = try people.getOne(allocator, 1, 1);
        defer doc.deinit();
        _ = try doc.expectFieldString("name", "Alice");
        const age = try doc.getFieldInt("age");
        try testing.expectEqual(@as(i64, 30), age);
    }

    // 5. Negative path: Unknown table
    {
        const val = try store_helpers.createDocumentMapPayload(allocator, people.metadata, .{});
        defer val.free(allocator);

        var path = try documentPath(allocator, 999, 1);
        defer path.free(allocator);

        const result = service.setPath(writeCtx(4), path, val, null);
        try testing.expectError(StorageError.UnknownTable, result);
    }
}

test "StoreService: set - sparse field update" {
    const allocator = std.heap.smp_allocator;
    var app: helpers.AppTestContext = undefined;
    try app.init(allocator, "store-service-test-field", &.{
        .{
            .name = "items",
            .fields = &.{ "status", "metadata__tags", "a__b__c" },
            .types = &.{ .text, .array, .text },
        },
    });
    defer app.deinit();

    const service = &app.store_service;
    const items = try app.table("items");

    // 1. Update single field via sparse map
    {
        const val = try store_helpers.createDocumentMapPayload(allocator, items.metadata, .{
            .{ "status", "active" },
        });
        defer val.free(allocator);

        var path = try documentPath(allocator, app.tableIndex("items"), 1);
        defer path.free(allocator);

        try service.setPath(writeCtx(1), path, val, null);
        try app.storage_engine.flushPendingWrites();

        var doc = try items.getOne(allocator, 1, 1);
        defer doc.deinit();
        _ = try doc.expectFieldString("status", "active");
    }

    {
        var tags = try allocator.alloc(msgpack.Payload, 2);
        tags[0] = try msgpack.Payload.strToPayload("a", allocator);
        tags[1] = try msgpack.Payload.strToPayload("b", allocator);
        const val = msgpack.Payload{ .arr = tags };
        defer val.free(allocator);

        const map_val = try store_helpers.createDocumentMapPayload(allocator, items.metadata, .{
            .{ "metadata__tags", val },
        });
        defer map_val.free(allocator);

        var path = try documentPath(allocator, app.tableIndex("items"), 1);
        defer path.free(allocator);

        try service.setPath(writeCtx(1), path, map_val, null);
    }

    {
        const val = try store_helpers.createDocumentMapPayload(allocator, items.metadata, .{
            .{ "a__b__c", "deep-value" },
        });
        defer val.free(allocator);

        var path = try documentPath(allocator, app.tableIndex("items"), 1);
        defer path.free(allocator);

        try service.setPath(writeCtx(1), path, val, null);
        try app.storage_engine.flushPendingWrites();

        var doc = try items.getOne(allocator, 1, 1);
        defer doc.deinit();
        _ = try doc.expectFieldString("a__b__c", "deep-value");
    }
}

test "StoreService: setPath path validation" {
    const allocator = std.heap.smp_allocator;
    var app: helpers.AppTestContext = undefined;
    try app.init(allocator, "store-service-path-validation", &.{
        .{ .name = "items", .fields = &.{"status"} },
    });
    defer app.deinit();

    const service = &app.store_service;
    const value = try msgpack.Payload.strToPayload("active", allocator);
    defer value.free(allocator);

    try testing.expectError(error.InvalidMessageFormat, service.setPath(writeCtx(1), .nil, value, null));

    {
        const arr = try allocator.alloc(msgpack.Payload, 1);
        arr[0] = msgpack.Payload.uintToPayload(app.tableIndex("items"));
        const path = msgpack.Payload{ .arr = arr };
        defer path.free(allocator);

        try testing.expectError(StorageError.InvalidPath, service.setPath(writeCtx(1), path, value, null));
    }

    {
        const arr = try allocator.alloc(msgpack.Payload, 2);
        arr[0] = msgpack.Payload.uintToPayload(app.tableIndex("items"));
        arr[1] = msgpack.Payload.uintToPayload(1);
        const path = msgpack.Payload{ .arr = arr };
        defer path.free(allocator);

        try testing.expectError(error.InvalidMessageFormat, service.setPath(writeCtx(1), path, value, null));
    }

    {
        const arr = try allocator.alloc(msgpack.Payload, 3);
        arr[0] = msgpack.Payload.uintToPayload(app.tableIndex("items"));
        const id_bytes = typed_doc_id.toBytes(1);
        arr[1] = try msgpack.Payload.binToPayload(&id_bytes, allocator);
        arr[2] = msgpack.Payload.uintToPayload(999);
        const path = msgpack.Payload{ .arr = arr };
        defer path.free(allocator);

        try testing.expectError(StorageError.InvalidPath, service.setPath(writeCtx(1), path, value, null));
    }
}

test "StoreService: setPath rejects odd-length sparse value" {
    const allocator = std.heap.smp_allocator;
    var app: helpers.AppTestContext = undefined;
    try app.init(allocator, "store-service-odd-sparse-value", &.{
        .{ .name = "items", .fields = &.{"status"} },
    });
    defer app.deinit();

    const service = &app.store_service;
    const path = try storePath(allocator, app.tableIndex("items"), 1);
    defer path.free(allocator);

    const items = try allocator.alloc(msgpack.Payload, 1);
    items[0] = msgpack.Payload.uintToPayload(1);
    var odd = msgpack.Payload{ .arr = items };
    defer odd.free(allocator);

    try testing.expectError(error.InvalidPayload, service.setPath(writeCtx(1), path, odd, null));
}

test "StoreService: remove" {
    const allocator = std.heap.smp_allocator;
    var app: helpers.AppTestContext = undefined;
    try app.init(allocator, "store-service-test-remove", &.{
        .{
            .name = "people",
            .fields = &.{ "name", "age" },
            .types = &.{ .text, .integer },
        },
    });
    defer app.deinit();

    const service = &app.store_service;

    // Setup: Create a document
    {
        const tbl_people = app.schema.table("people") orelse return error.UnknownTable;
        const val = try store_helpers.createDocumentMapPayload(allocator, tbl_people, .{
            .{ "name", "Alice" },
            .{ "age", @as(i64, 30) },
        });
        defer val.free(allocator);

        var path = try documentPath(allocator, app.tableIndex("people"), 1);
        defer path.free(allocator);

        try service.setPath(writeCtx(1), path, val, null);
        try app.storage_engine.flushPendingWrites();
    }

    // 1. Negative: Depth-3 path is forbidden
    {
        const arr = try allocator.alloc(msgpack.Payload, 3);
        arr[0] = msgpack.Payload.uintToPayload(app.tableIndex("people"));
        const id_bytes = typed_doc_id.toBytes(1);
        arr[1] = try msgpack.Payload.binToPayload(&id_bytes, allocator);
        arr[2] = msgpack.Payload.uintToPayload(app.fieldIndex("people", "name"));
        const path = msgpack.Payload{ .arr = arr };
        defer path.free(allocator);

        const result = service.removePath(writeCtx(1), path, null);
        try testing.expectError(StorageError.InvalidPath, result);
    }

    // 2. Success: Remove document (depth-2)
    {
        var path = try documentPath(allocator, app.tableIndex("people"), 1);
        defer path.free(allocator);

        try service.removePath(writeCtx(1), path, null);
        try app.storage_engine.flushPendingWrites();

        const tbl_md = app.schema.table("people") orelse return error.UnknownTable;
        const record = try sth.readDoc(allocator, &app.storage_engine, tbl_md.index, 1, 1);
        defer if (record) |r| r.deinit(allocator);
        try testing.expect(record == null);
    }

    // 3. Negative: Unknown table
    {
        var path = try documentPath(allocator, 999, 1);
        defer path.free(allocator);

        const result = service.removePath(writeCtx(4), path, null);
        try testing.expectError(StorageError.UnknownTable, result);
    }
}

test "StoreService: array validation" {
    const allocator = std.heap.smp_allocator;
    var app: helpers.AppTestContext = undefined;

    const schema_json =
        \\{
        \\  "version": "1.0.0",
        \\  "store": {
        \\    "collections": {
        \\      "fields": {
        \\        "tags": { "type": "array", "items": "string" },
        \\        "scores": { "type": "array", "items": "integer" }
        \\      }
        \\    }
        \\  }
        \\}
    ;
    try app.initWithSchemaJSON(allocator, "store-service-array", schema_json);
    defer app.deinit();

    const service = &app.store_service;

    // 1. Success: Valid literal array of strings via sparse map
    {
        var arr = try allocator.alloc(msgpack.Payload, 2);
        arr[0] = try msgpack.Payload.strToPayload("tag1", allocator);
        arr[1] = try msgpack.Payload.strToPayload("tag2", allocator);
        const tags_val = msgpack.Payload{ .arr = arr };
        defer tags_val.free(allocator);

        const collections = try app.table("collections");
        const val = try store_helpers.createDocumentMapPayload(allocator, collections.metadata, .{
            .{ "tags", tags_val },
        });
        defer val.free(allocator);

        var path = try documentPath(allocator, app.tableIndex("collections"), 1);
        defer path.free(allocator);

        try service.setPath(writeCtx(1), path, val, null);
    }

    // 2. Negative: Element type mismatch (integer in string array)
    {
        var arr = try allocator.alloc(msgpack.Payload, 1);
        arr[0] = msgpack.Payload.intToPayload(123);
        const tags_val = msgpack.Payload{ .arr = arr };
        defer tags_val.free(allocator);

        const collections = try app.table("collections");
        const val = try store_helpers.createDocumentMapPayload(allocator, collections.metadata, .{
            .{ "tags", tags_val },
        });
        defer val.free(allocator);

        var path = try documentPath(allocator, app.tableIndex("collections"), 1);
        defer path.free(allocator);

        const result = app.store_service.setPath(writeCtx(1), path, val, null);
        try testing.expectError(StorageError.InvalidArrayElement, result);
    }

    // 3. Negative: Non-literal element (nested map)
    {
        var arr = try allocator.alloc(msgpack.Payload, 1);
        arr[0] = msgpack.Payload.mapPayload(allocator);
        const tags_val = msgpack.Payload{ .arr = arr };
        defer tags_val.free(allocator);

        const collections = try app.table("collections");
        const val = try store_helpers.createDocumentMapPayload(allocator, collections.metadata, .{
            .{ "tags", tags_val },
        });
        defer val.free(allocator);

        var path = try documentPath(allocator, app.tableIndex("collections"), 1);
        defer path.free(allocator);

        const result = app.store_service.setPath(writeCtx(1), path, val, null);
        try testing.expectError(StorageError.InvalidArrayElement, result);
    }

    // 4. Success: Valid integers in scores array via sparse map
    {
        var arr = try allocator.alloc(msgpack.Payload, 1);
        arr[0] = msgpack.Payload.intToPayload(42);
        const scores_val = msgpack.Payload{ .arr = arr };
        defer scores_val.free(allocator);

        const collections = try app.table("collections");
        const val = try store_helpers.createDocumentMapPayload(allocator, collections.metadata, .{
            .{ "scores", scores_val },
        });
        defer val.free(allocator);

        var path = try documentPath(allocator, app.tableIndex("collections"), 1);
        defer path.free(allocator);

        try service.setPath(writeCtx(1), path, val, null);
    }
}

test "StoreService: persistence and namespace isolation" {
    const allocator = std.heap.smp_allocator;
    var app: helpers.AppTestContext = undefined;
    try app.init(allocator, "store-service-isolation", &.{
        .{ .name = "test", .fields = &.{"val"} },
    });
    defer app.deinit();

    const service = &app.store_service;
    const test_table = try app.table("test");

    // 1. Basic Persistence
    {
        const val = try store_helpers.createDocumentMapPayload(allocator, test_table.metadata, .{
            .{ "val", "value1" },
        });
        defer val.free(allocator);

        var path = try documentPath(allocator, app.tableIndex("test"), 1);
        defer path.free(allocator);

        try app.store_service.setPath(writeCtx(2), path, val, null);
        try app.storage_engine.flushPendingWrites();
        try expectNextOutcome(&app, null);

        var stored_doc = try test_table.getOne(allocator, 1, 2);
        defer stored_doc.deinit();
        _ = try stored_doc.expectFieldString("val", "value1");
    }

    // 2. Ids are unique per table: reusing one in another namespace fails
    // loudly and leaves both namespaces untouched.
    {
        const val = try store_helpers.createDocumentMapPayload(allocator, test_table.metadata, .{
            .{ "val", "value2" },
        });
        defer val.free(allocator);

        var path = try documentPath(allocator, app.tableIndex("test"), 1);
        defer path.free(allocator);

        try service.setPath(writeCtx(3), path, val, null);
        try app.storage_engine.flushPendingWrites();
        try expectNextOutcome(&app, "UNIQUE_CONSTRAINT_VIOLATED");

        var doc_a = try test_table.getOne(allocator, 1, 2);
        defer doc_a.deinit();
        _ = try doc_a.expectFieldString("val", "value1");

        const record_b = try test_table.readDoc(allocator, 1, 3);
        defer if (record_b) |r| r.deinit(allocator);
        try testing.expect(record_b == null);
    }

    // 3. Updates
    {
        const val = try store_helpers.createDocumentMapPayload(allocator, test_table.metadata, .{
            .{ "val", "updated" },
        });
        defer val.free(allocator);

        var path = try documentPath(allocator, app.tableIndex("test"), 1);
        defer path.free(allocator);

        try app.store_service.setPath(writeCtx(2), path, val, null);
        try app.storage_engine.flushPendingWrites();

        var doc = try test_table.getOne(allocator, 1, 2);
        defer doc.deinit();
        _ = try doc.expectFieldString("val", "updated");
    }
}

test "StoreService: query - basic search" {
    const allocator = std.heap.smp_allocator;
    var app: helpers.AppTestContext = undefined;
    try app.init(allocator, "service-query-basic", &.{
        .{ .name = "people", .fields = &.{"name"} },
    });
    defer app.deinit();

    const ctx = readCtx(1);
    const table_index = app.tableIndex("people");

    // Build filter: { "conditions": [ ["id", 0, 1] ] }
    const tbl_md = app.schema.table("people") orelse return error.UnknownTable;
    const filter_map = try qth.createQueryFilterPayload(allocator, tbl_md, .{
        .conditions = .{.{ "id", 0, @as(u128, 1) }},
    });
    defer filter_map.free(allocator);

    var read_req = try app.store_service.prepareQueryRead(ctx, table_index, qth.fieldsOf(filter_map), null);
    defer read_req.deinit(allocator);

    try testing.expectEqual(table_index, read_req.table_index);
    try testing.expectEqual(@as(i64, 1), read_req.namespace_id);
    try testing.expectEqual(@as(?u64, null), read_req.sub_id);
    // Filter conditions are parsed from the payload
    try testing.expect(read_req.filter.predicate.conditions != null);
}

test "StoreService: query - orderBy and limit" {
    const allocator = std.heap.smp_allocator;
    var app: helpers.AppTestContext = undefined;
    try app.init(allocator, "service-query-sort", &.{
        .{ .name = "tasks", .fields = &.{"title"} },
    });
    defer app.deinit();

    const ctx = readCtx(1);
    const table_index = app.tableIndex("tasks");

    // Filter: orderBy created_at DESC, limit 2
    const tbl_md = app.schema.table("tasks") orelse return error.UnknownTable;
    const filter_map = try qth.createQueryFilterPayload(allocator, tbl_md, .{
        .orderBy = .{.{ "created_at", 1 }}, // DESC
        .limit = 2,
    });
    defer filter_map.free(allocator);

    var read_req = try app.store_service.prepareQueryRead(ctx, table_index, qth.fieldsOf(filter_map), null);
    defer read_req.deinit(allocator);

    try testing.expectEqual(@as(?u32, 2), read_req.filter.limit);
    // created_at DESC is already a total order.
    const created_at_index = tbl_md.fieldIndex("created_at") orelse return error.UnknownField;
    try testing.expectEqual(created_at_index, read_req.filter.order_by[0].field_index);
    try testing.expectEqual(true, read_req.filter.order_by[0].desc);
}

test "StoreService: query - negative cases" {
    const allocator = std.heap.smp_allocator;
    var app: helpers.AppTestContext = undefined;
    try app.init(allocator, "service-query-neg", &.{
        .{ .name = "data", .fields = &.{"val"} },
    });
    defer app.deinit();
    const service = &app.store_service;
    const ctx = readCtx(1);

    // 1. Unknown table
    {
        const tbl_md = app.schema.table("data") orelse return error.UnknownTable;
        const filter_map = try qth.createQueryFilterPayload(allocator, tbl_md, .{});
        defer filter_map.free(allocator);
        const err = service.prepareQueryRead(ctx, 999, qth.fieldsOf(filter_map), null);
        try testing.expectError(error.UnknownTable, err);
    }

    // 2. Unknown field in filter conditions
    {
        const tbl_md = app.schema.table("data") orelse return error.UnknownTable;
        const filter_map = try qth.createQueryFilterPayload(allocator, tbl_md, .{
            .conditions = .{.{ @as(usize, 999), 0, "val" }},
        });
        defer filter_map.free(allocator);
        const err = service.prepareQueryRead(ctx, app.tableIndex("data"), qth.fieldsOf(filter_map), null);
        try testing.expectError(error.UnknownField, err);
    }
}

test "StoreService: queryMore - pagination" {
    const allocator = std.heap.smp_allocator;
    var app: helpers.AppTestContext = undefined;
    try app.init(allocator, "service-query-cursor", &.{
        .{ .name = "data", .fields = &.{"val"} },
    });
    defer app.deinit();

    const ctx = readCtx(1);
    const table_index = app.tableIndex("data");
    const sub_id: u64 = 42;

    // Build a subscription filter with limit 2
    const tbl_md = app.schema.table("data") orelse return error.UnknownTable;
    const filter_map = try qth.createQueryFilterPayload(allocator, tbl_md, .{
        .limit = 2,
    });
    defer filter_map.free(allocator);

    // Prepare an initial subscribe read request to get a properly parsed filter
    var initial_req = try app.store_service.prepareQueryRead(ctx, table_index, qth.fieldsOf(filter_map), sub_id);
    defer initial_req.deinit(allocator);

    // Encode a synthetic cursor for the load-more request.
    // Canonical default order is [created_at ASC].
    const created_at_index = tbl_md.fieldIndex("created_at") orelse return error.UnknownField;
    const descriptors = [_]query_ast.SortDescriptor{
        .{ .field_index = created_at_index, .desc = false },
    };
    const cursor_values = [_]typed.Value{
        .{ .scalar = .{ .integer = 1 } },
    };
    const cursor_token = try query_parser.encodeCursorToken(allocator, table_index, &descriptors, &cursor_values);
    defer allocator.free(cursor_token);

    // Prepare a load-more read request using the initial filter and cursor
    var load_more_req = try app.store_service.prepareLoadMoreRead(
        ctx,
        table_index,
        1, // namespace_id
        initial_req.filter,
        sub_id,
        cursor_token,
    );
    defer load_more_req.deinit(allocator);

    try testing.expectEqual(sub_id, load_more_req.sub_id.?);
    try testing.expect(load_more_req.filter.after != null);
}

test "StoreService: query response over the configured size limit fails with RESPONSE_TOO_LARGE" {
    const allocator = std.heap.smp_allocator;
    var app: helpers.AppTestContext = undefined;
    // 16 bytes: even an empty result envelope exceeds it, so the read worker
    // must reject rather than push the payload.
    try app.initWithOptions(allocator, "service-query-too-large", &.{
        .{ .name = "people", .fields = &.{"name"} },
    }, .{ .in_memory = true, .reader_pool_size = 1, .max_query_response_size = 16 });
    defer app.deinit();

    const ctx = readCtx(1);
    const table_index = app.tableIndex("people");

    const tbl_md = app.schema.table("people") orelse return error.UnknownTable;
    const filter_map = try qth.createQueryFilterPayload(allocator, tbl_md, .{});
    defer filter_map.free(allocator);

    var read_req = try app.store_service.prepareQueryRead(ctx, table_index, qth.fieldsOf(filter_map), null);
    app.store_service.enqueueRead(read_req) catch |err| {
        read_req.deinit(allocator);
        return err;
    };

    // The read worker runs on its own thread; wait for its single response.
    const send_queue = &(app.test_context.send_queue orelse return error.TestExpectedValue);
    for (0..2000) |_| {
        if (send_queue.popFrom(0)) |entry| {
            defer entry.deinit();
            try testing.expect(std.mem.indexOf(u8, entry.data, "RESPONSE_TOO_LARGE") != null);
            return;
        }
        try testing.io.sleep(.fromNanoseconds(std.time.ns_per_ms), .awake);
    }
    return error.TestExpectedValue;
}

test "StoreService: point query response over the configured size limit fails with RESPONSE_TOO_LARGE" {
    const allocator = std.heap.smp_allocator;
    var app: helpers.AppTestContext = undefined;
    try app.initWithOptions(allocator, "point-query-too-large", &.{
        .{ .name = "people", .fields = &.{"name"} },
    }, .{ .in_memory = true, .reader_pool_size = 1, .max_query_response_size = 16 });
    defer app.deinit();

    const tbl_md = app.schema.table("people") orelse return error.UnknownTable;
    const filter_map = try qth.createQueryFilterPayload(allocator, tbl_md, .{});
    defer filter_map.free(allocator);

    var read_req = try app.store_service.prepareQueryRead(readCtx(1), tbl_md.index, qth.fieldsOf(filter_map), null);
    errdefer read_req.deinit(allocator);

    // Make the filter a point lookup on "id" (static stmt path in ReadWorker).
    read_req.filter.predicate.deinit(allocator);
    const conds = try allocator.alloc(query_ast.Condition, 1);
    conds[0] = .{
        .field_index = schema_system.id_field_index,
        .op = .eq,
        .value = .{ .scalar = .{ .doc_id = 123 } },
        .field_type = .doc_id,
        .items_type = null,
    };
    read_req.filter.predicate = .{ .conditions = conds };
    read_req.filter.order_by[0].field_index = schema_system.id_field_index;
    read_req.filter.order_by[0].desc = false;
    read_req.filter.limit = 1;

    try app.store_service.enqueueRead(read_req);

    const send_queue = &(app.test_context.send_queue orelse return error.TestExpectedValue);
    for (0..2000) |_| {
        if (send_queue.popFrom(0)) |entry| {
            defer entry.deinit();
            try testing.expect(std.mem.indexOf(u8, entry.data, "RESPONSE_TOO_LARGE") != null);
            return;
        }
        try testing.io.sleep(.fromNanoseconds(std.time.ns_per_ms), .awake);
    }
    return error.TestExpectedValue;
}

test "StoreService: a failing query reports an error instead of an empty result" {
    const allocator = std.heap.smp_allocator;
    var app: helpers.AppTestContext = undefined;
    try app.init(allocator, "service-query-error", &.{
        .{ .name = "people", .fields = &.{"name"} },
    });
    defer app.deinit();

    const tbl_md = app.schema.table("people") orelse return error.UnknownTable;
    const filter_map = try qth.createQueryFilterPayload(allocator, tbl_md, .{});
    defer filter_map.free(allocator);

    var read_req = try app.store_service.prepareQueryRead(readCtx(1), tbl_md.index, qth.fieldsOf(filter_map), null);
    // An out-of-range sort field makes buildSelectQuery fail inside the reader.
    read_req.filter.order_by[0].field_index = tbl_md.fields.len + 5;
    app.store_service.enqueueRead(read_req) catch |err| {
        read_req.deinit(allocator);
        return err;
    };

    const send_queue = &(app.test_context.send_queue orelse return error.TestExpectedValue);
    for (0..2000) |_| {
        if (send_queue.popFrom(0)) |entry| {
            defer entry.deinit();
            const parsed = try helpers.parseResponse(allocator, entry.data);
            defer if (parsed.code) |code| allocator.free(code);
            try testing.expectEqualStrings("INVALID_MESSAGE", parsed.code orelse return error.TestExpectedValue);
            return;
        }
        try testing.io.sleep(.fromNanoseconds(std.time.ns_per_ms), .awake);
    }
    return error.TestExpectedValue;
}

test "StoreService: validateFieldWrite tests" {
    const allocator = std.heap.smp_allocator;
    var app: helpers.AppTestContext = undefined;
    try app.init(allocator, "store-service-validate", &.{
        .{
            .name = "users",
            .fields = &.{ "name", "age", "active", "tags" },
            .types = &.{ .text, .integer, .boolean, .array },
        },
    });
    defer app.deinit();

    const service = &app.store_service;
    const tbl_md = service.schema.table("users") orelse return error.TestExpectedValue;

    // 1. Immutable fields
    {
        const val = try msgpack.Payload.strToPayload("oops", allocator);
        defer val.free(allocator);
        try testing.expectError(StorageError.ImmutableField, store_service.validateFieldWrite(allocator, tbl_md, tbl_md.fieldIndex("id") orelse unreachable, val));
        try testing.expectError(StorageError.ImmutableField, store_service.validateFieldWrite(allocator, tbl_md, tbl_md.fieldIndex("created_at") orelse unreachable, val));
    }

    // 2. Unknown field
    {
        const val = try msgpack.Payload.strToPayload("oops", allocator);
        defer val.free(allocator);
        try testing.expectError(StorageError.UnknownField, store_service.validateFieldWrite(allocator, tbl_md, 999, val));
    }

    // 3. Type mismatch
    {
        // Expected integer, got string
        const val = try msgpack.Payload.strToPayload("not-an-int", allocator);
        defer val.free(allocator);
        try testing.expectError(error.TypeMismatch, store_service.validateFieldWrite(allocator, tbl_md, tbl_md.fieldIndex("age") orelse unreachable, val));
    }

    // 4. Success case
    {
        const val = msgpack.Payload.intToPayload(25);
        const field = try store_service.validateFieldWrite(allocator, tbl_md, tbl_md.fieldIndex("age") orelse unreachable, val);
        try testing.expectEqualStrings("age", field.name);
        try testing.expectEqual(schema_types.FieldType.integer, field.storage_type);
    }
}

test "StoreService: validateFieldWrite with constraints" {
    const allocator = std.heap.smp_allocator;
    var app: helpers.AppTestContext = undefined;

    const schema_json =
        \\{
        \\  "version":"1.0.0",
        \\  "store":{
        \\    "users":{
        \\      "fields":{
        \\        "status":{"type":"string","enum":["active","idle","away"]},
        \\        "code":{"type":"string","pattern":"^[A-Z]{3}-[0-9]{3}$"},
        \\        "email":{"type":"string","format":"email"},
        \\        "username":{"type":"string","minLength":3,"maxLength":10},
        \\        "age":{"type":"integer","minimum":18,"maximum":120}
        \\      }
        \\    }
        \\  }
        \\}
    ;

    try app.initWithSchemaJSON(allocator, "store-validate-constraints", schema_json);
    defer app.deinit();

    const service = &app.store_service;
    const tbl_md = service.schema.table("users") orelse return error.TestExpectedValue;

    // Status: enum check
    {
        const valid_val = try msgpack.Payload.strToPayload("active", allocator);
        defer valid_val.free(allocator);
        _ = try store_service.validateFieldWrite(allocator, tbl_md, tbl_md.fieldIndex("status") orelse unreachable, valid_val);

        const invalid_val = try msgpack.Payload.strToPayload("banned", allocator);
        defer invalid_val.free(allocator);
        try testing.expectError(error.EnumViolation, store_service.validateFieldWrite(allocator, tbl_md, tbl_md.fieldIndex("status") orelse unreachable, invalid_val));
    }

    // Code: pattern check
    {
        const valid_val = try msgpack.Payload.strToPayload("ABC-123", allocator);
        defer valid_val.free(allocator);
        _ = try store_service.validateFieldWrite(allocator, tbl_md, tbl_md.fieldIndex("code") orelse unreachable, valid_val);

        const invalid_val = try msgpack.Payload.strToPayload("abc-123", allocator);
        defer invalid_val.free(allocator);
        try testing.expectError(error.PatternViolation, store_service.validateFieldWrite(allocator, tbl_md, tbl_md.fieldIndex("code") orelse unreachable, invalid_val));
    }

    // Email: format check
    {
        const valid_val = try msgpack.Payload.strToPayload("alice@example.com", allocator);
        defer valid_val.free(allocator);
        _ = try store_service.validateFieldWrite(allocator, tbl_md, tbl_md.fieldIndex("email") orelse unreachable, valid_val);

        const invalid_val = try msgpack.Payload.strToPayload("not-an-email", allocator);
        defer invalid_val.free(allocator);
        try testing.expectError(error.FormatViolation, store_service.validateFieldWrite(allocator, tbl_md, tbl_md.fieldIndex("email") orelse unreachable, invalid_val));
    }

    // Username: minLength & maxLength check
    {
        const too_short = try msgpack.Payload.strToPayload("ab", allocator);
        defer too_short.free(allocator);
        try testing.expectError(error.LengthViolation, store_service.validateFieldWrite(allocator, tbl_md, tbl_md.fieldIndex("username") orelse unreachable, too_short));

        const valid_val = try msgpack.Payload.strToPayload("alice", allocator);
        defer valid_val.free(allocator);
        _ = try store_service.validateFieldWrite(allocator, tbl_md, tbl_md.fieldIndex("username") orelse unreachable, valid_val);

        const too_long = try msgpack.Payload.strToPayload("this_is_too_long_username", allocator);
        defer too_long.free(allocator);
        try testing.expectError(error.LengthViolation, store_service.validateFieldWrite(allocator, tbl_md, tbl_md.fieldIndex("username") orelse unreachable, too_long));
    }

    // Age: minimum & maximum check
    {
        const too_young = msgpack.Payload.intToPayload(17);
        try testing.expectError(error.RangeViolation, store_service.validateFieldWrite(allocator, tbl_md, tbl_md.fieldIndex("age") orelse unreachable, too_young));

        const valid_val = msgpack.Payload.intToPayload(25);
        _ = try store_service.validateFieldWrite(allocator, tbl_md, tbl_md.fieldIndex("age") orelse unreachable, valid_val);

        const too_old = msgpack.Payload.intToPayload(121);
        try testing.expectError(error.RangeViolation, store_service.validateFieldWrite(allocator, tbl_md, tbl_md.fieldIndex("age") orelse unreachable, too_old));
    }
}

// Batch helpers

/// Build a msgpack batch "set" tuple: [0, path, value]
fn batchSetTuple(
    allocator: std.mem.Allocator,
    table_index: usize,
    id: typed_doc_id.DocId,
    value: msgpack.Payload,
) !msgpack.Payload {
    const path = try documentPath(allocator, table_index, id);
    errdefer path.free(allocator);

    const cloned_value = try value.deepClone(allocator);
    errdefer cloned_value.free(allocator);

    const arr = try allocator.alloc(msgpack.Payload, 3);
    arr[0] = msgpack.Payload.uintToPayload(@backingInt(wire_message_type.StoreBatchOp.set));
    arr[1] = path;
    arr[2] = cloned_value;
    return .{ .arr = arr };
}

fn batchTextSetTuple(
    allocator: std.mem.Allocator,
    table: *const schema_types.Table,
    id: typed_doc_id.DocId,
    field: []const u8,
    value: []const u8,
) !msgpack.Payload {
    const document = try store_helpers.createDocumentMapPayload(allocator, table, .{.{ field, value }});
    defer document.free(allocator);
    return batchSetTuple(allocator, table.index, id, document);
}

/// Build a msgpack batch "remove" tuple: [1, path]
fn batchRemoveTuple(
    allocator: std.mem.Allocator,
    table_index: usize,
    id: typed_doc_id.DocId,
) !msgpack.Payload {
    const path = try documentPath(allocator, table_index, id);
    errdefer path.free(allocator);

    const arr = try allocator.alloc(msgpack.Payload, 2);
    arr[0] = msgpack.Payload.uintToPayload(@backingInt(wire_message_type.StoreBatchOp.remove));
    arr[1] = path;
    return .{ .arr = arr };
}

test "StoreService: batchWrite - multi-set inserts documents atomically" {
    const allocator = std.heap.smp_allocator;
    var app: helpers.AppTestContext = undefined;
    try app.init(allocator, "batch-multi-set", &.{
        .{
            .name = "people",
            .fields = &.{ "name", "age" },
            .types = &.{ .text, .integer },
        },
    });
    defer app.deinit();

    const service = &app.store_service;
    const people = try app.table("people");

    const val1 = try store_helpers.createDocumentMapPayload(allocator, people.metadata, .{
        .{ "name", "Alice" },
        .{ "age", @as(i64, 30) },
    });
    defer val1.free(allocator);

    const val2 = try store_helpers.createDocumentMapPayload(allocator, people.metadata, .{
        .{ "name", "Bob" },
        .{ "age", @as(i64, 25) },
    });
    defer val2.free(allocator);

    const t1 = try batchSetTuple(allocator, app.tableIndex("people"), 1, val1);
    defer t1.free(allocator);
    const t2 = try batchSetTuple(allocator, app.tableIndex("people"), 2, val2);
    defer t2.free(allocator);

    const ops_arr = try allocator.alloc(msgpack.Payload, 2);
    defer allocator.free(ops_arr);
    ops_arr[0] = t1;
    ops_arr[1] = t2;
    const ops_payload = msgpack.Payload{ .arr = ops_arr };

    _ = try service.batchWrite(writeCtx(1), ops_payload);
    try app.storage_engine.flushPendingWrites();

    // Verify both documents exist
    var doc1 = try people.getOne(allocator, 1, 1);
    defer doc1.deinit();
    _ = try doc1.expectFieldString("name", "Alice");
    try testing.expectEqual(@as(i64, 30), try doc1.getFieldInt("age"));

    var doc2 = try people.getOne(allocator, 2, 1);
    defer doc2.deinit();
    _ = try doc2.expectFieldString("name", "Bob");
    try testing.expectEqual(@as(i64, 25), try doc2.getFieldInt("age"));
}

test "StoreService: batchWrite - mixed set and remove" {
    const allocator = std.heap.smp_allocator;
    var app: helpers.AppTestContext = undefined;
    try app.init(allocator, "batch-mixed", &.{
        .{
            .name = "items",
            .fields = &.{"status"},
            .types = &.{.text},
        },
    });
    defer app.deinit();

    const service = &app.store_service;
    const items = try app.table("items");

    // Seed a document to be deleted later
    {
        const val = try store_helpers.createDocumentMapPayload(allocator, items.metadata, .{
            .{ "status", "old" },
        });
        defer val.free(allocator);
        var path = try documentPath(allocator, app.tableIndex("items"), 1);
        defer path.free(allocator);
        try service.setPath(writeCtx(1), path, val, null);
        try app.storage_engine.flushPendingWrites();
    }

    // Batch: remove doc 1, insert doc 2
    const val_new = try store_helpers.createDocumentMapPayload(allocator, items.metadata, .{
        .{ "status", "fresh" },
    });
    defer val_new.free(allocator);

    const rm = try batchRemoveTuple(allocator, app.tableIndex("items"), 1);
    defer rm.free(allocator);
    const set_op = try batchSetTuple(allocator, app.tableIndex("items"), 2, val_new);
    defer set_op.free(allocator);

    const ops_arr = try allocator.alloc(msgpack.Payload, 2);
    defer allocator.free(ops_arr);
    ops_arr[0] = rm;
    ops_arr[1] = set_op;
    const ops_payload = msgpack.Payload{ .arr = ops_arr };

    _ = try service.batchWrite(writeCtx(1), ops_payload);
    try app.storage_engine.flushPendingWrites();

    // Doc 1 should be gone
    const record = try items.readDoc(allocator, 1, 1);
    defer if (record) |r| r.deinit(allocator);
    try testing.expect(record == null);

    // Doc 2 should exist
    var doc2 = try items.getOne(allocator, 2, 1);
    defer doc2.deinit();
    _ = try doc2.expectFieldString("status", "fresh");
}

test "StoreService: batchWrite coalesces transaction changes to first-old and last-new endpoints" {
    const allocator = std.heap.smp_allocator;
    var app: helpers.AppTestContext = undefined;
    try app.init(allocator, "batch-change-coalescing", &.{.{
        .name = "items",
        .fields = &.{"status"},
        .types = &.{.text},
    }});
    defer app.deinit();

    const service = &app.store_service;
    const items = try app.table("items");
    const status_index = items.metadata.fieldIndex("status") orelse return error.TestExpectedValue;

    for ([_]struct { id: typed_doc_id.DocId, status: []const u8 }{
        .{ .id = 1, .status = "seed-1" },
        .{ .id = 3, .status = "seed-3" },
        .{ .id = 4, .status = "seed-4" },
    }) |seed| {
        const value = try store_helpers.createDocumentMapPayload(allocator, items.metadata, .{.{ "status", seed.status }});
        defer value.free(allocator);
        var path = try documentPath(allocator, items.metadata.index, seed.id);
        defer path.free(allocator);
        try service.setPath(writeCtx(1), path, value, null);
    }
    try app.storage_engine.flushPendingWrites();
    const change_queue = &(app.test_context.change_queue orelse return error.TestExpectedValue);
    for (change_queue.shards) |*shard| {
        while (shard.popTimed(0)) |job| {
            var owned = job;
            owned.deinit(app.storage_engine.allocator);
        }
    }

    const ops = try allocator.alloc(msgpack.Payload, 11);
    var initialized_ops: usize = 0;
    defer {
        for (ops[0..initialized_ops]) |op| op.free(allocator);
        allocator.free(ops);
    }
    for (ops, 0..) |*op, index| {
        op.* = switch (index) {
            0 => try batchTextSetTuple(allocator, items.metadata, 1, "status", "middle-1"),
            1 => try batchTextSetTuple(allocator, items.metadata, 2, "status", "middle-2"),
            2 => try batchTextSetTuple(allocator, items.metadata, 3, "status", "middle-3"),
            3 => try batchRemoveTuple(allocator, items.metadata.index, 4),
            4 => try batchTextSetTuple(allocator, items.metadata, 5, "status", "middle-5"),
            5 => try batchTextSetTuple(allocator, items.metadata, 6, "status", "final-6"),
            6 => try batchTextSetTuple(allocator, items.metadata, 1, "status", "final-1"),
            7 => try batchTextSetTuple(allocator, items.metadata, 2, "status", "final-2"),
            8 => try batchRemoveTuple(allocator, items.metadata.index, 3),
            9 => try batchTextSetTuple(allocator, items.metadata, 4, "status", "final-4"),
            10 => try batchRemoveTuple(allocator, items.metadata.index, 5),
            else => unreachable,
        };
        initialized_ops += 1;
    }

    _ = try service.batchWrite(writeCtx(1), .{ .arr = ops });
    try app.storage_engine.flushPendingWrites();

    var seen: [7]bool = @splat(false);
    var change_count: usize = 0;
    for (change_queue.shards) |*shard| {
        while (shard.popTimed(0)) |job| {
            var owned = job;
            defer owned.deinit(app.storage_engine.allocator);
            for (owned.changes) |change| {
                const id: usize = @intCast(change.doc_id);
                try testing.expect(id > 0 and id < seen.len);
                try testing.expect(!seen[id]);
                seen[id] = true;
                change_count += 1;

                switch (id) {
                    1 => {
                        try testing.expectEqualStrings("seed-1", change.old_record.?.values[status_index].scalar.text);
                        try testing.expectEqualStrings("final-1", change.new_record.?.values[status_index].scalar.text);
                    },
                    2 => {
                        try testing.expect(change.old_record == null);
                        try testing.expectEqualStrings("final-2", change.new_record.?.values[status_index].scalar.text);
                    },
                    3 => {
                        try testing.expectEqualStrings("seed-3", change.old_record.?.values[status_index].scalar.text);
                        try testing.expect(change.new_record == null);
                    },
                    4 => {
                        try testing.expectEqualStrings("seed-4", change.old_record.?.values[status_index].scalar.text);
                        try testing.expectEqualStrings("final-4", change.new_record.?.values[status_index].scalar.text);
                    },
                    6 => {
                        try testing.expect(change.old_record == null);
                        try testing.expectEqualStrings("final-6", change.new_record.?.values[status_index].scalar.text);
                    },
                    else => return error.TestUnexpectedResult,
                }
            }
        }
    }
    try testing.expectEqual(@as(usize, 5), change_count);
    try testing.expect(seen[1] and seen[2] and seen[3] and seen[4] and !seen[5] and seen[6]);

    for ([_]struct { id: typed_doc_id.DocId, status: []const u8 }{
        .{ .id = 1, .status = "final-1" },
        .{ .id = 2, .status = "final-2" },
        .{ .id = 4, .status = "final-4" },
        .{ .id = 6, .status = "final-6" },
    }) |expected| {
        var document = try items.getOne(allocator, expected.id, 1);
        defer document.deinit();
        _ = try document.expectFieldString("status", expected.status);
    }
    const record_3 = try items.readDoc(allocator, 3, 1);
    defer if (record_3) |owned| owned.deinit(allocator);
    try testing.expect(record_3 == null);
    const record_5 = try items.readDoc(allocator, 5, 1);
    defer if (record_5) |owned| owned.deinit(allocator);
    try testing.expect(record_5 == null);
}

test "StoreService: batchWrite - empty ops is a no-op" {
    const allocator = std.heap.smp_allocator;
    var app: helpers.AppTestContext = undefined;
    try app.init(allocator, "batch-empty", &.{
        .{ .name = "data", .fields = &.{"val"} },
    });
    defer app.deinit();

    const empty_arr = try allocator.alloc(msgpack.Payload, 0);
    defer allocator.free(empty_arr);
    const ops_payload = msgpack.Payload{ .arr = empty_arr };

    // An empty batch commits nothing, so nothing is enqueued.
    try testing.expect(!try app.store_service.batchWrite(writeCtx(1), ops_payload));
}

test "StoreService: batchWrite - rejects string and unknown op tags" {
    const allocator = std.heap.smp_allocator;
    var app: helpers.AppTestContext = undefined;
    try app.init(allocator, "batch-bad-kind", &.{
        .{ .name = "data", .fields = &.{"val"} },
    });
    defer app.deinit();

    const string_tag = try msgpack.Payload.strToPayload("s", allocator);
    defer string_tag.free(allocator);
    const tags = [_]msgpack.Payload{
        string_tag,
        msgpack.Payload.uintToPayload(3),
        msgpack.Payload.intToPayload(-1),
    };

    for (tags) |tag| {
        var path = try documentPath(allocator, app.tableIndex("data"), 1);
        defer path.free(allocator);

        const tuple_arr = try allocator.alloc(msgpack.Payload, 2);
        defer allocator.free(tuple_arr);
        tuple_arr[0] = tag;
        tuple_arr[1] = path;

        const ops_arr = try allocator.alloc(msgpack.Payload, 1);
        defer allocator.free(ops_arr);
        ops_arr[0] = .{ .arr = tuple_arr };

        try testing.expectError(error.InvalidMessageFormat, app.store_service.batchWrite(writeCtx(1), .{ .arr = ops_arr }));
    }
}

test "StoreService: batchWrite - cleans a valid prefix when a later entry is malformed" {
    const allocator = std.testing.allocator;
    var app: helpers.AppTestContext = undefined;
    try app.init(allocator, "batch-valid-prefix-cleanup", &.{
        .{ .name = "data", .fields = &.{"val"} },
    });
    defer app.deinit();

    const table = try app.table("data");
    const value = try store_helpers.createDocumentMapPayload(allocator, table.metadata, .{
        .{ "val", "not-written" },
    });
    defer value.free(allocator);
    const valid = try batchSetTuple(allocator, app.tableIndex("data"), 1, value);
    defer valid.free(allocator);

    const ops = try allocator.alloc(msgpack.Payload, 2);
    defer allocator.free(ops);
    ops[0] = valid;
    ops[1] = .nil;

    try testing.expectError(error.InvalidMessageFormat, app.store_service.batchWrite(writeCtx(1), .{ .arr = ops }));
    try app.storage_engine.flushPendingWrites();
    const record = try table.readDoc(allocator, 1, 1);
    defer if (record) |owned| owned.deinit(allocator);
    try testing.expect(record == null);
}

test "StoreService: batchWrite - rejects set with missing value" {
    const allocator = std.heap.smp_allocator;
    var app: helpers.AppTestContext = undefined;
    try app.init(allocator, "batch-missing-val", &.{
        .{ .name = "data", .fields = &.{"val"} },
    });
    defer app.deinit();

    // Build a "set" tuple with only 2 elements (missing the value)
    var path = try documentPath(allocator, app.tableIndex("data"), 1);
    defer path.free(allocator);

    const tuple_arr = try allocator.alloc(msgpack.Payload, 2);
    defer allocator.free(tuple_arr);
    tuple_arr[0] = msgpack.Payload.uintToPayload(@backingInt(wire_message_type.StoreBatchOp.set));
    tuple_arr[1] = path;
    const tuple = msgpack.Payload{ .arr = tuple_arr };

    const ops_arr = try allocator.alloc(msgpack.Payload, 1);
    defer allocator.free(ops_arr);
    ops_arr[0] = tuple;
    const ops_payload = msgpack.Payload{ .arr = ops_arr };

    try testing.expectError(error.MissingRequiredFields, app.store_service.batchWrite(writeCtx(1), ops_payload));
}

test "StoreService: batchWrite - rejects unknown table" {
    const allocator = std.heap.smp_allocator;
    var app: helpers.AppTestContext = undefined;
    try app.init(allocator, "batch-unknown-tbl", &.{
        .{ .name = "data", .fields = &.{"val"} },
    });
    defer app.deinit();

    const val = try store_helpers.createDocumentMapPayload(allocator, (try app.table("data")).metadata, .{
        .{ "val", "test" },
    });
    defer val.free(allocator);

    const t = try batchSetTuple(allocator, 999, 1, val);
    defer t.free(allocator);

    const ops_arr = try allocator.alloc(msgpack.Payload, 1);
    defer allocator.free(ops_arr);
    ops_arr[0] = t;
    const ops_payload = msgpack.Payload{ .arr = ops_arr };

    try testing.expectError(StorageError.UnknownTable, app.store_service.batchWrite(writeCtx(1), ops_payload));
}

test "StoreService: batchWrite - rejects non-array payload" {
    const allocator = std.heap.smp_allocator;
    var app: helpers.AppTestContext = undefined;
    try app.init(allocator, "batch-not-array", &.{
        .{ .name = "data", .fields = &.{"val"} },
    });
    defer app.deinit();

    try testing.expectError(error.InvalidMessageFormat, app.store_service.batchWrite(writeCtx(1), .nil));
}

test "StoreService: batchWrite - rejects batch exceeding 500 ops" {
    const allocator = std.heap.smp_allocator;
    var app: helpers.AppTestContext = undefined;
    try app.init(allocator, "batch-too-large", &.{
        .{ .name = "data", .fields = &.{"val"} },
    });
    defer app.deinit();

    // Allocate 501 nil entries: the length check happens before parsing
    const ops_arr = try allocator.alloc(msgpack.Payload, 501);
    defer allocator.free(ops_arr);
    @memset(ops_arr, .nil);
    const ops_payload = msgpack.Payload{ .arr = ops_arr };

    try testing.expectError(error.BatchTooLarge, app.store_service.batchWrite(writeCtx(1), ops_payload));
}

test "StoreService: resolveStoreScope uses global users table by default" {
    const allocator = std.heap.smp_allocator;
    var app: helpers.AppTestContext = undefined;
    try app.init(allocator, "scope-global-users", &.{
        .{ .name = "items", .fields = &.{"name"} },
    });
    defer app.deinit();

    const scope_a = try app.resolveStoreScopeForTest("alpha", "client-a");
    const scope_b = try app.resolveStoreScopeForTest("beta", "client-a");
    const scope_c = try app.resolveStoreScopeForTest("alpha", "client-b");

    try testing.expect(scope_a.namespace_id != scope_b.namespace_id);
    try testing.expectEqual(scope_a.user_doc_id, scope_b.user_doc_id);
    try testing.expect(scope_a.user_doc_id != scope_c.user_doc_id);

    const users = try app.tableMetadata("users");
    const record = try sth.readDoc(allocator, &app.storage_engine, users.index, scope_a.user_doc_id, schema_system.global_namespace_id);
    defer if (record) |r| r.deinit(allocator);
    try testing.expect(record != null);
}

test "StoreService: resolveStoreScope isolates user ids when users is namespaced" {
    const allocator = std.heap.smp_allocator;
    var app: helpers.AppTestContext = undefined;
    const schema_json =
        \\{
        \\  "version": "1.0.0",
        \\  "store": {
        \\    "users": { "namespaced": true, "fields": {} },
        \\    "items": { "fields": { "name": { "type": "string" } } }
        \\  }
        \\}
    ;
    try app.initWithSchemaJSON(allocator, "scope-namespaced-users", schema_json);
    defer app.deinit();

    const scope_a1 = try app.resolveStoreScopeForTest("alpha", "client-a");
    const scope_a2 = try app.resolveStoreScopeForTest("alpha", "client-a");
    const scope_b = try app.resolveStoreScopeForTest("beta", "client-a");

    try testing.expectEqual(scope_a1.namespace_id, scope_a2.namespace_id);
    try testing.expectEqual(scope_a1.user_doc_id, scope_a2.user_doc_id);
    try testing.expect(scope_a1.namespace_id != scope_b.namespace_id);
    try testing.expect(scope_a1.user_doc_id != scope_b.user_doc_id);

    const users = try app.tableMetadata("users");
    const record = try sth.readDoc(allocator, &app.storage_engine, users.index, scope_b.user_doc_id, scope_b.namespace_id);
    defer if (record) |r| r.deinit(allocator);
    try testing.expect(record != null);
}

test "StoreService: two connections with the same identity share one user id" {
    const allocator = std.heap.smp_allocator;
    var app: helpers.AppTestContext = undefined;
    try app.init(allocator, "scope-two-connections", &.{
        .{ .name = "items", .fields = &.{"name"} },
    });
    defer app.deinit();

    const first = try app.resolveStoreScopeForTest("room", "same-user");
    const second = try app.resolveStoreScopeForTest("room", "same-user");

    try testing.expectEqual(first.namespace_id, second.namespace_id);
    try testing.expectEqual(first.user_doc_id, second.user_doc_id);
}

test "Store: closing one connection leaves another connection's scope intact" {
    const allocator = std.heap.smp_allocator;
    var app: helpers.AppTestContext = undefined;
    try app.init(allocator, "scope-multi-conn-close", &.{
        .{ .name = "items", .fields = &.{"name"} },
    });
    defer app.deinit();

    var first = try app.setupMockConnection();
    var second = try app.setupMockConnection();
    const user_id = second.conn.user_doc_id;
    const namespace_id = second.conn.namespace_id;

    first.deinit();

    try testing.expect(second.conn.store_ready);
    try testing.expectEqual(namespace_id, second.conn.namespace_id);
    try testing.expectEqual(user_id, second.conn.user_doc_id);
    second.deinit();
}

test "StoreService: create requires all required fields but update does not" {
    const allocator = std.heap.smp_allocator;
    var app: helpers.AppTestContext = undefined;
    const schema_json =
        \\{
        \\  "version": "1.0.0",
        \\  "store": {
        \\    "items": {
        \\      "required": ["name", "status"],
        \\      "fields": {
        \\        "name": { "type": "string" },
        \\        "status": { "type": "string" },
        \\        "description": { "type": "string" }
        \\      }
        \\    }
        \\  }
        \\}
    ;
    try app.initWithSchemaJSON(allocator, "store-service-required-fields", schema_json);
    defer app.deinit();

    const service = &app.store_service;
    const items = try app.table("items");
    const doc_id: typed_doc_id.DocId = 1;

    // 1. Create without required field 'status' fails in the writer
    {
        const val = try store_helpers.createDocumentMapPayload(allocator, items.metadata, .{
            .{ "name", "Test Item" },
            .{ "description", "Some description" },
        });
        defer val.free(allocator);

        var path = try documentPath(allocator, app.tableIndex("items"), doc_id);
        defer path.free(allocator);

        try service.setPath(writeCtx(1), path, val, null);
        try app.storage_engine.flushPendingWrites();
        try expectNextOutcome(&app, "SCHEMA_VALIDATION_FAILED");

        const record = try items.readDoc(allocator, doc_id, 1);
        defer if (record) |r| r.deinit(allocator);
        try testing.expect(record == null);
    }

    // 2. Create with all required fields should succeed
    {
        const val = try store_helpers.createDocumentMapPayload(allocator, items.metadata, .{
            .{ "name", "Test Item" },
            .{ "status", "active" },
            .{ "description", "Some description" },
        });
        defer val.free(allocator);

        var path = try documentPath(allocator, app.tableIndex("items"), doc_id);
        defer path.free(allocator);

        try service.setPath(writeCtx(1), path, val, null);
        try app.storage_engine.flushPendingWrites();

        // Verify the document was created
        var doc = try items.getOne(allocator, 1, doc_id);
        defer doc.deinit();
        _ = try doc.expectFieldString("name", "Test Item");
        _ = try doc.expectFieldString("status", "active");
        _ = try doc.expectFieldString("description", "Some description");
    }

    // 3. Full document update without required field should succeed
    // because it's an update, not a create
    {
        const val = try store_helpers.createDocumentMapPayload(allocator, items.metadata, .{
            .{ "status", "archived" },
            .{ "description", "Updated description" },
        });
        defer val.free(allocator);

        var path = try documentPath(allocator, app.tableIndex("items"), doc_id);
        defer path.free(allocator);

        try service.setPath(writeCtx(1), path, val, null);
        try app.storage_engine.flushPendingWrites();

        // Verify the update succeeded
        var doc = try items.getOne(allocator, 1, doc_id);
        defer doc.deinit();
        _ = try doc.expectFieldString("status", "archived");
        _ = try doc.expectFieldString("description", "Updated description");
    }
}

fn makePrecondition(
    allocator: std.mem.Allocator,
    field_index: usize,
    op: query_ast.Operator,
    operand: msgpack.Payload,
) !msgpack.Payload {
    const conds = try allocator.alloc(msgpack.Payload, 1);
    const tuple = try allocator.alloc(msgpack.Payload, 3);
    tuple[0] = msgpack.Payload.uintToPayload(field_index);
    tuple[1] = msgpack.Payload.uintToPayload(@backingInt(op));
    tuple[2] = operand;
    conds[0] = .{ .arr = tuple };

    const slots = try allocator.alloc(msgpack.Payload, 2);
    slots[0] = .{ .arr = conds };
    slots[1] = .{ .arr = try allocator.alloc(msgpack.Payload, 0) };
    return .{ .arr = slots };
}

fn makeIncrementOp(
    allocator: std.mem.Allocator,
    path: msgpack.Payload,
    field_index: usize,
    delta: i64,
) !msgpack.Payload {
    const tuple = try allocator.alloc(msgpack.Payload, 4);
    tuple[0] = msgpack.Payload.uintToPayload(@backingInt(wire_message_type.StoreBatchOp.increment));
    tuple[1] = path;
    tuple[2] = msgpack.Payload.uintToPayload(field_index);
    tuple[3] = msgpack.Payload.intToPayload(delta);
    return .{ .arr = tuple };
}

fn freeIncrementOp(allocator: std.mem.Allocator, op: msgpack.Payload) void {
    allocator.free(op.arr);
}

test "StoreService: conditional set applies when the precondition holds" {
    const allocator = std.heap.smp_allocator;
    var app: helpers.AppTestContext = undefined;
    try app.init(allocator, "store-conditional-set", &.{
        .{ .name = "accounts", .fields = &.{"balance"}, .types = &.{.integer} },
    });
    defer app.deinit();

    const service = &app.store_service;
    const accounts = try app.table("accounts");
    const balance_idx = accounts.metadata.fieldIndex("balance") orelse return error.TestExpectedValue;
    const path = try documentPath(allocator, accounts.metadata.index, 1);
    defer path.free(allocator);

    const seed = try store_helpers.createDocumentMapPayload(allocator, accounts.metadata, .{.{ "balance", @as(i64, 10) }});
    defer seed.free(allocator);
    try service.setPath(writeCtx(1), path, seed, null);
    try app.storage_engine.flushPendingWrites();

    var if_payload = try makePrecondition(allocator, balance_idx, .gte, msgpack.Payload.intToPayload(5));
    defer if_payload.free(allocator);

    const value = try store_helpers.createDocumentMapPayload(allocator, accounts.metadata, .{.{ "balance", @as(i64, 7) }});
    defer value.free(allocator);
    try service.setPath(writeCtx(1), path, value, if_payload);
    try app.storage_engine.flushPendingWrites();

    const rec = try sth.readDoc(allocator, &app.storage_engine, accounts.metadata.index, 1, 1);
    defer if (rec) |r| r.deinit(allocator);
    try testing.expectEqual(@as(i64, 7), rec.?.values[balance_idx].scalar.integer);
}

test "StoreService: conditional set never creates a missing document" {
    const allocator = std.heap.smp_allocator;
    var app: helpers.AppTestContext = undefined;
    try app.init(allocator, "store-conditional-no-create", &.{
        .{ .name = "accounts", .fields = &.{"balance"}, .types = &.{.integer} },
    });
    defer app.deinit();

    const service = &app.store_service;
    const accounts = try app.table("accounts");
    const balance_idx = accounts.metadata.fieldIndex("balance") orelse return error.TestExpectedValue;
    const path = try documentPath(allocator, accounts.metadata.index, 1);
    defer path.free(allocator);

    var if_payload = try makePrecondition(allocator, balance_idx, .gte, msgpack.Payload.intToPayload(0));
    defer if_payload.free(allocator);

    const value = try store_helpers.createDocumentMapPayload(allocator, accounts.metadata, .{.{ "balance", @as(i64, 7) }});
    defer value.free(allocator);
    try service.setPath(writeCtx(1), path, value, if_payload);
    try app.storage_engine.flushPendingWrites();

    const rec = try sth.readDoc(allocator, &app.storage_engine, accounts.metadata.index, 1, 1);
    defer if (rec) |r| r.deinit(allocator);
    try testing.expect(rec == null);
}

test "StoreService: batch increment op applies" {
    const allocator = std.heap.smp_allocator;
    var app: helpers.AppTestContext = undefined;
    try app.init(allocator, "store-increment-batch", &.{
        .{ .name = "accounts", .fields = &.{"balance"}, .types = &.{.integer} },
    });
    defer app.deinit();

    const service = &app.store_service;
    const accounts = try app.table("accounts");
    const balance_idx = accounts.metadata.fieldIndex("balance") orelse return error.TestExpectedValue;
    const path = try documentPath(allocator, accounts.metadata.index, 1);
    defer path.free(allocator);

    const seed = try store_helpers.createDocumentMapPayload(allocator, accounts.metadata, .{.{ "balance", @as(i64, 10) }});
    defer seed.free(allocator);
    try service.setPath(writeCtx(1), path, seed, null);
    try app.storage_engine.flushPendingWrites();

    const inc_op = try makeIncrementOp(allocator, path, balance_idx, -5);
    defer freeIncrementOp(allocator, inc_op);
    const ops = try allocator.alloc(msgpack.Payload, 1);
    defer allocator.free(ops);
    ops[0] = inc_op;

    _ = try service.batchWrite(writeCtx(1), .{ .arr = ops });
    try app.storage_engine.flushPendingWrites();

    const rec = try sth.readDoc(allocator, &app.storage_engine, accounts.metadata.index, 1, 1);
    defer if (rec) |r| r.deinit(allocator);
    try testing.expectEqual(@as(i64, 5), rec.?.values[balance_idx].scalar.integer);
}

test "StoreService: increment on a non-integer field is rejected" {
    const allocator = std.heap.smp_allocator;
    var app: helpers.AppTestContext = undefined;
    try app.init(allocator, "store-increment-type", &.{
        .{ .name = "accounts", .fields = &.{ "name", "balance" }, .types = &.{ .text, .integer } },
    });
    defer app.deinit();

    const service = &app.store_service;
    const accounts = try app.table("accounts");
    const name_idx = accounts.metadata.fieldIndex("name") orelse return error.TestExpectedValue;
    const path = try documentPath(allocator, accounts.metadata.index, 1);
    defer path.free(allocator);

    const inc_op = try makeIncrementOp(allocator, path, name_idx, 1);
    defer freeIncrementOp(allocator, inc_op);
    const ops = try allocator.alloc(msgpack.Payload, 1);
    defer allocator.free(ops);
    ops[0] = inc_op;

    try testing.expectError(StorageError.TypeMismatch, service.batchWrite(writeCtx(1), .{ .arr = ops }));
}

test "StoreService: increment on enum and unique fields is rejected" {
    const allocator = std.heap.smp_allocator;
    var app: helpers.AppTestContext = undefined;
    const schema_json =
        \\{
        \\  "version": "1.0.0",
        \\  "store": {
        \\    "accounts": {
        \\      "fields": {
        \\        "status": { "type": "integer", "enum": [1, 2] },
        \\        "seat": { "type": "integer" }
        \\      },
        \\      "unique": [["seat"]]
        \\    }
        \\  }
        \\}
    ;
    try app.initWithSchemaJSON(allocator, "store-increment-constraints", schema_json);
    defer app.deinit();

    const service = &app.store_service;
    const accounts = app.schema.table("accounts") orelse return error.TestExpectedValue;
    const path = try documentPath(allocator, accounts.index, 1);
    defer path.free(allocator);

    inline for (.{ "status", "seat" }) |field_name| {
        const field_idx = accounts.fieldIndex(field_name) orelse return error.TestExpectedValue;
        const inc_op = try makeIncrementOp(allocator, path, field_idx, 1);
        defer freeIncrementOp(allocator, inc_op);
        const ops = try allocator.alloc(msgpack.Payload, 1);
        defer allocator.free(ops);
        ops[0] = inc_op;
        try testing.expectError(StorageError.IncrementNotSupported, service.batchWrite(writeCtx(1), .{ .arr = ops }));
    }
}

test "StoreService: conditional write on an unreadable row returns PermissionDenied" {
    const allocator = std.heap.smp_allocator;
    var app: helpers.AppTestContext = undefined;
    const schema_json =
        \\{
        \\  "version": "1.0.0",
        \\  "store": {
        \\    "items": { "fields": { "val": { "type": "string" } } }
        \\  }
        \\}
    ;
    try app.initWithSchemaJSON(allocator, "store-conditional-read-guard", schema_json);
    defer app.deinit();

    const auth_json =
        \\{
        \\  "namespaces": [
        \\    { "pattern": "public", "storeFilter": true, "presenceRead": true, "presenceWrite": true }
        \\  ],
        \\  "store": [
        \\    { "collection": "items", "read": { "$doc.owner_id": { "eq": "$session.userId" } }, "write": true }
        \\  ]
        \\}
    ;
    const new_auth = try authorization_parse.initFromJson(allocator, auth_json, &app.schema, .{});
    app.auth_config.deinit();
    app.auth_config = new_auth;

    const service = &app.store_service;
    const items = app.schema.table("items") orelse return error.TestExpectedValue;
    const val_idx = items.fieldIndex("val") orelse return error.TestExpectedValue;
    const path = try documentPath(allocator, items.index, 1);
    defer path.free(allocator);

    // Seed an unreadable row: owner 999, while the session user is 0.
    const seed = [_]sth.ColumnValue{.{ .index = val_idx, .value = .{ .scalar = .{ .text = "original" } } }};
    try sth.enqueueUpsert(&app.storage_engine, items.index, 1, 1, 999, &seed, null, null);
    try app.storage_engine.flushPendingWrites();

    var if_payload = try makePrecondition(allocator, val_idx, .eq, try msgpack.Payload.strToPayload("different", allocator));
    defer if_payload.free(allocator);
    const value = try store_helpers.createDocumentMapPayload(allocator, items, .{.{ "val", "updated" }});
    defer value.free(allocator);

    var ctx = writeCtx(1);
    ctx.request.user_doc_id = typed_doc_id.zero;
    try service.setPath(ctx, path, value, if_payload);
    try app.storage_engine.flushPendingWrites();

    var saw_permission_denied = false;
    const send_queue = &(app.test_context.send_queue orelse return error.TestExpectedValue);
    while (send_queue.popFrom(0)) |entry| {
        var owned = entry;
        defer owned.deinit();
        if (std.mem.indexOf(u8, owned.data, "PERMISSION_DENIED") != null) saw_permission_denied = true;
        try testing.expect(std.mem.indexOf(u8, owned.data, "PRECONDITION_FAILED") == null);
    }
    try testing.expect(saw_permission_denied);

    const rec = try sth.readDoc(allocator, &app.storage_engine, items.index, 1, 1);
    defer if (rec) |r| r.deinit(allocator);
    try testing.expectEqualStrings("original", rec.?.values[val_idx].scalar.text);
}

fn replaceAuthConfig(app: *helpers.AppTestContext, allocator: std.mem.Allocator, auth_json: []const u8) !void {
    const new_auth = try authorization_parse.initFromJson(allocator, auth_json, &app.schema, .{});
    app.auth_config.deinit();
    app.auth_config = new_auth;
}

test "StoreService: increment is rejected when the write rule references $value" {
    const allocator = std.heap.smp_allocator;
    var app: helpers.AppTestContext = undefined;
    try app.init(allocator, "store-increment-value-auth", &.{
        .{ .name = "accounts", .fields = &.{"balance"}, .types = &.{.integer} },
    });
    defer app.deinit();

    const auth_json =
        \\{
        \\  "namespaces": [
        \\    { "pattern": "public", "storeFilter": true, "presenceRead": true, "presenceWrite": true }
        \\  ],
        \\  "store": [
        \\    { "collection": "accounts", "read": true, "write": { "$value.balance": { "gte": 0 } } }
        \\  ]
        \\}
    ;
    try replaceAuthConfig(&app, allocator, auth_json);

    const service = &app.store_service;
    const accounts = try app.table("accounts");
    const balance_idx = accounts.metadata.fieldIndex("balance") orelse return error.TestExpectedValue;
    const path = try documentPath(allocator, accounts.metadata.index, 1);
    defer path.free(allocator);

    const inc_op = try makeIncrementOp(allocator, path, balance_idx, -1);
    defer freeIncrementOp(allocator, inc_op);
    const ops = try allocator.alloc(msgpack.Payload, 1);
    defer allocator.free(ops);
    ops[0] = inc_op;

    try testing.expectError(
        StorageError.IncrementValueAuthUnsupported,
        service.batchWrite(writeCtx(1), .{ .arr = ops }),
    );
}

test "StoreService: increment remains allowed with a $doc-only write rule" {
    const allocator = std.heap.smp_allocator;
    var app: helpers.AppTestContext = undefined;
    try app.init(allocator, "store-increment-doc-auth", &.{
        .{ .name = "accounts", .fields = &.{"balance"}, .types = &.{.integer} },
    });
    defer app.deinit();

    const auth_json =
        \\{
        \\  "namespaces": [
        \\    { "pattern": "public", "storeFilter": true, "presenceRead": true, "presenceWrite": true }
        \\  ],
        \\  "store": [
        \\    { "collection": "accounts", "read": true, "write": { "$doc.owner_id": { "eq": "$session.userId" } } }
        \\  ]
        \\}
    ;
    try replaceAuthConfig(&app, allocator, auth_json);

    const service = &app.store_service;
    const accounts = try app.table("accounts");
    const balance_idx = accounts.metadata.fieldIndex("balance") orelse return error.TestExpectedValue;
    const path = try documentPath(allocator, accounts.metadata.index, 1);
    defer path.free(allocator);

    const seed = [_]sth.ColumnValue{.{ .index = balance_idx, .value = .{ .scalar = .{ .integer = 10 } } }};
    try sth.enqueueUpsert(&app.storage_engine, accounts.metadata.index, 1, 1, 0, &seed, null, null);
    try app.storage_engine.flushPendingWrites();

    const inc_op = try makeIncrementOp(allocator, path, balance_idx, -3);
    defer freeIncrementOp(allocator, inc_op);
    const ops = try allocator.alloc(msgpack.Payload, 1);
    defer allocator.free(ops);
    ops[0] = inc_op;

    _ = try service.batchWrite(writeCtx(1), .{ .arr = ops });
    try app.storage_engine.flushPendingWrites();

    const rec = try sth.readDoc(allocator, &app.storage_engine, accounts.metadata.index, 1, 1);
    defer if (rec) |r| r.deinit(allocator);
    try testing.expectEqual(@as(i64, 7), rec.?.values[balance_idx].scalar.integer);
}

test "StoreService: write column order is canonicalized for the statement cache" {
    const allocator = std.heap.smp_allocator;
    var app: helpers.AppTestContext = undefined;
    try app.init(allocator, "store-service-write-column-order", &.{
        .{
            .name = "items",
            .fields = &.{ "a", "b", "c" },
            .types = &.{ .text, .text, .text },
        },
    });
    defer app.deinit();

    const items = try app.table("items");
    const cache = &app.storage_engine.write_worker.stmt_cache;

    var path = try documentPath(allocator, app.tableIndex("items"), 1);
    defer path.free(allocator);

    const forward = try store_helpers.createDocumentMapPayload(allocator, items.metadata, .{
        .{ "a", "1" },
        .{ "b", "2" },
        .{ "c", "3" },
    });
    defer forward.free(allocator);

    // Seed the document so both sets below take the update path.
    try app.store_service.setPath(writeCtx(1), path, forward, null);
    try app.storage_engine.flushPendingWrites();

    const before = cache.count;
    const reverse = try store_helpers.createDocumentMapPayload(allocator, items.metadata, .{
        .{ "c", "3" },
        .{ "b", "2" },
        .{ "a", "1" },
    });
    defer reverse.free(allocator);

    try app.store_service.setPath(writeCtx(1), path, forward, null);
    try app.storage_engine.flushPendingWrites();
    try app.store_service.setPath(writeCtx(1), path, reverse, null);
    try app.storage_engine.flushPendingWrites();

    try testing.expectEqual(before + 1, cache.count);

    var doc = try items.getOne(allocator, 1, 1);
    defer doc.deinit();
    _ = try doc.expectFieldString("a", "1");
    _ = try doc.expectFieldString("b", "2");
    _ = try doc.expectFieldString("c", "3");
}
