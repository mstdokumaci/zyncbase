const std = @import("std");

const sqlite = @import("sqlite");

const mh = @import("msgpack_test_helpers.zig");
const msgpack = @import("msgpack_utils.zig");
const query_ast = @import("query/ast.zig");
const schema_system = @import("schema/system.zig");
const schema_helpers = @import("schema/test_helpers.zig");
const schema_types = @import("schema/types.zig");
const filter_sql = @import("storage_engine/filter_sql.zig");
const reader_mod = @import("storage_engine/reader.zig");
const sql = @import("storage_engine/sql.zig");
const typed_codec = @import("typed/codec.zig");
const typed_doc_id = @import("typed/doc_id.zig");
const tth = @import("typed/test_helpers.zig");
const typed = @import("typed/types.zig");
const ColumnValue = @import("storage_engine.zig").ColumnValue;

const testing = std.testing;
const Value = typed.Value;

test "storage SQL builders quote identifiers" {
    const allocator = std.heap.smp_allocator;
    const fields = [_]schema_types.Field{schema_helpers.makeField("from", .text)};
    const table = schema_helpers.makeTable("select", &fields);
    var tables = [_]schema_types.Table{table};
    var schema = try schema_helpers.initSchemaFromTables(allocator, "1.0.0", &tables);
    defer schema.deinit();
    const table_metadata = schema.table("select") orelse return error.TestExpectedValue;

    const columns = [_]ColumnValue{
        .{ .index = schema_system.first_user_field_index, .value = undefined },
    };

    const insert_sql = try sql.buildUpsertDocumentSql(allocator, table_metadata, &columns, null);
    defer allocator.free(insert_sql);
    try std.testing.expect(std.mem.indexOf(u8, insert_sql, "INSERT INTO \"select\" (\"id\", \"namespace_id\", \"owner_id\", \"from\", \"created_at\", \"updated_at\")") != null);
    try std.testing.expect(std.mem.indexOf(u8, insert_sql, "\"from\" = excluded.\"from\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, insert_sql, "\"select\".\"namespace_id\" = excluded.\"namespace_id\"") != null);
}

test "filter SQL render cleans up all allocation failures" {
    try std.testing.checkAllAllocationFailures(std.heap.smp_allocator, renderFilterSqlForAllocationTest, .{});
}

fn renderFilterSqlForAllocationTest(allocator: std.mem.Allocator) !void {
    const fields = [_]schema_types.Field{schema_helpers.makeField("name", .text)};
    const table = schema_helpers.makeTable("people", &fields);
    var tables = [_]schema_types.Table{table};
    var schema = try schema_helpers.initSchemaFromTables(allocator, "1.0.0", &tables);
    defer schema.deinit();
    const table_metadata = schema.table("people") orelse return error.TestExpectedValue;
    const name_index = table_metadata.fieldIndex("name") orelse return error.TestExpectedValue;

    const conds = try allocator.alloc(query_ast.Condition, 2);
    for (conds) |*cond| {
        cond.* = .{
            .field_index = 0,
            .op = .eq,
            .value = null,
            .field_type = .text,
            .items_type = null,
        };
    }
    var predicate = query_ast.FilterPredicate{ .conditions = conds };
    var predicate_owned = true;
    errdefer if (predicate_owned) predicate.deinit(allocator);

    const eq_text = try allocator.dupe(u8, "ada");
    conds[0] = .{
        .field_index = name_index,
        .op = .eq,
        .value = .{ .scalar = .{ .text = eq_text } },
        .field_type = .text,
        .items_type = null,
    };

    const prefix_text = try allocator.dupe(u8, "a_%");
    conds[1] = .{
        .field_index = name_index,
        .op = .startsWith,
        .value = .{ .scalar = .{ .text = prefix_text } },
        .field_type = .text,
        .items_type = null,
    };

    var rendered = (try filter_sql.renderAndClause(allocator, table_metadata, &predicate)) orelse return error.TestExpectedValue;
    defer rendered.deinit(allocator);
    defer predicate.deinit(allocator);
    predicate_owned = false;

    try std.testing.expect(rendered.sql.len > 0);
    try std.testing.expectEqual(@as(usize, 2), rendered.values.len);
}

test "Value: payload -> sqlite column -> payload roundtrip" {
    var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const roundtripToPayload = struct {
        fn do(alloc: std.mem.Allocator, tv: Value) !msgpack.Payload {
            var out_list = std.Io.Writer.Allocating.init(alloc);
            defer out_list.deinit();
            try typed_codec.writeMsgPack(tv, &out_list.writer);
            var reader: std.Io.Reader = .fixed(out_list.written());
            const decoded = try msgpack.decode(alloc, &reader);
            return decoded;
        }
    }.do;

    var db = try sqlite.Db.init(.{
        .mode = sqlite.Db.Mode{ .Memory = {} },
        .open_flags = .{ .write = true },
        .threading_mode = .MultiThread,
    });
    defer db.deinit();

    try db.exec("CREATE TABLE test (id BLOB NOT NULL CHECK(length(id) = 16), int_val INTEGER, real_val REAL, text_val TEXT, bool_val INTEGER, arr_val TEXT, PRIMARY KEY (id))", .{}, .{});

    var insert_stmt_opt: ?*sqlite.c.sqlite3_stmt = null;
    const insert_sql = "INSERT INTO test (id, int_val, real_val, text_val, bool_val, arr_val) VALUES (?, ?, ?, ?, ?, ?)";
    try testing.expectEqual(@as(c_int, sqlite.c.SQLITE_OK), sqlite.c.sqlite3_prepare_v2(db.db, insert_sql, -1, &insert_stmt_opt, null));
    const insert_stmt = insert_stmt_opt orelse return error.TestUnexpectedResult;
    defer _ = sqlite.c.sqlite3_finalize(insert_stmt);

    const int_payload = msgpack.Payload{ .int = -42 };
    const real_payload = msgpack.Payload{ .float = 3.14 };
    const text_payload = try mh.anyToPayload(allocator, "hello sqlite");
    const bool_payload = msgpack.Payload{ .bool = true };
    var array_payload_items = [_]msgpack.Payload{ .{ .int = 10 }, .{ .int = 20 } };
    const arr_payload = msgpack.Payload{ .arr = array_payload_items[0..] };
    const doc_id_value: u128 = 0x00112233445566778899aabbccddeeff;

    const tv_int = try typed_codec.fromPayload(allocator, .integer, null, int_payload);
    const tv_real = try typed_codec.fromPayload(allocator, .real, null, real_payload);
    const tv_text = try typed_codec.fromPayload(allocator, .text, null, text_payload);
    const tv_bool = try typed_codec.fromPayload(allocator, .boolean, null, bool_payload);
    const tv_arr = try typed_codec.fromPayload(allocator, .array, .integer, arr_payload);
    const tv_doc_id = Value{ .scalar = .{ .doc_id = doc_id_value } };

    var json_buf = sql.JsonBuf.init(allocator);
    defer json_buf.deinit();

    try sql.bindValue(tv_doc_id, &db, insert_stmt, 1, &json_buf);
    try sql.bindValue(tv_int, &db, insert_stmt, 2, &json_buf);
    try sql.bindValue(tv_real, &db, insert_stmt, 3, &json_buf);
    try sql.bindValue(tv_text, &db, insert_stmt, 4, &json_buf);
    try sql.bindValue(tv_bool, &db, insert_stmt, 5, &json_buf);
    try sql.bindValue(tv_arr, &db, insert_stmt, 6, &json_buf);

    try testing.expectEqual(@as(c_int, sqlite.c.SQLITE_DONE), sqlite.c.sqlite3_step(insert_stmt));

    var select_stmt_opt: ?*sqlite.c.sqlite3_stmt = null;
    const select_sql = "SELECT id, int_val, real_val, text_val, bool_val, arr_val FROM test LIMIT 1";
    try testing.expectEqual(@as(c_int, sqlite.c.SQLITE_OK), sqlite.c.sqlite3_prepare_v2(db.db, select_sql, -1, &select_stmt_opt, null));
    const select_stmt = select_stmt_opt orelse return error.TestUnexpectedResult;
    defer _ = sqlite.c.sqlite3_finalize(select_stmt);

    try testing.expectEqual(@as(c_int, sqlite.c.SQLITE_ROW), sqlite.c.sqlite3_step(select_stmt));

    const doc_id_f = schema_helpers.makeField("id", .doc_id);
    const read_tv_doc_id = try sql.typedValueFromColumn(allocator, select_stmt, 0, doc_id_f);
    const int_f = schema_helpers.makeField("int_val", .integer);
    const read_tv_int = try sql.typedValueFromColumn(allocator, select_stmt, 1, int_f);
    const real_f = schema_helpers.makeField("real_val", .real);
    const read_tv_real = try sql.typedValueFromColumn(allocator, select_stmt, 2, real_f);
    const text_f = schema_helpers.makeField("text_val", .text);
    const read_tv_text = try sql.typedValueFromColumn(allocator, select_stmt, 3, text_f);
    const bool_f = schema_helpers.makeField("bool_val", .boolean);
    const read_tv_bool = try sql.typedValueFromColumn(allocator, select_stmt, 4, bool_f);
    var arr_f = schema_helpers.makeField("arr_val", .array);
    arr_f.items_type = .integer;
    const read_tv_arr = try sql.typedValueFromColumn(allocator, select_stmt, 5, arr_f);

    const final_int_payload = try roundtripToPayload(allocator, read_tv_int);
    const final_real_payload = try roundtripToPayload(allocator, read_tv_real);
    const final_text_payload = try roundtripToPayload(allocator, read_tv_text);
    const final_bool_payload = try roundtripToPayload(allocator, read_tv_bool);
    const final_arr_payload = try roundtripToPayload(allocator, read_tv_arr);
    const final_doc_id_payload = try roundtripToPayload(allocator, read_tv_doc_id);

    try testing.expectEqual(@as(i64, -42), final_int_payload.int);
    try testing.expectEqual(@as(f64, 3.14), final_real_payload.float);
    try testing.expectEqualStrings("hello sqlite", final_text_payload.str.value());
    try testing.expectEqual(true, final_bool_payload.bool);

    try testing.expect(final_arr_payload == .arr);
    try testing.expectEqual(@as(usize, 2), final_arr_payload.arr.len);
    try testing.expectEqual(@as(u64, 10), final_arr_payload.arr[0].uint);
    try testing.expectEqual(@as(u64, 20), final_arr_payload.arr[1].uint);

    try testing.expect(final_doc_id_payload == .bin);
    const expected_doc_id_bytes = typed_doc_id.toBytes(doc_id_value);
    try testing.expectEqualSlices(u8, &expected_doc_id_bytes, final_doc_id_payload.bin.value());
}

fn makePriorityCursorFilter(
    allocator: std.mem.Allocator,
    priority_index: usize,
    created_at_index: usize,
    priority_value: i64,
    created_at_value: i64,
) !query_ast.QueryFilter {
    const order_by = try allocator.alloc(query_ast.SortDescriptor, 2);
    errdefer allocator.free(order_by);
    order_by[0] = .{ .field_index = priority_index, .desc = true };
    order_by[1] = .{ .field_index = created_at_index, .desc = false };

    const cursor_values = try allocator.alloc(Value, 2);
    errdefer allocator.free(cursor_values);
    cursor_values[0] = .{ .scalar = .{ .integer = priority_value } };
    cursor_values[1] = .{ .scalar = .{ .integer = created_at_value } };

    return .{
        .order_by = order_by,
        .limit = 2,
        .after = .{ .values = cursor_values },
    };
}

// Control for the REPREPARE guard below: a bound LIMIT does reprepare.
test "bound LIMIT reprepares a reused statement (reprepare counter control)" {
    var db = try sqlite.Db.init(.{
        .mode = sqlite.Db.Mode{ .Memory = {} },
        .open_flags = .{ .write = true },
        .threading_mode = .MultiThread,
    });
    defer db.deinit();

    try db.exec("CREATE TABLE t (a INTEGER NOT NULL)", .{}, .{});
    try db.exec("INSERT INTO t VALUES (1), (2), (3)", .{}, .{});

    var stmt_opt: ?*sqlite.c.sqlite3_stmt = null;
    try testing.expectEqual(@as(c_int, sqlite.c.SQLITE_OK), sqlite.c.sqlite3_prepare_v2(db.db, "SELECT a FROM t ORDER BY a LIMIT ?", -1, &stmt_opt, null));
    const stmt = stmt_opt orelse return error.TestUnexpectedResult;
    defer _ = sqlite.c.sqlite3_finalize(stmt);

    _ = sqlite.c.sqlite3_stmt_status(stmt, sqlite.c.SQLITE_STMTSTATUS_REPREPARE, 1);
    for ([_]i64{ 2, 3 }) |limit| {
        _ = sqlite.c.sqlite3_reset(stmt);
        _ = sqlite.c.sqlite3_clear_bindings(stmt);
        try testing.expectEqual(@as(c_int, sqlite.c.SQLITE_OK), sqlite.c.sqlite3_bind_int64(stmt, 1, limit));
        while (sqlite.c.sqlite3_step(stmt) == sqlite.c.SQLITE_ROW) {}
    }
    try testing.expect(sqlite.c.sqlite3_stmt_status(stmt, sqlite.c.SQLITE_STMTSTATUS_REPREPARE, 0) > 0);
}

// Rebinding different cursor values must not reprepare a cached statement.
test "cursor query binds do not reprepare a reused statement" {
    const allocator = std.testing.allocator;

    var priority_field = schema_helpers.makeField("priority", .integer);
    priority_field.required = false;
    const fields = [_]schema_types.Field{priority_field};
    const table = schema_helpers.makeTable("items", &fields);
    var tables = [_]schema_types.Table{table};
    var schema = try schema_helpers.initSchemaFromTables(allocator, "1.0.0", &tables);
    defer schema.deinit();
    const table_metadata = schema.table("items") orelse return error.TestExpectedValue;

    var db = try sqlite.Db.init(.{
        .mode = sqlite.Db.Mode{ .Memory = {} },
        .open_flags = .{ .write = true },
        .threading_mode = .MultiThread,
    });
    defer db.deinit();

    try db.exec(
        \\CREATE TABLE "items" ("id" BLOB NOT NULL CHECK(length("id") = 16), "namespace_id" INTEGER NOT NULL, "owner_id" BLOB NOT NULL CHECK(length("owner_id") = 16), "priority" INTEGER, "created_at" INTEGER NOT NULL, "updated_at" INTEGER NOT NULL, PRIMARY KEY ("id")) STRICT
    , .{}, .{});
    try db.exec(
        \\INSERT INTO "items" VALUES
        \\ (x'00000000000000000000000000000001', 7, zeroblob(16), 10, 1000, 1000),
        \\ (x'00000000000000000000000000000002', 7, zeroblob(16), 20, 2000, 2000),
        \\ (x'00000000000000000000000000000003', 7, zeroblob(16), NULL, 3000, 3000),
        \\ (x'00000000000000000000000000000004', 7, zeroblob(16), 5, 4000, 4000)
    , .{}, .{});

    const priority_index = table_metadata.fieldIndex("priority") orelse return error.TestExpectedValue;
    const created_at_index = table_metadata.fieldIndex("created_at") orelse return error.TestExpectedValue;

    var filter_a = try makePriorityCursorFilter(allocator, priority_index, created_at_index, 51, 1000);
    defer filter_a.deinit(allocator);
    var filter_b = try makePriorityCursorFilter(allocator, priority_index, created_at_index, 9, 500);
    defer filter_b.deinit(allocator);

    const query_a = try reader_mod.buildSelectQuery(allocator, table_metadata, 7, &filter_a);
    defer query_a.deinit(allocator);
    const query_b = try reader_mod.buildSelectQuery(allocator, table_metadata, 7, &filter_b);
    defer query_b.deinit(allocator);
    try testing.expectEqualStrings(query_a.sql, query_b.sql);

    var dynamic = try db.prepareDynamic(query_a.sql);
    defer dynamic.deinit();
    const stmt = dynamic.stmt;

    var json_buf = sql.JsonBuf.init(allocator);
    defer json_buf.deinit();

    _ = sqlite.c.sqlite3_stmt_status(stmt, sqlite.c.SQLITE_STMTSTATUS_REPREPARE, 1);

    {
        const res = try reader_mod.execQuery(allocator, &db, stmt, query_a.values, table_metadata.index, table_metadata, filter_a.limit, filter_a.order_by, &json_buf, 0);
        defer {
            for (res.records) |record| record.deinit(allocator);
            allocator.free(res.records);
            if (res.next_cursor_str) |cursor| allocator.free(cursor);
        }
        try testing.expectEqual(@as(usize, 2), res.records.len);
    }

    // Mirror ManagedStmt.release between cached-statement runs.
    _ = sqlite.c.sqlite3_reset(stmt);
    _ = sqlite.c.sqlite3_clear_bindings(stmt);

    {
        const res = try reader_mod.execQuery(allocator, &db, stmt, query_b.values, table_metadata.index, table_metadata, filter_b.limit, filter_b.order_by, &json_buf, 0);
        defer {
            for (res.records) |record| record.deinit(allocator);
            allocator.free(res.records);
            if (res.next_cursor_str) |cursor| allocator.free(cursor);
        }
        try testing.expectEqual(@as(usize, 2), res.records.len);
    }

    try testing.expectEqual(@as(c_int, 0), sqlite.c.sqlite3_stmt_status(stmt, sqlite.c.SQLITE_STMTSTATUS_REPREPARE, 0));
}

fn makeBinaryArrayForTest(allocator: std.mem.Allocator, chunks: []const []const u8) !Value {
    const items = try allocator.alloc(typed.ScalarValue, chunks.len);
    var initialized: usize = 0;
    errdefer {
        for (items[0..initialized]) |item| item.deinit(allocator);
        allocator.free(items);
    }
    for (chunks, 0..) |chunk, i| {
        items[i] = .{ .binary = try allocator.dupe(u8, chunk) };
        initialized += 1;
    }
    return .{ .array = items };
}

test "typedValueFromColumn decodes JSONB-stored arrays" {
    const allocator = testing.allocator;

    var db = try sqlite.Db.init(.{
        .mode = sqlite.Db.Mode{ .Memory = {} },
        .open_flags = .{ .write = true },
        .threading_mode = .MultiThread,
    });
    defer db.deinit();

    try db.exec("CREATE TABLE t (tags BLOB, ids BLOB, bs BLOB)", .{}, .{});

    var tags_scalars = [_]typed.ScalarValue{ .{ .text = "alpha" }, .{ .text = "beta" } };
    var tags_val = try tth.valArray(allocator, &tags_scalars);
    defer tags_val.deinit(allocator);

    const ids_items = try allocator.alloc(typed.ScalarValue, 2);
    ids_items[0] = .{ .doc_id = 1 };
    ids_items[1] = .{ .doc_id = 2 };
    var ids_val = Value{ .array = ids_items };
    defer ids_val.deinit(allocator);

    var bs_val = try makeBinaryArrayForTest(allocator, &.{ "\x00\x01", "\xfe\xff" });
    defer bs_val.deinit(allocator);

    var json_buf = sql.JsonBuf.init(allocator);
    defer json_buf.deinit();

    var insert_stmt_opt: ?*sqlite.c.sqlite3_stmt = null;
    const insert_sql = "INSERT INTO t (tags, ids, bs) VALUES (jsonb(?), jsonb(?), jsonb(?))";
    try testing.expectEqual(@as(c_int, sqlite.c.SQLITE_OK), sqlite.c.sqlite3_prepare_v2(db.db, insert_sql, -1, &insert_stmt_opt, null));
    const insert_stmt = insert_stmt_opt orelse return error.TestUnexpectedResult;
    defer _ = sqlite.c.sqlite3_finalize(insert_stmt);
    try sql.bindValue(tags_val, &db, insert_stmt, 1, &json_buf);
    try sql.bindValue(ids_val, &db, insert_stmt, 2, &json_buf);
    try sql.bindValue(bs_val, &db, insert_stmt, 3, &json_buf);
    try testing.expectEqual(@as(c_int, sqlite.c.SQLITE_DONE), sqlite.c.sqlite3_step(insert_stmt));

    var select_stmt_opt: ?*sqlite.c.sqlite3_stmt = null;
    const select_sql = "SELECT json(tags), json(ids), json(bs) FROM t";
    try testing.expectEqual(@as(c_int, sqlite.c.SQLITE_OK), sqlite.c.sqlite3_prepare_v2(db.db, select_sql, -1, &select_stmt_opt, null));
    const select_stmt = select_stmt_opt orelse return error.TestUnexpectedResult;
    defer _ = sqlite.c.sqlite3_finalize(select_stmt);
    try testing.expectEqual(@as(c_int, sqlite.c.SQLITE_ROW), sqlite.c.sqlite3_step(select_stmt));

    const tags_field = schema_helpers.makeField("tags", .array);
    var ids_field = schema_helpers.makeField("ids", .array);
    ids_field.items_type = .doc_id;
    var bs_field = schema_helpers.makeField("bs", .array);
    bs_field.items_type = .bytes;

    const read_tags = try sql.typedValueFromColumn(allocator, select_stmt, 0, tags_field);
    defer read_tags.deinit(allocator);
    const read_ids = try sql.typedValueFromColumn(allocator, select_stmt, 1, ids_field);
    defer read_ids.deinit(allocator);
    const read_bs = try sql.typedValueFromColumn(allocator, select_stmt, 2, bs_field);
    defer read_bs.deinit(allocator);

    try testing.expect(read_tags.eql(tags_val));
    try testing.expect(read_ids.eql(ids_val));
    try testing.expect(read_bs.eql(bs_val));
}
