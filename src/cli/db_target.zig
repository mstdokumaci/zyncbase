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

pub const Options = struct {
    mode: LockMode,
    recover: bool = false,
};

pub const Session = struct {
    target: Target,
    locks: LockSet,

    pub fn release(self: *Session, io: std.Io) void {
        self.locks.release(io);
    }
};

/// Acquires the locks protecting the target. Configured targets lock their
/// data directory before recovery and re-resolve the configured database while
/// that lock is held, then lock the resolved target directory if it differs.
pub fn open(
    io: std.Io,
    arena: Allocator,
    allocator: Allocator,
    data_dir: []const u8,
    db_arg: ?[]const u8,
    options: Options,
    failed_dir: *?[]const u8,
) !Session {
    var target = try resolve(io, arena, data_dir, db_arg);
    var locks = LockSet{};
    errdefer locks.release(io);

    if (target.is_configured) {
        locks.configured_lock = try acquireOne(io, allocator, target.data_dir, options.mode, failed_dir);
        if (options.recover) {
            try backup.recoverInterruptedRestore(io, allocator, target.data_dir);
            if (try backup.recoverInterruptedReset(io, allocator, target.data_dir)) |recovered| {
                var info = recovered;
                info.deinit(allocator);
            }
        }
        // Recovery or a restore that finished before the lock may have
        // replaced a symlinked database.
        target.configured_db = try resolvePath(io, arena, target.configured_db_raw);
        target.db_path = if (db_arg) |raw| try resolvePath(io, arena, raw) else target.configured_db;
        target.target_dir = try resolvePath(io, arena, dirOf(target.db_path));
        target.is_configured = db_arg == null or std.mem.eql(u8, target.db_path, target.configured_db);
    }

    if (!target.is_configured or !std.mem.eql(u8, target.configured_dir, target.target_dir)) {
        locks.target_lock = try acquireOne(io, allocator, target.target_dir, options.mode, failed_dir);
    }
    return .{ .target = target, .locks = locks };
}

const LockSet = struct {
    configured_lock: ?DataLock = null,
    target_lock: ?DataLock = null,

    fn release(self: *LockSet, io: std.Io) void {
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

/// Resolves symlinks and `.`/`..`; missing paths resolve their nearest
/// existing ancestor and append the missing components.
pub fn resolvePath(io: std.Io, arena: Allocator, path: []const u8) std.Io.Dir.RealPathFileAllocError![]const u8 {
    return std.Io.Dir.cwd().realPathFileAlloc(io, path, arena) catch |err| switch (err) {
        error.FileNotFound => try resolveMissing(io, arena, path),
        else => return err,
    };
}

fn resolveMissing(io: std.Io, arena: Allocator, path: []const u8) std.Io.Dir.RealPathFileAllocError![]const u8 {
    const dir = dirOf(path);
    const base = std.fs.path.basename(path);
    if (std.mem.eql(u8, dir, path) or base.len == 0 or
        std.mem.eql(u8, base, ".") or std.mem.eql(u8, base, ".."))
    {
        return std.fs.path.resolve(arena, &.{path});
    }
    const resolved_dir = try resolvePath(io, arena, dir);
    return std.fs.path.join(arena, &.{ resolved_dir, base });
}

fn dirOf(path: []const u8) []const u8 {
    return std.fs.path.dirname(path) orelse ".";
}
