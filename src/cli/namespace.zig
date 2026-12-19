//! `zyncbase namespace delete <name>`.
//!
//! Offline namespace deletion: removes every user-table row owned by one
//! namespace and its `_zync_namespaces` entry. Reports go to `Context.out`;
//! without `--yes` the command only previews and returns `ConfirmationRequired`.

const std = @import("std");

const sqlite = @import("sqlite");

const backup = @import("../backup.zig");
const catalog = @import("../migration/catalog.zig");
const state = @import("../migration/state.zig");
const sql_buf = @import("../sql/buf.zig");
const connection = @import("../storage_engine/connection.zig");
const db_target = @import("db_target.zig");
const Config = @import("../config/state.zig").Config;

const Writer = std.Io.Writer;
const Allocator = std.mem.Allocator;

pub const Command = struct {
    name: ?[]const u8 = null,
    config_path: ?[]const u8 = null,
    data_dir: ?[]const u8 = null,
    db: ?[]const u8 = null,
    yes: bool = false,
};

/// Parses the arguments after `namespace`, e.g. `delete room:a --yes`.
pub fn parse(args: []const []const u8) !Command {
    if (args.len == 0) return error.MissingCommand;
    if (!std.mem.eql(u8, args[0], "delete")) return error.UnknownCommand;
    var cmd = Command{};
    var index: usize = 1;
    var end_of_options = false;
    while (index < args.len) : (index += 1) {
        const arg = args[index];
        if (end_of_options) {
            if (cmd.name != null) return error.UnexpectedArgument;
            cmd.name = arg;
        } else if (std.mem.eql(u8, arg, "--")) {
            end_of_options = true;
        } else if (std.mem.eql(u8, arg, "--config")) {
            cmd.config_path = try flagValue(args, &index);
        } else if (std.mem.eql(u8, arg, "--data-dir")) {
            cmd.data_dir = try flagValue(args, &index);
        } else if (std.mem.eql(u8, arg, "--db")) {
            cmd.db = try flagValue(args, &index);
        } else if (std.mem.eql(u8, arg, "--yes")) {
            cmd.yes = true;
        } else if (std.mem.startsWith(u8, arg, "-")) {
            return error.UnknownOption;
        } else if (cmd.name == null) {
            cmd.name = arg;
        } else {
            return error.UnexpectedArgument;
        }
    }
    if (cmd.name == null) return error.MissingNamespaceName;
    return cmd;
}

fn flagValue(args: []const []const u8, index: *usize) ![]const u8 {
    index.* += 1;
    if (index.* >= args.len) return error.MissingOptionValue;
    const value = args[index.*];
    // A value that looks like an option is a missing value, except for explicit
    // relative paths such as ./--yes.
    if (value.len > 0 and value[0] == '-' and
        !std.mem.startsWith(u8, value, "./") and !std.mem.startsWith(u8, value, "../"))
    {
        return error.MissingOptionValue;
    }
    return value;
}

pub const Context = struct {
    io: std.Io,
    allocator: Allocator,
    config: *const Config,
    out: *Writer,
};

pub fn execute(ctx: Context, cmd: Command) !void {
    const out = ctx.out;
    const name = cmd.name orelse return error.MissingNamespaceName;

    var arena_state = std.heap.ArenaAllocator.init(ctx.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const data_dir = cmd.data_dir orelse ctx.config.data_dir;
    const before = try db_target.resolve(ctx.io, arena, data_dir, cmd.db);
    if (!before.is_configured and !try fileExists(ctx.io, before.db_path)) {
        try out.print("No database at {s}.\n", .{before.db_path});
        return error.DatabaseNotFound;
    }
    var failed_dir: ?[]const u8 = null;
    var session = db_target.open(ctx.io, arena, ctx.allocator, data_dir, cmd.db, .{
        .mode = .exclusive,
        .recover = true,
    }, &failed_dir) catch |err| {
        if (err == error.DataDirLocked) {
            try out.print("{s} is in use by another zyncbase process. Stop the server first.\n", .{failed_dir orelse data_dir});
        }
        return err;
    };
    defer session.release(ctx.io);
    const target = session.target;
    const db_path = target.db_path;

    if (!target.is_configured and try backup.recoveryPending(ctx.io, ctx.allocator, db_path)) {
        try out.print("Cannot delete from {s}: a restore or reset recovery is pending. Run with the configured data directory, or finish recovery first.\n", .{db_path});
        return error.RecoveryPending;
    }
    if (!try fileExists(ctx.io, db_path)) {
        try out.print("No database at {s}.\n", .{db_path});
        return error.DatabaseNotFound;
    }

    var db = try openFile(ctx.allocator, db_path);
    defer db.deinit();
    const applied = blk: {
        if (!try catalog.tableExists(&db, "_zync_namespaces")) break :blk null;
        if (!try state.hasSchemaTable(&db)) break :blk null;
        break :blk try state.readApplied(arena, &db);
    };
    const applied_row = applied orelse {
        try out.print("Cannot delete namespace from {s}: not a ZyncBase database.\n", .{db_path});
        return error.NotZyncBaseDatabase;
    };
    if (applied_row.layout != state.layout_version) {
        try out.print("The database uses storage layout {d}; this build supports layout {d}.\n", .{ applied_row.layout, state.layout_version });
        return error.UnsupportedLayout;
    }
    try connection.configureDatabase(&db, true, ctx.config.storage.synchronous);
    const namespace_id = (try db.oneDynamic(
        i64,
        "SELECT id FROM _zync_namespaces WHERE name = ?",
        .{},
        .{name},
    )) orelse {
        try out.print("Namespace {s} does not exist.\n", .{name});
        return error.NamespaceNotFound;
    };
    if (namespace_id == 0) {
        try out.print("The $global namespace cannot be deleted.\n", .{});
        return error.GlobalNamespace;
    }

    try deleteNamespace(ctx, &db, arena, name, namespace_id, cmd.yes);
}

fn deleteNamespace(
    ctx: Context,
    db: *sqlite.Db,
    arena: Allocator,
    name: []const u8,
    namespace_id: i64,
    yes: bool,
) !void {
    const out = ctx.out;
    const tables = try collectTables(arena, db);
    var namespaced = std.ArrayList(Table).empty;
    for (tables) |table| {
        if (table.has_namespace_id) try namespaced.append(arena, table);
    }

    try db.execDynamic("BEGIN IMMEDIATE", .{}, .{});
    var in_transaction = true;
    errdefer {
        if (in_transaction) {
            db.execDynamic("ROLLBACK", .{}, .{}) catch |rollback_err| {
                std.log.err("ROLLBACK failed: {s}", .{@errorName(rollback_err)});
            };
        }
    }
    _ = try db.pragma(void, .{}, "defer_foreign_keys", "on");

    for (tables) |child| {
        try checkCrossNamespaceReferences(ctx, arena, db, child, namespaced.items, namespace_id);
    }

    var counts = std.ArrayList(Count).empty;
    for (namespaced.items) |table| {
        var sql = sql_buf.SqlBuf.init();
        defer sql.deinit(arena);
        try sql.appendSlice(arena, "SELECT count(*) FROM ");
        try appendQuotedIdent(&sql, arena, table.name);
        try sql.appendSlice(arena, " WHERE \"namespace_id\" = ?");
        const count = (try db.oneDynamic(i64, sql.items(), .{}, .{namespace_id})) orelse 0;
        try counts.append(arena, .{ .table = table.name, .count = count });
    }

    if (!yes) {
        try db.execDynamic("ROLLBACK", .{}, .{});
        in_transaction = false;
        try out.print("Namespace {s} (id {d}) contains:\n", .{ name, namespace_id });
        for (counts.items) |row| {
            try out.print("  {s}: {d} row(s)\n", .{ row.table, row.count });
        }
        try out.print("Run the command again with --yes to delete it.\n", .{});
        return error.ConfirmationRequired;
    }

    for (namespaced.items) |table| {
        var sql = sql_buf.SqlBuf.init();
        defer sql.deinit(arena);
        try sql.appendSlice(arena, "DELETE FROM ");
        try appendQuotedIdent(&sql, arena, table.name);
        try sql.appendSlice(arena, " WHERE \"namespace_id\" = ?");
        try db.execDynamic(sql.items(), .{}, .{namespace_id});
    }
    try db.execDynamic("DELETE FROM _zync_namespaces WHERE id = ?", .{}, .{namespace_id});
    try db.execDynamic("COMMIT", .{}, .{});
    in_transaction = false;

    reportDeleted(out, name, namespace_id, counts.items) catch return error.NamespaceDeletedReportFailed;
}

fn reportDeleted(out: *Writer, name: []const u8, namespace_id: i64, counts: []const Count) Writer.Error!void {
    try out.print("Deleted namespace {s} (id {d}):\n", .{ name, namespace_id });
    for (counts) |row| {
        try out.print("  {s}: {d} row(s)\n", .{ row.table, row.count });
    }
    try out.flush();
}

const Table = struct {
    name: []const u8,
    has_namespace_id: bool,
};

const Count = struct {
    table: []const u8,
    count: i64,
};

const ForeignKeyRow = struct {
    id: i64,
    seq: i64,
    table: []const u8,
    from: []const u8,
    to: ?[]const u8,
};

/// Reads every row of `stmt` into an arena-owned slice.
fn collectRows(comptime T: type, arena: Allocator, stmt: anytype, values: anytype) ![]T {
    var rows = std.ArrayList(T).empty;
    var iter = try stmt.iteratorAlloc(T, arena, values);
    while (try iter.nextAlloc(arena, .{})) |row| try rows.append(arena, row);
    return rows.toOwnedSlice(arena);
}

fn collectTables(arena: Allocator, db: *sqlite.Db) ![]Table {
    const names = try catalog.listUserTables(arena, db);
    var tables = std.ArrayList(Table).empty;
    for (names) |name| {
        try tables.append(arena, .{
            .name = name,
            .has_namespace_id = try hasColumn(arena, db, name, "namespace_id"),
        });
    }
    return tables.toOwnedSlice(arena);
}

fn hasColumn(arena: Allocator, db: *sqlite.Db, table: []const u8, column: []const u8) !bool {
    var stmt = try db.prepareDynamic("SELECT name FROM pragma_table_info(?)");
    defer stmt.deinit();
    const columns = try collectRows([]const u8, arena, &stmt, .{table});
    for (columns) |name| {
        if (std.mem.eql(u8, name, column)) return true;
    }
    return false;
}

fn isNamespacedTable(tables: []const Table, name: []const u8) bool {
    for (tables) |table| {
        if (table.has_namespace_id and std.mem.eql(u8, table.name, name)) return true;
    }
    return false;
}

/// Refuses to delete when any row in another namespace references a row that
/// is about to be deleted. SQLite's cascades and set-null actions would
/// otherwise silently modify another tenant at commit.
fn checkCrossNamespaceReferences(
    ctx: Context,
    arena: Allocator,
    db: *sqlite.Db,
    child: Table,
    namespaced: []const Table,
    namespace_id: i64,
) !void {
    var stmt = try db.prepareDynamic(
        "SELECT id, seq, \"table\", \"from\", \"to\" FROM pragma_foreign_key_list(?) ORDER BY id, seq",
    );
    defer stmt.deinit();
    const rows = try collectRows(ForeignKeyRow, arena, &stmt, .{child.name});

    var start: usize = 0;
    while (start < rows.len) {
        const fk_id = rows[start].id;
        var end = start + 1;
        while (end < rows.len and rows[end].id == fk_id) : (end += 1) {}
        const parent_name = rows[start].table;
        if (isNamespacedTable(namespaced, parent_name)) {
            var query = sql_buf.SqlBuf.init();
            defer query.deinit(arena);
            try query.appendSlice(arena, "SELECT EXISTS(SELECT 1 FROM ");
            try appendQuotedIdent(&query, arena, child.name);
            try query.appendSlice(arena, " AS c JOIN ");
            try appendQuotedIdent(&query, arena, parent_name);
            try query.appendSlice(arena, " AS p ON ");
            var conditions = sql_buf.SqlList.init(&query, " AND ");
            for (rows[start..end]) |row| {
                try conditions.maybeSep(arena);
                try query.appendSlice(arena, "p.");
                // Product DDL always emits REFERENCES t("id"); an implicit target fails closed.
                try appendQuotedIdent(&query, arena, row.to orelse return error.UnsupportedForeignKeyShape);
                try query.appendSlice(arena, " = c.");
                try appendQuotedIdent(&query, arena, row.from);
            }
            try query.appendSlice(arena, " WHERE p.\"namespace_id\" = ? AND coalesce(");
            if (child.has_namespace_id) {
                try query.appendSlice(arena, "c.\"namespace_id\"");
            } else {
                try query.append(arena, '0');
            }
            try query.appendSlice(arena, ", 0) <> ?)");
            const exists = (try db.oneDynamic(
                i64,
                query.items(),
                .{},
                .{ namespace_id, namespace_id },
            )) orelse 0;
            if (exists != 0) {
                try ctx.out.print(
                    "Cannot delete namespace: {s} in another namespace references {s}.\n",
                    .{ child.name, parent_name },
                );
                return error.CrossNamespaceReference;
            }
        }
        start = end;
    }
}

/// Quotes an identifier from `sqlite_master`, doubling embedded quotes.
fn appendQuotedIdent(buf: *sql_buf.SqlBuf, allocator: Allocator, ident: []const u8) !void {
    try buf.append(allocator, '"');
    for (ident) |ch| {
        if (ch == '"') try buf.append(allocator, '"');
        try buf.append(allocator, ch);
    }
    try buf.append(allocator, '"');
}

fn fileExists(io: std.Io, path: []const u8) !bool {
    std.Io.Dir.cwd().access(io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    return true;
}

fn openFile(allocator: Allocator, path: []const u8) !sqlite.Db {
    // zwanzig-disable-next-line: sentinel-alloc
    const path_z = try allocator.dupeSentinel(u8, path, 0);
    defer allocator.free(path_z);
    var db = try sqlite.Db.init(.{ .mode = .{ .File = path_z }, .open_flags = .{ .write = true, .create = false } });
    errdefer db.deinit();
    _ = try db.pragma(void, .{}, "busy_timeout", "5000");
    return db;
}
