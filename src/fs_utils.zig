const std = @import("std");

/// True when the final component of `path` exists and is a symlink.
/// Database files must not be symlinks (see `db_target.open`); symlinked
/// directories are fine and need no handling.
pub fn isSymlink(io: std.Io, path: []const u8) !bool {
    const st = std.Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    return st.kind == .sym_link;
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
