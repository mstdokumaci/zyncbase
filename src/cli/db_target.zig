//! Resolves which database a CLI command targets and locks its directory.
//!
//! The database file must not be a symlink: openers lock the directory
//! containing the path they were given, so a symlinked file could be opened
//! under two different locks. Symlinked directories need no handling.

const std = @import("std");

const backup = @import("../backup.zig");
const fs_utils = @import("../fs_utils.zig");
const DataLock = @import("../data_lock.zig").DataLock;

const Allocator = std.mem.Allocator;

pub const Target = struct {
    data_dir: []const u8,
    db_path: []const u8,
    is_configured: bool,
};

/// The target path is lexical (`--db` as given, or the configured file in
/// `data_dir`); `is_configured` compares absolute lexical spellings.
pub fn resolve(arena: Allocator, data_dir: []const u8, db_arg: ?[]const u8) !Target {
    const configured_db = try backup.dbPath(arena, data_dir);
    const db_path = db_arg orelse configured_db;
    const is_configured = if (db_arg == null) true else blk: {
        const a = try std.fs.path.resolve(arena, &.{db_path});
        const b = try std.fs.path.resolve(arena, &.{configured_db});
        break :blk std.mem.eql(u8, a, b);
    };
    return .{ .data_dir = data_dir, .db_path = db_path, .is_configured = is_configured };
}

pub const Mode = enum { shared, exclusive };

pub const Options = struct {
    mode: Mode,
    recover: bool = false,
};

pub const Session = struct {
    target: Target,
    lock: DataLock,

    pub fn release(self: *Session, io: std.Io) void {
        self.lock.release(io);
    }
};

/// Lock the target's directory and, for the configured database, complete
/// any interrupted recovery first. Refuses a symlinked database file.
pub fn open(
    io: std.Io,
    arena: Allocator,
    allocator: Allocator,
    data_dir: []const u8,
    db_arg: ?[]const u8,
    options: Options,
    failed_dir: *?[]const u8,
) !Session {
    const target = try resolve(arena, data_dir, db_arg);
    const lock_dir = if (target.is_configured) data_dir else dirOf(target.db_path);
    var lock = switch (options.mode) {
        .shared => DataLock.acquireShared(io, allocator, lock_dir),
        .exclusive => DataLock.acquire(io, allocator, lock_dir),
    } catch |err| {
        if (err == error.DataDirLocked) failed_dir.* = lock_dir;
        return err;
    };
    errdefer lock.release(io);

    if (target.is_configured and options.recover) {
        try backup.recoverInterruptedRestore(io, allocator, target.data_dir);
        if (try backup.recoverInterruptedReset(io, allocator, target.data_dir)) |recovered| {
            var info = recovered;
            info.deinit(allocator);
        }
    }
    if (try fs_utils.isSymlink(io, target.db_path)) return error.DatabaseSymlink;
    return .{ .target = target, .lock = lock };
}

fn dirOf(path: []const u8) []const u8 {
    return std.fs.path.dirname(path) orelse ".";
}
