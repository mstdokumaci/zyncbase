//! Database target resolution and lock-set selection for CLI commands.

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

fn writeFile(path: []const u8, data: []const u8) !void {
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = data });
}

fn makeDir(path: []const u8) !void {
    try std.Io.Dir.cwd().createDirPath(std.testing.io, path);
}

fn symlinkAbsolute(target: []const u8, link_path: []const u8) !void {
    const absolute = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, target, allocator);
    defer allocator.free(absolute);
    try std.Io.Dir.cwd().symLink(std.testing.io, absolute, link_path, .{});
}

fn expectLocked(target: db_target.Target, mode: db_target.LockMode, dir: []const u8) !void {
    var failed_dir: ?[]const u8 = null;
    try std.testing.expectError(error.DataDirLocked, db_target.LockSet.acquire(std.testing.io, allocator, target, mode, &failed_dir));
    try std.testing.expectEqualStrings(dir, failed_dir orelse return error.TestExpectedValue);
}

test "db target: resolves configured and explicit databases" {
    var h = try Harness.init();
    defer h.deinit();
    const data_dir = try h.p(&.{"data"});
    defer allocator.free(data_dir);
    const external_dir = try h.p(&.{"external"});
    defer allocator.free(external_dir);
    const configured_raw = try h.p(&.{ "data", "zyncbase.db" });
    defer allocator.free(configured_raw);
    const copy_path = try h.p(&.{ "external", "copy.db" });
    defer allocator.free(copy_path);
    const real_path = try h.p(&.{ "external", "real.db" });
    defer allocator.free(real_path);
    try makeDir(data_dir);
    try makeDir(external_dir);
    try writeFile(configured_raw, "db");
    try writeFile(copy_path, "copy");
    try writeFile(real_path, "real");

    const canonical_data = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, data_dir, allocator);
    defer allocator.free(canonical_data);
    const canonical_external = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, external_dir, allocator);
    defer allocator.free(canonical_external);
    const canonical_configured = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, configured_raw, allocator);
    defer allocator.free(canonical_configured);
    const canonical_copy = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, copy_path, allocator);
    defer allocator.free(canonical_copy);
    const canonical_real = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, real_path, allocator);
    defer allocator.free(canonical_real);

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const configured = try db_target.resolve(std.testing.io, arena, data_dir, null);
    try std.testing.expect(configured.is_configured);
    try std.testing.expectEqualStrings(data_dir, configured.data_dir);
    try std.testing.expectEqualStrings(configured_raw, configured.configured_db_raw);
    try std.testing.expectEqualStrings(canonical_configured, configured.configured_db);
    try std.testing.expectEqualStrings(canonical_configured, configured.db_path);
    try std.testing.expectEqualStrings(canonical_data, configured.configured_dir);
    try std.testing.expectEqualStrings(canonical_data, configured.target_dir);

    const direct = try db_target.resolve(std.testing.io, arena, data_dir, canonical_configured);
    try std.testing.expect(direct.is_configured);
    try std.testing.expectEqualStrings(canonical_configured, direct.db_path);

    const copy = try db_target.resolve(std.testing.io, arena, data_dir, copy_path);
    try std.testing.expect(!copy.is_configured);
    try std.testing.expectEqualStrings(canonical_copy, copy.db_path);
    try std.testing.expectEqualStrings(canonical_external, copy.target_dir);

    const alias_path = try h.p(&.{"alias.db"});
    defer allocator.free(alias_path);
    try symlinkAbsolute(configured_raw, alias_path);
    const alias = try db_target.resolve(std.testing.io, arena, data_dir, alias_path);
    try std.testing.expect(alias.is_configured);
    try std.testing.expectEqualStrings(canonical_configured, alias.db_path);
    try std.testing.expectEqualStrings(canonical_data, alias.target_dir);

    const missing = try h.p(&.{"missing.db"});
    defer allocator.free(missing);
    const absent = try db_target.resolve(std.testing.io, arena, data_dir, missing);
    try std.testing.expect(!absent.is_configured);
    try std.testing.expect(std.mem.endsWith(u8, absent.db_path, "missing.db"));

    const linked_dir = try h.p(&.{"data-link"});
    defer allocator.free(linked_dir);
    try symlinkAbsolute(data_dir, linked_dir);
    const linked = try db_target.resolve(std.testing.io, arena, linked_dir, null);
    try std.testing.expect(linked.is_configured);
    try std.testing.expectEqualStrings(canonical_data, linked.configured_dir);
    try std.testing.expectEqualStrings(canonical_data, linked.target_dir);

    const fresh_dir = try h.p(&.{"fresh"});
    defer allocator.free(fresh_dir);
    try makeDir(fresh_dir);
    const fresh = try db_target.resolve(std.testing.io, arena, fresh_dir, null);
    try std.testing.expect(fresh.is_configured);
    try std.testing.expect(fresh.configured_dir.len > 0);
    try std.testing.expectEqualStrings(fresh.configured_dir, fresh.target_dir);

    try std.Io.Dir.cwd().deleteFile(std.testing.io, configured_raw);
    try symlinkAbsolute(real_path, configured_raw);
    const symlinked = try db_target.resolve(std.testing.io, arena, data_dir, null);
    try std.testing.expect(symlinked.is_configured);
    try std.testing.expectEqualStrings(configured_raw, symlinked.configured_db_raw);
    try std.testing.expectEqualStrings(canonical_real, symlinked.configured_db);
    try std.testing.expectEqualStrings(canonical_data, symlinked.configured_dir);
    try std.testing.expectEqualStrings(canonical_external, symlinked.target_dir);
}

test "db target: locks configured data directory and resolved target directory" {
    var h = try Harness.init();
    defer h.deinit();
    const data_dir = try h.p(&.{"data"});
    defer allocator.free(data_dir);
    const external_dir = try h.p(&.{"external"});
    defer allocator.free(external_dir);
    const configured_raw = try h.p(&.{ "data", "zyncbase.db" });
    defer allocator.free(configured_raw);
    const copy_path = try h.p(&.{ "external", "copy.db" });
    defer allocator.free(copy_path);
    const real_path = try h.p(&.{ "external", "real.db" });
    defer allocator.free(real_path);
    try makeDir(data_dir);
    try makeDir(external_dir);
    try writeFile(configured_raw, "db");
    try writeFile(copy_path, "copy");
    try writeFile(real_path, "real");

    const canonical_external = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, external_dir, allocator);
    defer allocator.free(canonical_external);

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const configured = try db_target.resolve(std.testing.io, arena, data_dir, null);
    {
        var held = try DataLock.acquire(std.testing.io, allocator, data_dir);
        defer held.release(std.testing.io);
        try expectLocked(configured, .exclusive, data_dir);
        try expectLocked(configured, .shared, data_dir);
    }
    {
        var failed_dir: ?[]const u8 = null;
        var locks = try db_target.LockSet.acquire(std.testing.io, allocator, configured, .exclusive, &failed_dir);
        try std.testing.expect(failed_dir == null);
        try expectLocked(configured, .exclusive, data_dir);
        try std.testing.expectError(error.DataDirLocked, db_target.LockSet.acquire(std.testing.io, allocator, configured, .shared, &failed_dir));
        locks.release(std.testing.io);
    }

    const linked_dir = try h.p(&.{"data-link"});
    defer allocator.free(linked_dir);
    try symlinkAbsolute(data_dir, linked_dir);
    const linked = try db_target.resolve(std.testing.io, arena, linked_dir, null);
    try std.testing.expectEqualStrings(linked.configured_dir, linked.target_dir);
    {
        var held = try DataLock.acquire(std.testing.io, allocator, linked_dir);
        defer held.release(std.testing.io);
        try expectLocked(linked, .exclusive, linked_dir);
    }
    {
        var failed_dir: ?[]const u8 = null;
        var locks = try db_target.LockSet.acquire(std.testing.io, allocator, linked, .exclusive, &failed_dir);
        locks.release(std.testing.io);
    }

    const alias_path = try h.p(&.{ "data", "alias.db" });
    defer allocator.free(alias_path);
    try symlinkAbsolute(copy_path, alias_path);
    const external = try db_target.resolve(std.testing.io, arena, data_dir, alias_path);
    try std.testing.expect(!external.is_configured);
    try std.testing.expectEqualStrings(canonical_external, external.target_dir);
    {
        var held = try DataLock.acquire(std.testing.io, allocator, data_dir);
        defer held.release(std.testing.io);
        var failed_dir: ?[]const u8 = null;
        var locks = try db_target.LockSet.acquire(std.testing.io, allocator, external, .exclusive, &failed_dir);
        try std.testing.expect(failed_dir == null);
        locks.release(std.testing.io);
    }
    {
        var held = try DataLock.acquire(std.testing.io, allocator, external.target_dir);
        defer held.release(std.testing.io);
        try expectLocked(external, .exclusive, external.target_dir);
    }

    try std.Io.Dir.cwd().deleteFile(std.testing.io, configured_raw);
    try symlinkAbsolute(real_path, configured_raw);
    const symlinked = try db_target.resolve(std.testing.io, arena, data_dir, null);
    try std.testing.expect(symlinked.is_configured);
    try std.testing.expect(!std.mem.eql(u8, symlinked.configured_dir, symlinked.target_dir));
    {
        var held = try DataLock.acquire(std.testing.io, allocator, data_dir);
        defer held.release(std.testing.io);
        try expectLocked(symlinked, .exclusive, data_dir);
    }
    {
        var held = try DataLock.acquire(std.testing.io, allocator, symlinked.target_dir);
        defer held.release(std.testing.io);
        try expectLocked(symlinked, .exclusive, symlinked.target_dir);
        var probe = try DataLock.acquire(std.testing.io, allocator, symlinked.data_dir);
        probe.release(std.testing.io);
    }
    {
        var failed_dir: ?[]const u8 = null;
        var locks = try db_target.LockSet.acquire(std.testing.io, allocator, symlinked, .exclusive, &failed_dir);
        try std.testing.expect(failed_dir == null);
        try std.testing.expectError(error.DataDirLocked, DataLock.acquire(std.testing.io, allocator, symlinked.data_dir));
        try std.testing.expectError(error.DataDirLocked, DataLock.acquire(std.testing.io, allocator, symlinked.target_dir));
        locks.release(std.testing.io);
        var after_data = try DataLock.acquire(std.testing.io, allocator, symlinked.data_dir);
        after_data.release(std.testing.io);
        var after_target = try DataLock.acquire(std.testing.io, allocator, symlinked.target_dir);
        after_target.release(std.testing.io);
    }
    {
        var failed_dir: ?[]const u8 = null;
        var shared = try db_target.LockSet.acquire(std.testing.io, allocator, symlinked, .shared, &failed_dir);
        var shared_again = try db_target.LockSet.acquire(std.testing.io, allocator, symlinked, .shared, &failed_dir);
        try std.testing.expectError(error.DataDirLocked, db_target.LockSet.acquire(std.testing.io, allocator, symlinked, .exclusive, &failed_dir));
        shared_again.release(std.testing.io);
        shared.release(std.testing.io);
    }
}
