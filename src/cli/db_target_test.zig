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

fn expectLocked(
    arena: std.mem.Allocator,
    data_dir: []const u8,
    db_arg: ?[]const u8,
    options: db_target.Options,
    dir: []const u8,
) !void {
    var failed_dir: ?[]const u8 = null;
    try std.testing.expectError(
        error.DataDirLocked,
        db_target.open(std.testing.io, arena, allocator, data_dir, db_arg, options, &failed_dir),
    );
    try std.testing.expectEqualStrings(dir, failed_dir orelse return error.TestExpectedValue);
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
    try std.testing.expectEqualStrings(canonical_configured, configured.configured_db.?);
    try std.testing.expectEqualStrings(canonical_configured, configured.db_path);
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
    try std.testing.expectEqualStrings(canonical_data, linked.target_dir);

    const fresh_dir = try h.p(&.{"fresh"});
    defer allocator.free(fresh_dir);
    try makeDir(fresh_dir);
    const fresh = try db_target.resolve(std.testing.io, arena, fresh_dir, null);
    try std.testing.expect(fresh.is_configured);
    try std.testing.expect(fresh.target_dir.len > 0);

    const fresh_real = try h.p(&.{"fresh-real"});
    defer allocator.free(fresh_real);
    const fresh_link = try h.p(&.{"fresh-link"});
    defer allocator.free(fresh_link);
    try makeDir(fresh_real);
    try symlinkAbsolute(fresh_real, fresh_link);
    const canonical_fresh = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, fresh_real, allocator);
    defer allocator.free(canonical_fresh);
    const fresh_db = try std.fs.path.join(allocator, &.{ canonical_fresh, "zyncbase.db" });
    defer allocator.free(fresh_db);
    const fresh_via_link = try db_target.resolve(std.testing.io, arena, fresh_link, null);
    try std.testing.expect(fresh_via_link.is_configured);
    try std.testing.expectEqualStrings(canonical_fresh, fresh_via_link.target_dir);
    try std.testing.expectEqualStrings(fresh_db, fresh_via_link.configured_db.?);
    try std.testing.expectEqualStrings(fresh_db, fresh_via_link.db_path);
    const fresh_explicit = try db_target.resolve(std.testing.io, arena, fresh_link, fresh_db);
    try std.testing.expect(fresh_explicit.is_configured);
    try std.testing.expectEqualStrings(fresh_db, fresh_explicit.db_path);

    const external_link = try h.p(&.{"external-link"});
    defer allocator.free(external_link);
    try symlinkAbsolute(external_dir, external_link);
    const missing_external = try h.p(&.{ "external-link", "missing.db" });
    defer allocator.free(missing_external);
    const expected_missing = try std.fs.path.join(allocator, &.{ canonical_external, "missing.db" });
    defer allocator.free(expected_missing);
    const resolved_missing = try db_target.resolve(std.testing.io, arena, data_dir, missing_external);
    try std.testing.expectEqualStrings(expected_missing, resolved_missing.db_path);
    try std.testing.expectEqualStrings(canonical_external, resolved_missing.target_dir);

    try std.Io.Dir.cwd().deleteFile(std.testing.io, configured_raw);
    try symlinkAbsolute(real_path, configured_raw);
    const symlinked = try db_target.resolve(std.testing.io, arena, data_dir, null);
    try std.testing.expect(symlinked.is_configured);
    try std.testing.expectEqualStrings(configured_raw, symlinked.configured_db_raw);
    try std.testing.expectEqualStrings(canonical_real, symlinked.configured_db.?);
    try std.testing.expectEqualStrings(canonical_external, symlinked.target_dir);

    // Dangling terminal symlink: target file absent, target directory present.
    const dangling_target = try std.fs.path.join(allocator, &.{ canonical_external, "new.db" });
    defer allocator.free(dangling_target);
    try std.Io.Dir.cwd().deleteFile(std.testing.io, configured_raw);
    try std.Io.Dir.cwd().symLink(std.testing.io, dangling_target, configured_raw, .{});
    const dangling = try db_target.resolve(std.testing.io, arena, data_dir, null);
    try std.testing.expect(dangling.is_configured);
    try std.testing.expectEqualStrings(dangling_target, dangling.configured_db.?);
    try std.testing.expectEqualStrings(dangling_target, dangling.db_path);
    try std.testing.expectEqualStrings(canonical_external, dangling.target_dir);

    const dangling_direct = try db_target.resolve(std.testing.io, arena, data_dir, dangling_target);
    try std.testing.expect(dangling_direct.is_configured);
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

    const canonical_data = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, data_dir, allocator);
    defer allocator.free(canonical_data);
    const canonical_external = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, external_dir, allocator);
    defer allocator.free(canonical_external);

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    {
        var held = try DataLock.acquire(std.testing.io, allocator, data_dir);
        defer held.release(std.testing.io);
        try expectLocked(arena, data_dir, null, .{ .mode = .exclusive }, data_dir);
        try expectLocked(arena, data_dir, null, .{ .mode = .shared }, data_dir);
    }
    {
        var session = try openOk(arena, data_dir, null, .{ .mode = .exclusive });
        try expectLocked(arena, data_dir, null, .{ .mode = .exclusive }, data_dir);
        try expectLocked(arena, data_dir, null, .{ .mode = .shared }, data_dir);
        session.release(std.testing.io);
    }

    const linked_dir = try h.p(&.{"data-link"});
    defer allocator.free(linked_dir);
    try symlinkAbsolute(data_dir, linked_dir);
    {
        var held = try DataLock.acquire(std.testing.io, allocator, linked_dir);
        defer held.release(std.testing.io);
        try expectLocked(arena, linked_dir, null, .{ .mode = .exclusive }, linked_dir);
    }
    {
        var session = try openOk(arena, linked_dir, null, .{ .mode = .exclusive });
        try std.testing.expectEqualStrings(canonical_data, session.target.target_dir);
        session.release(std.testing.io);
    }

    const alias_path = try h.p(&.{ "data", "alias.db" });
    defer allocator.free(alias_path);
    try symlinkAbsolute(copy_path, alias_path);
    {
        var held = try DataLock.acquire(std.testing.io, allocator, data_dir);
        defer held.release(std.testing.io);
        var session = try openOk(arena, data_dir, alias_path, .{ .mode = .exclusive });
        try std.testing.expect(!session.target.is_configured);
        try std.testing.expectEqualStrings(canonical_external, session.target.target_dir);
        session.release(std.testing.io);
    }
    {
        var held = try DataLock.acquire(std.testing.io, allocator, canonical_external);
        defer held.release(std.testing.io);
        try expectLocked(arena, data_dir, alias_path, .{ .mode = .exclusive }, canonical_external);
    }

    try std.Io.Dir.cwd().deleteFile(std.testing.io, configured_raw);
    try symlinkAbsolute(real_path, configured_raw);
    const symlinked = try db_target.resolve(std.testing.io, arena, data_dir, null);
    try std.testing.expect(symlinked.is_configured);
    try std.testing.expectEqualStrings(canonical_external, symlinked.target_dir);
    {
        var held = try DataLock.acquire(std.testing.io, allocator, data_dir);
        defer held.release(std.testing.io);
        try expectLocked(arena, data_dir, null, .{ .mode = .exclusive }, data_dir);
    }
    {
        var held = try DataLock.acquire(std.testing.io, allocator, symlinked.target_dir);
        defer held.release(std.testing.io);
        try expectLocked(arena, data_dir, null, .{ .mode = .exclusive }, symlinked.target_dir);
        var probe = try DataLock.acquire(std.testing.io, allocator, symlinked.data_dir);
        probe.release(std.testing.io);
    }
    {
        var session = try openOk(arena, data_dir, null, .{ .mode = .exclusive });
        try expectLocked(arena, data_dir, null, .{ .mode = .exclusive }, data_dir);
        try std.testing.expectError(error.DataDirLocked, DataLock.acquire(std.testing.io, allocator, symlinked.target_dir));
        session.release(std.testing.io);
        var after_data = try DataLock.acquire(std.testing.io, allocator, symlinked.data_dir);
        after_data.release(std.testing.io);
        var after_target = try DataLock.acquire(std.testing.io, allocator, symlinked.target_dir);
        after_target.release(std.testing.io);
    }
    {
        var shared = try openOk(arena, data_dir, null, .{ .mode = .shared });
        var shared_again = try openOk(arena, data_dir, null, .{ .mode = .shared });
        try expectLocked(arena, data_dir, null, .{ .mode = .exclusive }, data_dir);
        shared_again.release(std.testing.io);
        shared.release(std.testing.io);
    }
}

test "db target: recovery locks the restored symlink target" {
    var h = try Harness.init();
    defer h.deinit();
    const data_dir = try h.p(&.{"data"});
    defer allocator.free(data_dir);
    const external_dir = try h.p(&.{"external"});
    defer allocator.free(external_dir);
    const real_path = try h.p(&.{ "external", "real.db" });
    defer allocator.free(real_path);
    const configured_raw = try h.p(&.{ "data", "zyncbase.db" });
    defer allocator.free(configured_raw);
    const safety_path = try std.fmt.allocPrint(allocator, "{s}.pre-restore-12345", .{configured_raw});
    defer allocator.free(safety_path);
    const journal_path = try std.fmt.allocPrint(allocator, "{s}.restore-journal", .{configured_raw});
    defer allocator.free(journal_path);
    try makeDir(data_dir);
    try makeDir(external_dir);
    try writeFile(real_path, "real");

    const canonical_data = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, data_dir, allocator);
    defer allocator.free(canonical_data);
    const canonical_external = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, external_dir, allocator);
    defer allocator.free(canonical_external);
    const canonical_real = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, real_path, allocator);
    defer allocator.free(canonical_real);

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try symlinkAbsolute(real_path, safety_path);
    try writeFile(journal_path, "zyncbase-restore-v1\n12345\n");

    {
        var held = try DataLock.acquire(std.testing.io, allocator, canonical_external);
        defer held.release(std.testing.io);
        try expectLocked(arena, data_dir, null, .{ .mode = .exclusive, .recover = true }, canonical_external);
        var probe = try DataLock.acquire(std.testing.io, allocator, canonical_data);
        probe.release(std.testing.io);
    }

    try std.Io.Dir.cwd().deleteFile(std.testing.io, configured_raw);
    try symlinkAbsolute(real_path, safety_path);
    try writeFile(journal_path, "zyncbase-restore-v1\n12345\n");

    var session = try openOk(arena, data_dir, null, .{ .mode = .exclusive, .recover = true });
    try std.testing.expectEqualStrings(canonical_real, session.target.configured_db.?);
    try std.testing.expectEqualStrings(canonical_real, session.target.db_path);
    try std.testing.expectEqualStrings(canonical_external, session.target.target_dir);
    try std.testing.expectError(error.DataDirLocked, DataLock.acquire(std.testing.io, allocator, canonical_data));
    try std.testing.expectError(error.DataDirLocked, DataLock.acquire(std.testing.io, allocator, canonical_external));
    session.release(std.testing.io);
    var after_data = try DataLock.acquire(std.testing.io, allocator, canonical_data);
    after_data.release(std.testing.io);
    var after_external = try DataLock.acquire(std.testing.io, allocator, canonical_external);
    after_external.release(std.testing.io);
}

test "db target: recovery re-resolves a symlink replaced by a data-dir file" {
    var h = try Harness.init();
    defer h.deinit();
    const data_dir = try h.p(&.{"data"});
    defer allocator.free(data_dir);
    const external_dir = try h.p(&.{"external"});
    defer allocator.free(external_dir);
    const real_path = try h.p(&.{ "external", "real.db" });
    defer allocator.free(real_path);
    const configured_raw = try h.p(&.{ "data", "zyncbase.db" });
    defer allocator.free(configured_raw);
    const safety_path = try std.fmt.allocPrint(allocator, "{s}.pre-restore-12345", .{configured_raw});
    defer allocator.free(safety_path);
    const journal_path = try std.fmt.allocPrint(allocator, "{s}.restore-journal", .{configured_raw});
    defer allocator.free(journal_path);
    try makeDir(data_dir);
    try makeDir(external_dir);
    try writeFile(real_path, "real");
    try symlinkAbsolute(real_path, configured_raw);
    try writeFile(safety_path, "replacement");
    try writeFile(journal_path, "zyncbase-restore-v1\n12345\n");

    const canonical_data = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, data_dir, allocator);
    defer allocator.free(canonical_data);
    const canonical_external = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, external_dir, allocator);
    defer allocator.free(canonical_external);
    const canonical_configured = try std.fs.path.join(allocator, &.{ canonical_data, "zyncbase.db" });
    defer allocator.free(canonical_configured);

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var session = try openOk(arena, data_dir, null, .{ .mode = .exclusive, .recover = true });
    try std.testing.expectEqualStrings(canonical_configured, session.target.configured_db.?);
    try std.testing.expectEqualStrings(canonical_configured, session.target.db_path);
    try std.testing.expectEqualStrings(canonical_data, session.target.target_dir);
    try std.testing.expectError(error.DataDirLocked, DataLock.acquire(std.testing.io, allocator, canonical_data));
    var external_probe = try DataLock.acquire(std.testing.io, allocator, canonical_external);
    external_probe.release(std.testing.io);
    session.release(std.testing.io);
    var after_data = try DataLock.acquire(std.testing.io, allocator, canonical_data);
    after_data.release(std.testing.io);
}

test "db target: explicit target resolves when configured path cannot" {
    var h = try Harness.init();
    defer h.deinit();
    const data_dir = try h.p(&.{"data"});
    defer allocator.free(data_dir);
    const configured_raw = try h.p(&.{ "data", "zyncbase.db" });
    defer allocator.free(configured_raw);
    const copy_path = try h.p(&.{"copy.db"});
    defer allocator.free(copy_path);
    try makeDir(data_dir);
    try writeFile(copy_path, "copy");
    try std.Io.Dir.cwd().symLink(std.testing.io, "zyncbase.db", configured_raw, .{});

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try std.testing.expectError(error.SymLinkLoop, db_target.resolve(std.testing.io, arena, data_dir, null));
    const canonical_copy = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, copy_path, arena);
    const target = try db_target.resolve(std.testing.io, arena, data_dir, copy_path);
    try std.testing.expect(!target.is_configured);
    try std.testing.expect(target.configured_db == null);
    try std.testing.expectEqualStrings(canonical_copy, target.db_path);

    var held = try DataLock.acquire(std.testing.io, allocator, data_dir);
    defer held.release(std.testing.io);
    var session = try openOk(arena, data_dir, copy_path, .{ .mode = .exclusive });
    session.release(std.testing.io);
}
