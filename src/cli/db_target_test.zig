//! Database target resolution and locking for CLI commands. Paths are
//! lexical; a symlinked database file is refused.

const std = @import("std");

const db_target = @import("db_target.zig");
const DataLock = @import("../data_lock.zig").DataLock;

const allocator = std.testing.allocator;

const Harness = struct {
    tmp: std.testing.TmpDir,
    root: []u8,

    fn init() !Harness {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const root = try std.fs.path.join(allocator, &.{ ".zig-cache/tmp", tmp.sub_path[0..] });
        errdefer allocator.free(root);
        try std.Io.Dir.cwd().createDirPath(std.testing.io, root);
        return .{ .tmp = tmp, .root = root };
    }

    fn deinit(self: *Harness) void {
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn p(self: *Harness, parts: []const []const u8) ![]u8 {
        var list: [8][]const u8 = undefined;
        list[0] = self.root;
        for (parts, 0..) |part, i| list[i + 1] = part;
        return std.fs.path.join(allocator, list[0 .. parts.len + 1]);
    }
};

fn makeDir(path: []const u8) !void {
    try std.Io.Dir.cwd().createDirPath(std.testing.io, path);
}

fn writeFile(path: []const u8, data: []const u8) !void {
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = data });
}

fn symlinkAbsolute(target: []const u8, link_path: []const u8) !void {
    const absolute = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, target, allocator);
    defer allocator.free(absolute);
    try std.Io.Dir.cwd().symLink(std.testing.io, absolute, link_path, .{});
}

fn openOk(
    arena: std.mem.Allocator,
    data_dir: []const u8,
    db_arg: ?[]const u8,
    options: db_target.Options,
) !db_target.Session {
    var failed_dir: ?[]const u8 = null;
    const session = try db_target.open(std.testing.io, arena, allocator, data_dir, db_arg, options, &failed_dir);
    try std.testing.expect(failed_dir == null);
    return session;
}

test "db target: resolves configured and explicit databases lexically" {
    var h = try Harness.init();
    defer h.deinit();
    const data_dir = try h.p(&.{"data"});
    defer allocator.free(data_dir);
    const configured_raw = try h.p(&.{ "data", "zyncbase.db" });
    defer allocator.free(configured_raw);
    const copy_path = try h.p(&.{ "external", "copy.db" });
    defer allocator.free(copy_path);
    try makeDir(data_dir);

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const configured = try db_target.resolve(arena, data_dir, null);
    try std.testing.expect(configured.is_configured);
    try std.testing.expectEqualStrings(configured_raw, configured.db_path);

    const alias = try h.p(&.{ "data", "..", "data", "zyncbase.db" });
    defer allocator.free(alias);
    const aliased = try db_target.resolve(arena, data_dir, alias);
    try std.testing.expect(aliased.is_configured);
    try std.testing.expectEqualStrings(alias, aliased.db_path);

    const copy = try db_target.resolve(arena, data_dir, copy_path);
    try std.testing.expect(!copy.is_configured);
    try std.testing.expectEqualStrings(copy_path, copy.db_path);
}

test "db target: locks the target directory" {
    var h = try Harness.init();
    defer h.deinit();
    const data_dir = try h.p(&.{"data"});
    defer allocator.free(data_dir);
    const external_dir = try h.p(&.{"external"});
    defer allocator.free(external_dir);
    const copy_path = try h.p(&.{ "external", "copy.db" });
    defer allocator.free(copy_path);
    try makeDir(data_dir);
    try makeDir(external_dir);
    try writeFile(copy_path, "copy");

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    {
        var held = try DataLock.acquire(std.testing.io, allocator, data_dir);
        defer held.release(std.testing.io);
        var failed_dir: ?[]const u8 = null;
        try std.testing.expectError(
            error.DataDirLocked,
            db_target.open(std.testing.io, arena, allocator, data_dir, null, .{ .mode = .exclusive }, &failed_dir),
        );
        try std.testing.expectEqualStrings(data_dir, failed_dir orelse return error.TestExpectedValue);
        // An external target locks only its own directory.
        var session = try openOk(arena, data_dir, copy_path, .{ .mode = .exclusive });
        defer session.release(std.testing.io);
        try std.testing.expectError(error.DataDirLocked, DataLock.acquire(std.testing.io, allocator, external_dir));
    }
    {
        var held = try DataLock.acquire(std.testing.io, allocator, external_dir);
        defer held.release(std.testing.io);
        var failed_dir: ?[]const u8 = null;
        try std.testing.expectError(
            error.DataDirLocked,
            db_target.open(std.testing.io, arena, allocator, data_dir, copy_path, .{ .mode = .exclusive }, &failed_dir),
        );
        try std.testing.expectEqualStrings(external_dir, failed_dir orelse return error.TestExpectedValue);
    }
}

test "db target: a symlinked database file is refused" {
    var h = try Harness.init();
    defer h.deinit();
    const data_dir = try h.p(&.{"data"});
    defer allocator.free(data_dir);
    const external_dir = try h.p(&.{"external"});
    defer allocator.free(external_dir);
    const configured_raw = try h.p(&.{ "data", "zyncbase.db" });
    defer allocator.free(configured_raw);
    const real_path = try h.p(&.{ "external", "real.db" });
    defer allocator.free(real_path);
    const alias_path = try h.p(&.{ "external", "alias.db" });
    defer allocator.free(alias_path);
    try makeDir(data_dir);
    try makeDir(external_dir);
    try writeFile(real_path, "real");
    try symlinkAbsolute(real_path, configured_raw);
    try symlinkAbsolute(real_path, alias_path);

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var failed_dir: ?[]const u8 = null;
    try std.testing.expectError(
        error.DatabaseSymlink,
        db_target.open(std.testing.io, arena, allocator, data_dir, null, .{ .mode = .exclusive }, &failed_dir),
    );
    try std.testing.expectError(
        error.DatabaseSymlink,
        db_target.open(std.testing.io, arena, allocator, data_dir, alias_path, .{ .mode = .exclusive }, &failed_dir),
    );
    // The refusal released the lock it took.
    var probe = try DataLock.acquire(std.testing.io, allocator, data_dir);
    probe.release(std.testing.io);
}
