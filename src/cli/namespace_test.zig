//! `zyncbase namespace delete` against a database in a temporary directory.

const std = @import("std");

const sqlite = @import("sqlite");

const namespace_cli = @import("namespace.zig");
const ConfigLoader = @import("../config/loader.zig").ConfigLoader;
const Config = @import("../config/state.zig").Config;

const Writer = std.Io.Writer;
const allocator = std.testing.allocator;

const applied_schema_sql = "CREATE TABLE _zync_schema (id INTEGER PRIMARY KEY, layout INTEGER NOT NULL, version TEXT NOT NULL, hash TEXT NOT NULL, schema TEXT NOT NULL, applied_at INTEGER NOT NULL) STRICT";
const applied_row_sql = "INSERT INTO _zync_schema (id, layout, version, hash, schema, applied_at) VALUES (1, 1, '0', 'h', '{}', 0)";

const failing_vtable: Writer.VTable = .{ .drain = failDrain };

fn failDrain(_: *Writer, _: []const []const u8, _: usize) Writer.Error!usize {
    return error.WriteFailed;
}

test "namespace cli: arguments are parsed" {
    const cmd = try namespace_cli.parse(&.{
        "delete",
        "room:a",
        "--yes",
        "--config",
        "c.json",
        "--data-dir",
        "d",
        "--db",
        "copy.db",
    });
    try std.testing.expectEqualStrings("room:a", cmd.name orelse return error.TestExpectedValue);
    try std.testing.expect(cmd.yes);
    try std.testing.expectEqualStrings("c.json", cmd.config_path orelse return error.TestExpectedValue);
    try std.testing.expectEqualStrings("d", cmd.data_dir orelse return error.TestExpectedValue);
    try std.testing.expectEqualStrings("copy.db", cmd.db orelse return error.TestExpectedValue);

    const relative = try namespace_cli.parse(&.{ "delete", "room:a", "--db", "./--yes" });
    try std.testing.expectEqualStrings("./--yes", relative.db orelse return error.TestExpectedValue);

    const dashed = try namespace_cli.parse(&.{ "delete", "--", "-room:a" });
    try std.testing.expectEqualStrings("-room:a", dashed.name orelse return error.TestExpectedValue);
    try std.testing.expectError(error.UnexpectedArgument, namespace_cli.parse(&.{ "delete", "room:a", "--", "extra" }));
    try std.testing.expectError(error.MissingNamespaceName, namespace_cli.parse(&.{ "delete", "--" }));

    try std.testing.expectError(error.MissingCommand, namespace_cli.parse(&.{}));
    try std.testing.expectError(error.UnknownCommand, namespace_cli.parse(&.{"other"}));
    try std.testing.expectError(error.MissingNamespaceName, namespace_cli.parse(&.{"delete"}));
    try std.testing.expectError(error.UnknownOption, namespace_cli.parse(&.{ "delete", "room:a", "--bogus" }));
    try std.testing.expectError(error.UnexpectedArgument, namespace_cli.parse(&.{ "delete", "room:a", "extra" }));
    try std.testing.expectError(error.MissingOptionValue, namespace_cli.parse(&.{ "delete", "room:a", "--db" }));
    try std.testing.expectError(error.MissingOptionValue, namespace_cli.parse(&.{ "delete", "room:a", "--db", "--yes" }));
}

const Harness = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    data_dir: []u8,
    db_path: [:0]u8,
    config: Config,
    out: std.Io.Writer.Allocating,

    fn init() !Harness {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const root = try std.fs.path.join(allocator, &.{ ".zig-cache/tmp", tmp.sub_path[0..] });
        errdefer allocator.free(root);
        const config_path = try std.fs.path.join(allocator, &.{ root, "zyncbase-config.json" });
        defer allocator.free(config_path);
        try std.Io.Dir.cwd().writeFile(std.testing.io, .{
            .sub_path = config_path,
            .data = "{\"dataDir\":\"./data\"}",
        });
        var environ = try std.testing.environ.createMap(allocator);
        defer environ.deinit();
        const config = try ConfigLoader.load(std.testing.io, &environ, allocator, config_path);
        errdefer {
            var cleanup = config;
            cleanup.deinit();
        }
        const data_dir = try allocator.dupe(u8, config.data_dir);
        errdefer allocator.free(data_dir);
        const db_path = try std.fs.path.joinZ(allocator, &.{ data_dir, "zyncbase.db" });
        errdefer allocator.free(db_path);
        return .{
            .tmp = tmp,
            .root = root,
            .data_dir = data_dir,
            .db_path = db_path,
            .config = config,
            .out = .init(allocator),
        };
    }

    fn deinit(self: *Harness) void {
        self.out.deinit();
        self.config.deinit();
        allocator.free(self.db_path);
        allocator.free(self.data_dir);
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn run(self: *Harness, args: []const []const u8) !void {
        self.out.clearRetainingCapacity();
        const cmd = try namespace_cli.parse(args);
        try namespace_cli.execute(.{
            .io = std.testing.io,
            .allocator = allocator,
            .config = &self.config,
            .out = &self.out.writer,
        }, cmd);
    }

    fn runOk(self: *Harness, args: []const []const u8) !void {
        self.run(args) catch |err| {
            std.debug.print("{s}\n", .{self.out.written()});
            return err;
        };
    }

    fn expectOutput(self: *Harness, needle: []const u8) !void {
        if (std.mem.indexOf(u8, self.out.written(), needle) != null) return;
        std.debug.print("--- output ---\n{s}\n--- expected to contain ---\n{s}\n", .{ self.out.written(), needle });
        return error.TestUnexpectedResult;
    }

    fn openDb(self: *Harness, create: bool) !sqlite.Db {
        return sqlite.Db.init(.{ .mode = .{ .File = self.db_path }, .open_flags = .{ .write = true, .create = create } });
    }

    fn exec(self: *Harness, sql: []const u8) !void {
        var db = try self.openDb(false);
        defer db.deinit();
        try db.execDynamic(sql, .{}, .{});
    }

    fn int(self: *Harness, sql: []const u8) !i64 {
        var db = try self.openDb(false);
        defer db.deinit();
        return (try db.oneDynamic(i64, sql, .{}, .{})) orelse error.TestExpectedValue;
    }

    fn seed(self: *Harness) !void {
        var db = try self.openDb(true);
        defer db.deinit();
        try db.exec(
            "CREATE TABLE _zync_namespaces (id INTEGER PRIMARY KEY, name TEXT NOT NULL UNIQUE) STRICT",
            .{},
            .{},
        );
        try db.exec(
            "INSERT INTO _zync_namespaces (id, name) VALUES (0, '$global'), (1, 'room:a'), (2, 'room:b')",
            .{},
            .{},
        );
        try db.exec(applied_schema_sql, .{}, .{});
        try db.exec(applied_row_sql, .{}, .{});
        try db.exec(
            "CREATE TABLE users (id INTEGER PRIMARY KEY, namespace_id INTEGER NOT NULL, external_id TEXT NOT NULL)",
            .{},
            .{},
        );
        // zz_ prefix: deletes run in name order, so the parent users table is
        // deleted before this child, which is what makes defer_foreign_keys load-bearing.
        try db.exec(
            \\CREATE TABLE zz_posts (
            \\  id INTEGER PRIMARY KEY,
            \\  namespace_id INTEGER NOT NULL,
            \\  author INTEGER NOT NULL,
            \\  parent INTEGER,
            \\  editor INTEGER,
            \\  FOREIGN KEY (author) REFERENCES users(id) ON DELETE RESTRICT,
            \\  FOREIGN KEY (parent) REFERENCES zz_posts(id) ON DELETE CASCADE,
            \\  FOREIGN KEY (editor) REFERENCES zz_posts(id) ON DELETE SET NULL
            \\)
        ,
            .{},
            .{},
        );
        try db.exec(
            "INSERT INTO users (id, namespace_id, external_id) VALUES " ++
                "(100, 0, 'global-user'), (1, 1, 'a-user'), (2, 2, 'b-user')",
            .{},
            .{},
        );
        try db.exec(
            "INSERT INTO zz_posts (id, namespace_id, author, parent, editor) VALUES " ++
                "(10, 1, 1, NULL, NULL), (11, 1, 1, 10, 10), " ++
                "(20, 2, 2, NULL, NULL), (24, 2, 2, 20, 20), " ++
                "(100, 0, 100, NULL, NULL)",
            .{},
            .{},
        );
    }
};

test "namespace cli: preview needs --yes and delete removes only that namespace" {
    var h = try Harness.init();
    defer h.deinit();
    try h.seed();

    try std.testing.expectError(error.ConfirmationRequired, h.run(&.{ "delete", "room:a" }));
    try h.expectOutput("room:a");
    try h.expectOutput("id 1");
    try h.expectOutput("zz_posts: 2 row(s)");
    try h.expectOutput("users: 1 row(s)");
    try h.expectOutput("--yes");
    try std.testing.expectEqual(@as(i64, 3), try h.int("SELECT count(*) FROM users"));
    try std.testing.expectEqual(@as(i64, 5), try h.int("SELECT count(*) FROM zz_posts"));
    try std.testing.expectEqual(@as(i64, 3), try h.int("SELECT count(*) FROM _zync_namespaces"));

    try h.runOk(&.{ "delete", "room:a", "--yes" });
    try h.expectOutput("Deleted namespace room:a (id 1)");
    try h.expectOutput("zz_posts: 2 row(s)");
    try h.expectOutput("users: 1 row(s)");

    try std.testing.expectEqual(@as(i64, 0), try h.int("SELECT count(*) FROM zz_posts WHERE namespace_id = 1"));
    try std.testing.expectEqual(@as(i64, 0), try h.int("SELECT count(*) FROM users WHERE namespace_id = 1"));
    try std.testing.expectEqual(@as(i64, 1), try h.int("SELECT count(*) FROM users WHERE namespace_id = 0"));
    try std.testing.expectEqual(@as(i64, 1), try h.int("SELECT count(*) FROM zz_posts WHERE namespace_id = 0"));
    try std.testing.expectEqual(@as(i64, 2), try h.int("SELECT count(*) FROM zz_posts WHERE namespace_id = 2"));
    try std.testing.expectEqual(@as(i64, 1), try h.int("SELECT count(*) FROM zz_posts WHERE id = 24 AND parent = 20 AND editor = 20"));
    try std.testing.expectEqual(@as(i64, 0), try h.int("SELECT count(*) FROM _zync_namespaces WHERE name = 'room:a'"));
    try std.testing.expectEqual(@as(i64, 1), try h.int("SELECT count(*) FROM _zync_namespaces WHERE name = '$global'"));
    try std.testing.expectEqual(@as(i64, 1), try h.int("SELECT count(*) FROM _zync_namespaces WHERE name = 'room:b'"));
}

test "namespace cli: delete aborts on cross-namespace references" {
    var h = try Harness.init();
    defer h.deinit();
    try h.seed();

    // A room:b row whose parent is a room:a row (cascade edge).
    try h.exec("INSERT INTO zz_posts (id, namespace_id, author, parent, editor) VALUES (21, 2, 2, 10, NULL)");
    try std.testing.expectError(error.CrossNamespaceReference, h.run(&.{ "delete", "room:a", "--yes" }));
    try h.expectOutput("Cannot delete namespace");
    try h.exec("DELETE FROM zz_posts WHERE id = 21");

    // A room:b row whose author is a room:a user (restrict edge).
    try h.exec("INSERT INTO zz_posts (id, namespace_id, author, parent, editor) VALUES (22, 2, 1, NULL, NULL)");
    try std.testing.expectError(error.CrossNamespaceReference, h.run(&.{ "delete", "room:a", "--yes" }));
    try h.exec("DELETE FROM zz_posts WHERE id = 22");

    // A room:b row whose editor is a room:a post (set-null edge).
    try h.exec("INSERT INTO zz_posts (id, namespace_id, author, parent, editor) VALUES (23, 2, 2, NULL, 10)");
    try std.testing.expectError(error.CrossNamespaceReference, h.run(&.{ "delete", "room:a", "--yes" }));

    try std.testing.expectEqual(@as(i64, 3), try h.int("SELECT count(*) FROM users"));
    try std.testing.expectEqual(@as(i64, 2), try h.int("SELECT count(*) FROM zz_posts WHERE namespace_id = 1"));
    try std.testing.expectEqual(@as(i64, 1), try h.int("SELECT count(*) FROM zz_posts WHERE namespace_id = 0"));
    try std.testing.expectEqual(@as(i64, 3), try h.int("SELECT count(*) FROM zz_posts WHERE namespace_id = 2"));
    try std.testing.expectEqual(@as(i64, 1), try h.int("SELECT count(*) FROM zz_posts WHERE id = 23 AND editor = 10"));
    try std.testing.expectEqual(@as(i64, 1), try h.int("SELECT count(*) FROM users WHERE namespace_id = 1"));
    try std.testing.expectEqual(@as(i64, 3), try h.int("SELECT count(*) FROM _zync_namespaces"));
}

test "namespace cli: missing and global namespaces are refused" {
    var h = try Harness.init();
    defer h.deinit();
    try h.seed();

    try std.testing.expectError(error.NamespaceNotFound, h.run(&.{ "delete", "room:missing", "--yes" }));
    try h.expectOutput("does not exist");
    try std.testing.expectError(error.GlobalNamespace, h.run(&.{ "delete", "$global", "--yes" }));
    try h.expectOutput("$global");

    try h.exec("UPDATE _zync_namespaces SET name = 'renamed-global' WHERE id = 0");
    try std.testing.expectError(error.GlobalNamespace, h.run(&.{ "delete", "renamed-global", "--yes" }));

    try std.testing.expectEqual(@as(i64, 3), try h.int("SELECT count(*) FROM _zync_namespaces"));
    try std.testing.expectEqual(@as(i64, 3), try h.int("SELECT count(*) FROM users"));
}

test "namespace cli: explicit --db checks existence and pending recovery" {
    var h = try Harness.init();
    defer h.deinit();
    try h.seed();

    const missing = try std.fs.path.join(allocator, &.{ h.root, "missing.db" });
    defer allocator.free(missing);
    try std.testing.expectError(error.DatabaseNotFound, h.run(&.{ "delete", "room:a", "--yes", "--db", missing }));
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(std.testing.io, missing, .{}));

    const copy = try std.fs.path.join(allocator, &.{ h.root, "copy.db" });
    defer allocator.free(copy);
    // zwanzig-disable-next-line: sentinel-alloc
    const copy_z = try allocator.dupeSentinel(u8, copy, 0);
    defer allocator.free(copy_z);
    {
        var other = try sqlite.Db.init(.{ .mode = .{ .File = copy_z }, .open_flags = .{ .write = true, .create = true } });
        defer other.deinit();
        try other.exec("CREATE TABLE _zync_namespaces (id INTEGER PRIMARY KEY, name TEXT NOT NULL UNIQUE) STRICT", .{}, .{});
        try other.exec("INSERT INTO _zync_namespaces (id, name) VALUES (0, '$global'), (1, 'room:a')", .{}, .{});
        try other.exec(applied_schema_sql, .{}, .{});
        try other.exec(applied_row_sql, .{}, .{});
    }
    const journal_path = try std.fmt.allocPrint(allocator, "{s}.reset-journal", .{copy});
    defer allocator.free(journal_path);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = journal_path, .data = "pending" });
    try std.testing.expectError(error.RecoveryPending, h.run(&.{ "delete", "room:a", "--yes", "--db", copy }));

    try std.Io.Dir.cwd().deleteFile(std.testing.io, journal_path);
    try h.runOk(&.{ "delete", "room:a", "--yes", "--db", copy });
    try h.expectOutput("Deleted namespace room:a (id 1)");
    try std.testing.expectEqual(@as(i64, 1), try h.int("SELECT count(*) FROM _zync_namespaces WHERE name = 'room:a'"));
}

test "namespace cli: a plain database is refused" {
    var h = try Harness.init();
    defer h.deinit();
    {
        var db = try h.openDb(true);
        defer db.deinit();
        try db.exec("CREATE TABLE other (id INTEGER PRIMARY KEY)", .{}, .{});
    }
    try std.testing.expectError(error.NotZyncBaseDatabase, h.run(&.{ "delete", "room:a", "--yes" }));
    try h.expectOutput("not a ZyncBase database");
}

test "namespace cli: database without an applied schema is refused" {
    var h = try Harness.init();
    defer h.deinit();
    try h.seed();
    try h.exec("DROP TABLE _zync_schema");

    try std.testing.expectError(error.NotZyncBaseDatabase, h.run(&.{ "delete", "room:a", "--yes" }));
    try h.expectOutput("not a ZyncBase database");
    try std.testing.expectEqual(@as(i64, 3), try h.int("SELECT count(*) FROM _zync_namespaces"));
    try std.testing.expectEqual(@as(i64, 3), try h.int("SELECT count(*) FROM users"));
}

test "namespace cli: implicit foreign key target is refused" {
    var h = try Harness.init();
    defer h.deinit();
    try h.seed();
    try h.exec("CREATE TABLE implicit_parent (id INTEGER NOT NULL, x INTEGER NOT NULL, namespace_id INTEGER NOT NULL, PRIMARY KEY (id, x))");
    try h.exec("CREATE TABLE implicit_child (id INTEGER PRIMARY KEY, namespace_id INTEGER NOT NULL, a INTEGER NOT NULL, b INTEGER NOT NULL, FOREIGN KEY (a, b) REFERENCES implicit_parent)");
    try h.exec("INSERT INTO implicit_parent (id, x, namespace_id) VALUES (1, 2, 1)");
    try h.exec("INSERT INTO implicit_child (id, namespace_id, a, b) VALUES (1, 2, 1, 2)");

    try std.testing.expectError(error.UnsupportedForeignKeyShape, h.run(&.{ "delete", "room:a", "--yes" }));
    try std.testing.expectEqual(@as(i64, 3), try h.int("SELECT count(*) FROM _zync_namespaces"));
    try std.testing.expectEqual(@as(i64, 3), try h.int("SELECT count(*) FROM users"));
    try std.testing.expectEqual(@as(i64, 1), try h.int("SELECT count(*) FROM implicit_child"));
}

test "namespace cli: report failure after commit identifies committed deletion" {
    var h = try Harness.init();
    defer h.deinit();
    try h.seed();

    var empty: [0]u8 = .{};
    var buffer: [1024]u8 = undefined;
    const buffers = [_][]u8{ &empty, &buffer };
    const names = [_][]const u8{ "room:a", "room:b" };
    for (buffers, names, 0..) |out_buffer, name, i| {
        var out: Writer = .{ .buffer = out_buffer, .vtable = &failing_vtable };
        const cmd = try namespace_cli.parse(&.{ "delete", name, "--yes" });
        try std.testing.expectError(error.NamespaceDeletedReportFailed, namespace_cli.execute(.{
            .io = std.testing.io,
            .allocator = allocator,
            .config = &h.config,
            .out = &out,
        }, cmd));
        const expected: i64 = if (i == 0) 2 else 1;
        try std.testing.expectEqual(expected, try h.int("SELECT count(*) FROM _zync_namespaces"));
        try std.testing.expectEqual(@as(i64, 0), try h.int("SELECT count(*) FROM users WHERE namespace_id = 1"));
    }
}
