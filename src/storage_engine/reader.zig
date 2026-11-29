const std = @import("std");

const sqlite = @import("sqlite");

const query_ast = @import("../query/ast.zig");
const query_parser = @import("../query/parser.zig");
const schema_types = @import("../schema/types.zig");
const sql_build = @import("../sql/build.zig");
const typed_doc_id = @import("../typed/doc_id.zig");
const typed = @import("../typed/types.zig");
const filter_sql = @import("filter_sql.zig");
const sql = @import("sql.zig");
const SqlBuf = @import("../sql/buf.zig").SqlBuf;

const Allocator = std.mem.Allocator;
const DocId = typed_doc_id.DocId;
const Record = typed.Record;
const Value = typed.Value;

pub const QueryResult = struct {
    sql: []const u8,
    values: []Value,

    pub fn deinit(self: QueryResult, allocator: Allocator) void {
        for (self.values) |v| v.deinit(allocator);
        allocator.free(self.values);
        allocator.free(self.sql);
    }
};

pub fn buildSelectQuery(
    allocator: Allocator,
    table_metadata: *const schema_types.Table,
    namespace_id: i64,
    filter: *const query_ast.QueryFilter,
) !QueryResult {
    var buf = SqlBuf.init();
    defer buf.deinit(allocator);
    var values: std.ArrayListUnmanaged(Value) = .empty;
    errdefer {
        for (values.items) |v| v.deinit(allocator);
        values.deinit(allocator);
    }
    for (filter.order_by) |d| {
        if (d.field_index >= table_metadata.fields.len) return error.InvalidSortFormat;
    }

    // 1.. SELECT clause (pre-built, no field iteration per query)
    try buf.appendSlice(allocator, table_metadata.select_from_sql);

    // 2.. WHERE clause
    try buf.appendSlice(allocator, " WHERE ");
    try sql_build.appendNamespaceFilterSql(allocator, &buf);
    try values.append(allocator, Value{ .scalar = .{ .integer = namespace_id } });

    try appendWhereConditions(allocator, &buf, &values, table_metadata, filter);

    // 3.. ORDER BY
    try sql_build.appendOrderBySql(allocator, &buf, table_metadata, filter.order_by);

    // 4.. LIMIT (+1 overfetch for accurate hasMore detection; parser caps l).
    // A query without a limit is capped too, so SQLite stops one row past the cap.
    // SQLite 3.48+ reparses a cached statement on every step when LIMIT is a
    // bound parameter; inline the validated integer instead.
    const l = filter.limit orelse query_parser.max_query_limit;
    var limit_buf: [32]u8 = undefined;
    const limit_sql = try std.fmt.bufPrint(&limit_buf, " LIMIT {d}", .{@as(u64, l) + 1});
    try buf.appendSlice(allocator, limit_sql);

    const sql_owned = try buf.toOwnedSlice(allocator);
    errdefer allocator.free(sql_owned);

    const values_owned = try values.toOwnedSlice(allocator);
    return QueryResult{
        .sql = sql_owned,
        .values = values_owned,
    };
}

fn appendWhereConditions(
    allocator: Allocator,
    buf: *SqlBuf,
    values: *std.ArrayListUnmanaged(Value),
    table_metadata: *const schema_types.Table,
    filter: *const query_ast.QueryFilter,
) !void {
    const has_conditions = !filter.predicate.isEmpty();
    if (!has_conditions and filter.after == null) return;

    try buf.appendSlice(allocator, " AND (");

    var added_where = false;

    if (has_conditions) {
        try filter_sql.appendFilterPredicateSql(allocator, buf, values, table_metadata, &filter.predicate);
        added_where = true;
    }

    // cursor-based pagination (after)
    if (filter.after) |cursor| {
        if (added_where) try buf.appendSlice(allocator, " AND ");

        try sql_build.appendCursorPredicateSql(
            allocator,
            buf,
            table_metadata,
            filter.order_by,
            cursor.values,
            values,
        );
    }

    try buf.appendSlice(allocator, ")");
}

pub fn execSelectDocument(
    allocator: Allocator,
    db: *sqlite.Db,
    stmt: *sqlite.c.sqlite3_stmt,
    id: DocId,
    namespace_id: i64,
    table_metadata: *const schema_types.Table,
    guard_values: ?[]const Value,
    json_buf: *sql.JsonBuf,
) !?Record {
    try sql.bindDocIdNamespace(stmt, db, 1, id, namespace_id);

    var bind_idx: c_int = 3;
    if (guard_values) |vals| {
        for (vals) |val| {
            try sql.bindValue(val, db, stmt, bind_idx, json_buf);
            bind_idx += 1;
        }
    }

    return try sql.fetchRecord(allocator, db, stmt, table_metadata);
}

/// Text and binary bytes in `record`. Every one of them is encoded verbatim, so
/// the sum never exceeds the encoded response and never rejects one that fits.
fn variableBytes(record: Record) usize {
    var total: usize = 0;
    for (record.values) |value| switch (value) {
        .scalar => |scalar| total += scalarBytes(scalar),
        .array => |items| for (items) |item| {
            total += scalarBytes(item);
        },
        .nil => {},
    };
    return total;
}

fn scalarBytes(scalar: typed.ScalarValue) usize {
    return switch (scalar) {
        .text, .binary => |bytes| bytes.len,
        else => 0,
    };
}

pub fn execQuery(
    allocator: Allocator,
    db: *sqlite.Db,
    stmt: *sqlite.c.sqlite3_stmt,
    values: []const Value,
    table_index: usize,
    table_metadata: *const schema_types.Table,
    requested_limit: ?u32,
    descriptors: []const query_ast.SortDescriptor,
    json_buf: *sql.JsonBuf,
    /// Response size budget; 0 disables it. Stops reading early once the
    /// rows cannot fit, so an oversized result is never fully materialized.
    max_bytes: usize,
) !struct { records: []Record, next_cursor_str: ?[]const u8 } {
    for (descriptors) |d| {
        if (d.field_index >= table_metadata.fields.len) return error.InvalidMessageFormat;
    }

    for (values, 0..) |v, i| {
        try sql.bindValue(v, db, stmt, @intCast(i + 1), json_buf);
    }

    var records_list: std.ArrayListUnmanaged(Record) = .empty;
    errdefer {
        for (records_list.items) |r| r.deinit(allocator);
        records_list.deinit(allocator);
    }

    const limit: usize = requested_limit orelse query_parser.max_query_limit;
    var has_more: bool = false;
    var bytes: usize = 0;

    while (records_list.items.len < limit) {
        const rec = (try sql.fetchRecord(allocator, db, stmt, table_metadata)) orelse break;
        records_list.append(allocator, rec) catch |err| {
            rec.deinit(allocator);
            return err;
        };
        bytes += variableBytes(rec);
        if (max_bytes != 0 and bytes > max_bytes) return error.ResponseTooLarge;
    } else {
        has_more = try sql.stepHasMore(db, stmt);
    }
    // Without a client limit there is no cursor to page with.
    if (has_more and requested_limit == null) return error.ResponseTooLarge;

    const owned_records = try records_list.toOwnedSlice(allocator);
    errdefer {
        for (owned_records) |r| r.deinit(allocator);
        allocator.free(owned_records);
    }

    var next_cursor_str: ?[]const u8 = null;
    // has_more implies a client limit (checked above) and a full page of `limit` rows.
    if (has_more and limit > 0) {
        // Select each canonical sort value from the last returned record.
        const last_record = owned_records[limit - 1];
        const cursor_values = try allocator.alloc(Value, descriptors.len);
        var initialized: usize = 0;
        defer {
            for (cursor_values[0..initialized]) |value| value.deinit(allocator);
            allocator.free(cursor_values);
        }
        for (descriptors) |d| {
            cursor_values[initialized] = try last_record.values[d.field_index].clone(allocator);
            initialized += 1;
        }
        next_cursor_str = try query_parser.encodeCursorToken(
            allocator,
            table_index,
            descriptors,
            cursor_values,
        );
    }

    return .{
        .records = owned_records,
        .next_cursor_str = next_cursor_str,
    };
}
