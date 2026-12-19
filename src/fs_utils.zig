const std = @import("std");

/// Resolves symlinks and `.`/`..`; missing paths resolve their nearest
/// existing ancestor and append the missing components. A dangling terminal
/// symlink resolves to its target.
pub fn resolvePath(io: std.Io, arena: std.mem.Allocator, path: []const u8) std.Io.Dir.RealPathFileAllocError![]const u8 {
    return std.Io.Dir.cwd().realPathFileAlloc(io, path, arena) catch |err| switch (err) {
        error.FileNotFound => try resolveMissing(io, arena, path),
        else => return err,
    };
}

fn resolveMissing(io: std.Io, arena: std.mem.Allocator, path: []const u8) std.Io.Dir.RealPathFileAllocError![]const u8 {
    const dir = std.fs.path.dirname(path) orelse ".";
    const base = std.fs.path.basename(path);
    if (std.mem.eql(u8, dir, path) or base.len == 0 or
        std.mem.eql(u8, base, ".") or std.mem.eql(u8, base, ".."))
    {
        return std.fs.path.resolve(arena, &.{path});
    }
    if (std.Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false })) |st| {
        if (st.kind == .sym_link) {
            var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
            if (std.Io.Dir.cwd().readLink(io, path, &buf)) |len| {
                const target = buf[0..len];
                const joined = if (std.fs.path.isAbsolute(target))
                    target
                else
                    try std.fs.path.join(arena, &.{ dir, target });
                return resolvePath(io, arena, joined);
            } else |_| {}
        }
    } else |_| {}
    const resolved_dir = try resolvePath(io, arena, dir);
    return std.fs.path.join(arena, &.{ resolved_dir, base });
}

/// Same component walk as `std.Io.Dir.createDirPath`, but with a hard
/// iteration bound. The stdlib version loops forever when an existing
/// parent's child cannot be created (e.g. `/proc/...` on Linux: mkdir EEXIST
/// on `/proc` → walk down → ENOENT on child → walk up → EEXIST → ...).
pub fn createDirPathBounded(io: std.Io, path: []const u8) !void {
    const dir = std.Io.Dir.cwd();
    var it = std.fs.path.componentIterator(path);
    var component = it.last() orelse return error.InvalidDataDir;
    var budget: usize = 256;
    while (true) {
        budget -= 1;
        if (budget == 0) return error.InvalidDataDir;
        if (dir.createDir(io, component.path, .default_dir)) |_| {
            component = it.next() orelse return;
        } else |err| switch (err) {
            error.PathAlreadyExists => {
                const st = try dir.statFile(io, component.path, .{ .follow_symlinks = true });
                if (st.kind != .directory) return error.NotDir;
                component = it.next() orelse return;
            },
            error.FileNotFound => {
                component = it.previous() orelse return err;
            },
            else => return err,
        }
    }
}
