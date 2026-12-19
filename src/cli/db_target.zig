//! Resolves which database a CLI command targets and the directories whose
//! locks protect it.

const std = @import("std");

const backup = @import("../backup.zig");
const data_lock = @import("../data_lock.zig");
const fs_utils = @import("../fs_utils.zig");

const Allocator = std.mem.Allocator;
const LockMode = data_lock.LockMode;
const LockSet = data_lock.LockSet;
pub const resolvePath = fs_utils.resolvePath;

pub const Target = struct {
    data_dir: []const u8,
    configured_db_raw: []const u8,
    configured_db: ?[]const u8,
    configured_dir: ?[]const u8,
    db_path: []const u8,
    target_dir: []const u8,
    is_configured: bool,
};

pub fn resolve(io: std.Io, arena: Allocator, data_dir: []const u8, db_arg: ?[]const u8) !Target {
    const configured_db_raw = try backup.dbPath(arena, data_dir);
    if (db_arg) |raw| {
        const db_path = try fs_utils.resolvePath(io, arena, raw);
        // The configured side is only needed for alias detection with an
        // explicit target. Any non-OOM failure means "not proven alias".
        const configured_dir = fs_utils.resolvePath(io, arena, data_dir) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => null,
        };
        const configured_db = fs_utils.resolvePath(io, arena, configured_db_raw) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => null,
        };
        return .{
            .data_dir = data_dir,
            .configured_db_raw = configured_db_raw,
            .configured_db = configured_db,
            .configured_dir = configured_dir,
            .db_path = db_path,
            .target_dir = try fs_utils.resolvePath(io, arena, dirOf(db_path)),
            .is_configured = if (configured_db) |path| std.mem.eql(u8, db_path, path) else false,
        };
    }

    const configured_db = try fs_utils.resolvePath(io, arena, configured_db_raw);
    return .{
        .data_dir = data_dir,
        .configured_db_raw = configured_db_raw,
        .configured_db = configured_db,
        .configured_dir = try fs_utils.resolvePath(io, arena, data_dir),
        .db_path = configured_db,
        .target_dir = try fs_utils.resolvePath(io, arena, dirOf(configured_db)),
        .is_configured = true,
    };
}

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

/// Lock the configured data directory before recovery, re-resolve once while
/// it is held, then lock the resolved database directory through the shared
/// helper. External targets lock only their own directory.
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
        try locks.acquireDataDir(io, allocator, target.data_dir, options.mode, failed_dir);
        if (options.recover) {
            try backup.recoverInterruptedRestore(io, allocator, target.data_dir);
            if (try backup.recoverInterruptedReset(io, allocator, target.data_dir)) |recovered| {
                var info = recovered;
                info.deinit(allocator);
            }
        }
        target = try resolve(io, arena, data_dir, db_arg);
    }

    try locks.acquireTargetDir(io, allocator, arena, target.data_dir, target.db_path, options.mode, failed_dir);
    return .{ .target = target, .locks = locks };
}

fn dirOf(path: []const u8) []const u8 {
    return std.fs.path.dirname(path) orelse ".";
}
