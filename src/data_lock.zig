const std = @import("std");

const fs_utils = @import("fs_utils.zig");

/// Advisory lock on a data directory.
///
/// The server holds an exclusive lock through startup and then downgrades it to
/// shared for its lifetime. Backups hold a shared lock so they can coexist with
/// the server, while `zyncbase restore` acquires the exclusive lock before
/// replacing the database. The startup exclusive lock also prevents two
/// servers from opening the same data directory.
pub const DataLock = struct {
    file: std.Io.File,

    pub fn acquire(io: std.Io, allocator: std.mem.Allocator, data_dir: []const u8) !DataLock {
        return acquireMode(io, allocator, data_dir, .exclusive);
    }

    /// Shared locks coexist with the server and each other, but block restore.
    pub fn acquireShared(io: std.Io, allocator: std.mem.Allocator, data_dir: []const u8) !DataLock {
        return acquireMode(io, allocator, data_dir, .shared);
    }

    fn acquireMode(
        io: std.Io,
        allocator: std.mem.Allocator,
        data_dir: []const u8,
        mode: std.Io.File.Lock,
    ) !DataLock {
        try fs_utils.createDirPathBounded(io, data_dir);

        const path = try std.fmt.allocPrint(allocator, "{s}/zyncbase.lock", .{data_dir});
        defer allocator.free(path);

        const file = std.Io.Dir.cwd().createFile(io, path, .{
            .read = true,
            .truncate = false,
            .lock = mode,
            .lock_nonblocking = true,
        }) catch |err| switch (err) {
            error.WouldBlock => return error.DataDirLocked,
            else => return err,
        };

        return .{ .file = file };
    }

    pub fn downgradeToShared(self: *DataLock, io: std.Io) !void {
        try self.file.downgradeLock(io);
    }

    pub fn release(self: *DataLock, io: std.Io) void {
        self.file.unlock(io);
        self.file.close(io);
    }
};

pub const LockMode = enum { shared, exclusive };

/// Locks a configured data directory and the resolved directory containing the
/// database file. Every opener locks the file's directory, so symlinks and
/// interrupted recovery cannot expose the same database under two locks.
pub const LockSet = struct {
    data_dir_lock: ?DataLock = null,
    target_lock: ?DataLock = null,

    pub fn acquireDataDir(
        self: *LockSet,
        io: std.Io,
        allocator: std.mem.Allocator,
        data_dir: []const u8,
        mode: LockMode,
        failed_dir: ?*?[]const u8,
    ) !void {
        self.data_dir_lock = acquireLock(io, allocator, data_dir, mode) catch |err| {
            if (err == error.DataDirLocked) if (failed_dir) |dir| {
                dir.* = data_dir;
            };
            return err;
        };
    }

    pub fn acquireTargetDir(
        self: *LockSet,
        io: std.Io,
        allocator: std.mem.Allocator,
        arena: std.mem.Allocator,
        data_dir: []const u8,
        db_path: []const u8,
        mode: LockMode,
        failed_dir: ?*?[]const u8,
    ) !void {
        const resolved_db = try fs_utils.resolvePath(io, arena, db_path);
        const target_dir = try fs_utils.resolvePath(io, arena, std.fs.path.dirname(resolved_db) orelse ".");
        if (self.data_dir_lock != null) {
            const resolved_data_dir = try fs_utils.resolvePath(io, arena, data_dir);
            if (std.mem.eql(u8, resolved_data_dir, target_dir)) return;
        }
        self.target_lock = acquireLock(io, allocator, target_dir, mode) catch |err| {
            if (err == error.DataDirLocked) if (failed_dir) |dir| {
                dir.* = target_dir;
            };
            return err;
        };
    }

    pub fn downgradeToShared(self: *LockSet, io: std.Io) !void {
        if (self.data_dir_lock) |*lock| try lock.downgradeToShared(io);
        if (self.target_lock) |*lock| try lock.downgradeToShared(io);
    }

    pub fn release(self: *LockSet, io: std.Io) void {
        if (self.target_lock) |*lock| lock.release(io);
        self.target_lock = null;
        if (self.data_dir_lock) |*lock| lock.release(io);
        self.data_dir_lock = null;
    }
};

fn acquireLock(
    io: std.Io,
    allocator: std.mem.Allocator,
    dir: []const u8,
    mode: LockMode,
) !DataLock {
    return switch (mode) {
        .shared => DataLock.acquireShared(io, allocator, dir),
        .exclusive => DataLock.acquire(io, allocator, dir),
    };
}
