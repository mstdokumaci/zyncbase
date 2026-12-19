//! Resolves which database a CLI command targets and the directories whose
//! locks protect it.

const std = @import("std");

const backup = @import("../backup.zig");
const DataLock = @import("../data_lock.zig").DataLock;

const Allocator = std.mem.Allocator;

pub const Target = struct {
    data_dir: []const u8,
    configured_db_raw: []const u8,
    configured_db: []const u8,
    configured_dir: []const u8,
    db_path: []const u8,
    target_dir: []const u8,
    is_configured: bool,
};

pub fn resolve(io: std.Io, arena: Allocator, data_dir: []const u8, db_arg: ?[]const u8) !Target {
    const configured_dir = try resolvePath(io, arena, data_dir);
    const configured_db_raw = try backup.dbPath(arena, data_dir);
    const configured_db = try resolvePath(io, arena, configured_db_raw);
    const db_path = if (db_arg) |raw| try resolvePath(io, arena, raw) else configured_db;
    return .{
        .data_dir = data_dir,
        .configured_db_raw = configured_db_raw,
        .configured_db = configured_db,
        .configured_dir = configured_dir,
        .db_path = db_path,
        .target_dir = try resolvePath(io, arena, dirOf(db_path)),
        .is_configured = db_arg == null or std.mem.eql(u8, db_path, configured_db),
    };
}

pub const LockMode = enum { shared, exclusive };

pub const LockSet = struct {
    configured_lock: ?DataLock = null,
    target_lock: ?DataLock = null,

    pub fn acquire(
        io: std.Io,
        allocator: Allocator,
        target: Target,
        mode: LockMode,
        failed_dir: *?[]const u8,
    ) !LockSet {
        var locks = LockSet{};
        errdefer locks.release(io);
        if (target.is_configured) {
            locks.configured_lock = try acquireOne(io, allocator, target.data_dir, mode, failed_dir);
            if (!std.mem.eql(u8, target.configured_dir, target.target_dir)) {
                locks.target_lock = try acquireOne(io, allocator, target.target_dir, mode, failed_dir);
            }
        } else {
            locks.target_lock = try acquireOne(io, allocator, target.target_dir, mode, failed_dir);
        }
        return locks;
    }

    pub fn release(self: *LockSet, io: std.Io) void {
        if (self.target_lock) |*lock| lock.release(io);
        self.target_lock = null;
        if (self.configured_lock) |*lock| lock.release(io);
        self.configured_lock = null;
    }
};

fn acquireOne(
    io: std.Io,
    allocator: Allocator,
    dir: []const u8,
    mode: LockMode,
    failed_dir: *?[]const u8,
) !DataLock {
    const lock = switch (mode) {
        .shared => DataLock.acquireShared(io, allocator, dir),
        .exclusive => DataLock.acquire(io, allocator, dir),
    };
    return lock catch |err| {
        if (err == error.DataDirLocked) failed_dir.* = dir;
        return err;
    };
}

/// Resolves symlinks and `.`/`..`; missing paths fall back to lexical
/// resolution so nonexistent paths still report not-found errors.
pub fn resolvePath(io: std.Io, arena: Allocator, path: []const u8) ![]const u8 {
    return std.Io.Dir.cwd().realPathFileAlloc(io, path, arena) catch |err| switch (err) {
        error.FileNotFound => try std.fs.path.resolve(arena, &.{path}),
        else => return err,
    };
}

fn dirOf(path: []const u8) []const u8 {
    return std.fs.path.dirname(path) orelse ".";
}
