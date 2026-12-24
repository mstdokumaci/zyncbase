const std = @import("std");

const query_ast = @import("../query/ast.zig");
const schema_system = @import("../schema/system.zig");
const schema_helpers = @import("../schema/test_helpers.zig");
const schema_types = @import("../schema/types.zig");
const typed = @import("../typed/types.zig");
const buf_mod = @import("buf.zig");
const build = @import("build.zig");

test "appendProjectedColumnsSql projects all fields with proper quoting" {
    const allocator = std.testing.allocator;
    const fields = [_]schema_types.Field{schema_helpers.makeField("from", .text)};
    const table = schema_helpers.makeTable("select", &fields);
    var tables = [_]schema_types.Table{table};
    var schema = try schema_helpers.initSchemaFromTables(allocator, "1.0.0", &tables);
    defer schema.deinit();
    const table_metadata = schema.table("select") orelse return error.TestExpectedValue;

    var buf = buf_mod.SqlBuf.init();
    defer buf.deinit(allocator);
    try build.appendProjectedColumnsSql(allocator, &buf, table_metadata);
    try std.testing.expectEqualStrings(
        "\"id\", \"namespace_id\", \"owner_id\", \"from\", \"created_at\", \"updated_at\"",
        buf.items(),
    );
}

test "appendSelectFromTableSql builds SELECT ... FROM with quoted identifiers" {
    const allocator = std.testing.allocator;
    const fields = [_]schema_types.Field{schema_helpers.makeField("from", .text)};
    const table = schema_helpers.makeTable("select", &fields);
    var tables = [_]schema_types.Table{table};
    var schema = try schema_helpers.initSchemaFromTables(allocator, "1.0.0", &tables);
    defer schema.deinit();
    const table_metadata = schema.table("select") orelse return error.TestExpectedValue;

    var buf = buf_mod.SqlBuf.init();
    defer buf.deinit(allocator);
    try build.appendSelectFromTableSql(allocator, &buf, table_metadata);
    try std.testing.expectEqualStrings(
        "SELECT \"id\", \"namespace_id\", \"owner_id\", \"from\", \"created_at\", \"updated_at\" FROM \"select\"",
        buf.items(),
    );
}

test "append helpers compose into a complete SELECT query" {
    const allocator = std.testing.allocator;
    const fields = [_]schema_types.Field{schema_helpers.makeField("from", .text)};
    const table = schema_helpers.makeTable("select", &fields);
    var tables = [_]schema_types.Table{table};
    var schema = try schema_helpers.initSchemaFromTables(allocator, "1.0.0", &tables);
    defer schema.deinit();
    const table_metadata = schema.table("select") orelse return error.TestExpectedValue;

    const from_index = table_metadata.fieldIndex("from") orelse return error.TestExpectedValue;
    const descriptors = [_]query_ast.SortDescriptor{
        .{ .field_index = from_index, .desc = false },
        .{ .field_index = schema_system.id_field_index, .desc = false },
    };
    const cursor_values = [_]typed.Value{
        .{ .scalar = .{ .text = "a" } },
        .{ .scalar = .{ .doc_id = 1 } },
    };

    var buf = buf_mod.SqlBuf.init();
    defer buf.deinit(allocator);
    var values: std.ArrayList(typed.Value) = .empty;
    defer {
        for (values.items) |v| v.deinit(allocator);
        values.deinit(allocator);
    }

    try build.appendSelectFromTableSql(allocator, &buf, table_metadata);
    try buf.appendSlice(allocator, " WHERE ");
    try build.appendNamespaceFilterSql(allocator, &buf);
    try buf.appendSlice(allocator, " AND ");
    try build.appendCursorPredicateSql(allocator, &buf, table_metadata, &descriptors, &cursor_values, &values);
    try build.appendOrderBySql(allocator, &buf, table_metadata, &descriptors);

    // No preceding binds in this fragment, so slots start at ?1.
    try std.testing.expectEqualStrings(
        "SELECT \"id\", \"namespace_id\", \"owner_id\", \"from\", \"created_at\", \"updated_at\" FROM \"select\" WHERE \"namespace_id\" = ? AND ((?1 IS NOT NULL AND (\"from\" IS NULL OR \"from\" > ?1)) OR (\"from\" IS ?1 AND \"id\" > ?2)) ORDER BY \"from\" ASC NULLS LAST, \"id\" ASC",
        buf.items(),
    );
    try std.testing.expectEqual(@as(usize, 2), values.items.len);
}

test "appendCursorPredicateSql emits null-safe forms for optional fields" {
    const allocator = std.testing.allocator;
    // makeField produces required fields; override requiredness for the optional case.
    var optional_field = schema_helpers.makeField("note", .text);
    optional_field.required = false;
    const fields = [_]schema_types.Field{
        schema_helpers.makeField("title", .text),
        optional_field,
    };
    const table = schema_helpers.makeTable("docs", &fields);
    var tables = [_]schema_types.Table{table};
    var schema = try schema_helpers.initSchemaFromTables(allocator, "1.0.0", &tables);
    defer schema.deinit();
    const table_metadata = schema.table("docs") orelse return error.TestExpectedValue;

    const title_index = table_metadata.fieldIndex("title") orelse return error.TestExpectedValue;
    const note_index = table_metadata.fieldIndex("note") orelse return error.TestExpectedValue;
    const descriptors = [_]query_ast.SortDescriptor{
        .{ .field_index = title_index, .desc = true },
        .{ .field_index = note_index, .desc = false },
        .{ .field_index = schema_system.id_field_index, .desc = false },
    };
    const cursor_values = [_]typed.Value{
        .{ .scalar = .{ .text = "t" } },
        .nil,
        .{ .scalar = .{ .doc_id = 1 } },
    };

    var buf = buf_mod.SqlBuf.init();
    defer buf.deinit(allocator);
    var values: std.ArrayList(typed.Value) = .empty;
    defer {
        for (values.items) |v| v.deinit(allocator);
        values.deinit(allocator);
    }
    try build.appendCursorPredicateSql(allocator, &buf, table_metadata, &descriptors, &cursor_values, &values);

    // One bind per cursor value, reused by slot.
    try std.testing.expectEqual(@as(usize, 3), values.items.len);
}

test "appendCursorPredicateSql numbered slots start after pre-existing binds" {
    const allocator = std.testing.allocator;
    var title_field = schema_helpers.makeField("title", .text);
    title_field.required = false;
    var note_field = schema_helpers.makeField("note", .text);
    note_field.required = false;
    const fields = [_]schema_types.Field{ title_field, note_field };
    const table = schema_helpers.makeTable("docs", &fields);
    var tables = [_]schema_types.Table{table};
    var schema = try schema_helpers.initSchemaFromTables(allocator, "1.0.0", &tables);
    defer schema.deinit();
    const table_metadata = schema.table("docs") orelse return error.TestExpectedValue;

    const title_index = table_metadata.fieldIndex("title") orelse return error.TestExpectedValue;
    const note_index = table_metadata.fieldIndex("note") orelse return error.TestExpectedValue;
    const descriptors = [_]query_ast.SortDescriptor{
        .{ .field_index = title_index, .desc = true },
        .{ .field_index = note_index, .desc = false },
    };
    const cursor_values = [_]typed.Value{
        .{ .scalar = .{ .text = "t" } },
        .nil,
    };

    var buf = buf_mod.SqlBuf.init();
    defer buf.deinit(allocator);
    var values: std.ArrayList(typed.Value) = .empty;
    defer {
        for (values.items) |v| v.deinit(allocator);
        values.deinit(allocator);
    }
    // Namespace + filter binds already occupy slots 1 and 2.
    try values.append(allocator, .{ .scalar = .{ .integer = 11 } });
    try values.append(allocator, .{ .scalar = .{ .integer = 22 } });

    try build.appendCursorPredicateSql(allocator, &buf, table_metadata, &descriptors, &cursor_values, &values);

    try std.testing.expectEqualStrings(
        "((?3 IS NOT NULL AND (\"title\" IS NULL OR \"title\" < ?3)) OR (\"title\" IS ?3 AND ?4 IS NOT NULL AND (\"note\" IS NULL OR \"note\" > ?4)))",
        buf.items(),
    );
    try std.testing.expectEqual(@as(usize, 4), values.items.len);
    try std.testing.expectEqual(@as(i64, 11), values.items[0].scalar.integer);
    try std.testing.expectEqual(@as(i64, 22), values.items[1].scalar.integer);
}

test "appendCursorPredicateSql binds each of nine cursor values once" {
    const allocator = std.testing.allocator;
    const names = [_][]const u8{ "f0", "f1", "f2", "f3", "f4", "f5", "f6", "f7" };
    var fields_buf = [_]schema_types.Field{
        schema_helpers.makeField("f0", .integer),
        schema_helpers.makeField("f1", .integer),
        schema_helpers.makeField("f2", .integer),
        schema_helpers.makeField("f3", .integer),
        schema_helpers.makeField("f4", .integer),
        schema_helpers.makeField("f5", .integer),
        schema_helpers.makeField("f6", .integer),
        schema_helpers.makeField("f7", .integer),
    };
    for (&fields_buf) |*field| field.required = false;
    const table = schema_helpers.makeTable("wide", &fields_buf);
    var tables = [_]schema_types.Table{table};
    var schema = try schema_helpers.initSchemaFromTables(allocator, "1.0.0", &tables);
    defer schema.deinit();
    const table_metadata = schema.table("wide") orelse return error.TestExpectedValue;

    var descriptors_buf: [names.len + 1]query_ast.SortDescriptor = undefined;
    for (names, 0..) |name, i| {
        descriptors_buf[i] = .{
            .field_index = table_metadata.fieldIndex(name) orelse return error.TestExpectedValue,
            .desc = i % 2 == 0,
        };
    }
    descriptors_buf[names.len] = .{
        .field_index = table_metadata.fieldIndex("created_at") orelse return error.TestExpectedValue,
        .desc = false,
    };
    const cursor_values = [_]typed.Value{
        .nil,                             .nil, .nil, .nil, .nil, .nil, .nil, .nil,
        .{ .scalar = .{ .integer = 1 } },
    };

    var buf = buf_mod.SqlBuf.init();
    defer buf.deinit(allocator);
    var values: std.ArrayList(typed.Value) = .empty;
    defer {
        for (values.items) |v| v.deinit(allocator);
        values.deinit(allocator);
    }
    try build.appendCursorPredicateSql(allocator, &buf, table_metadata, &descriptors_buf, &cursor_values, &values);

    // Reused slots, not repeated binds: 9 values however often branches cite them.
    try std.testing.expectEqual(@as(usize, 9), values.items.len);
}

test "buildSelectDocumentSql builds no-guard SELECT document query" {
    const allocator = std.testing.allocator;
    const fields = [_]schema_types.Field{schema_helpers.makeField("title", .text)};
    const table = schema_helpers.makeTable("docs", &fields);
    var tables = [_]schema_types.Table{table};
    var schema = try schema_helpers.initSchemaFromTables(allocator, "1.0.0", &tables);
    defer schema.deinit();
    const table_metadata = schema.table("docs") orelse return error.TestExpectedValue;

    const select_from_sql = try build.buildSelectFromSql(allocator, table_metadata);
    defer allocator.free(select_from_sql);
    const sql = try build.buildSelectDocumentSql(allocator, select_from_sql);
    defer allocator.free(sql);
    try std.testing.expectEqualStrings(
        "SELECT \"id\", \"namespace_id\", \"owner_id\", \"title\", \"created_at\", \"updated_at\" FROM \"docs\" WHERE \"id\"=? AND \"namespace_id\"=?",
        sql,
    );
}

test "buildSelectMaxCreatedAtSql builds max timestamp projection" {
    const allocator = std.testing.allocator;
    const sql = try build.buildSelectMaxCreatedAtSql(allocator, "\"test_table\"");
    defer allocator.free(sql);
    try std.testing.expectEqualStrings(
        "SELECT MAX(\"created_at\") FROM \"test_table\"",
        sql,
    );
}

test "buildDeleteDocumentSqlPrefix builds delete prefix" {
    const allocator = std.testing.allocator;
    const fields = [_]schema_types.Field{schema_helpers.makeField("title", .text)};
    const table = schema_helpers.makeTable("docs", &fields);
    var tables = [_]schema_types.Table{table};
    var schema = try schema_helpers.initSchemaFromTables(allocator, "1.0.0", &tables);
    defer schema.deinit();
    const table_metadata = schema.table("docs") orelse return error.TestExpectedValue;

    const prefix = try build.buildDeleteDocumentSqlPrefix(allocator, table_metadata);
    defer allocator.free(prefix);
    try std.testing.expectEqualStrings(
        "DELETE FROM \"docs\" WHERE \"id\"=? AND \"namespace_id\"=?",
        prefix,
    );
}

test "buildDeleteDocumentSqlSuffix builds returning clause" {
    const allocator = std.testing.allocator;
    const fields = [_]schema_types.Field{schema_helpers.makeField("title", .text)};
    const table = schema_helpers.makeTable("docs", &fields);
    var tables = [_]schema_types.Table{table};
    var schema = try schema_helpers.initSchemaFromTables(allocator, "1.0.0", &tables);
    defer schema.deinit();
    const table_metadata = schema.table("docs") orelse return error.TestExpectedValue;

    const suffix = try build.buildDeleteDocumentSqlSuffix(allocator, table_metadata);
    defer allocator.free(suffix);
    try std.testing.expectEqualStrings(
        " RETURNING \"id\", \"namespace_id\", \"owner_id\", \"title\", \"created_at\", \"updated_at\"",
        suffix,
    );
}
