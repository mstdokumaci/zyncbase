//! Owned, line-oriented diagnostics attached to errors. Zig errors carry no
//! payload, so failure sites record a human-readable line here and the code
//! that knows the source (a file name) logs it.

const std = @import("std");

const Allocator = std.mem.Allocator;

pub const Diagnostics = struct {
    allocator: Allocator,
    lines: std.ArrayListUnmanaged([]u8) = .empty,
    /// Set when a line could not be recorded; the error itself still propagates.
    truncated: bool = false,

    pub fn init(allocator: Allocator) Diagnostics {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Diagnostics) void {
        for (self.lines.items) |line| self.allocator.free(line);
        self.lines.deinit(self.allocator);
    }

    /// Records one line. Allocation failure marks the diagnostics truncated
    /// instead of replacing the error being reported.
    pub fn add(self: *Diagnostics, comptime fmt: []const u8, args: anytype) void {
        const line = std.fmt.allocPrint(self.allocator, fmt, args) catch {
            self.truncated = true;
            return;
        };
        self.lines.append(self.allocator, line) catch {
            self.allocator.free(line);
            self.truncated = true;
        };
    }

    pub fn items(self: *const Diagnostics) []const []const u8 {
        return self.lines.items;
    }

    /// Writes every line through `std.log.err`.
    pub fn logErrors(self: *const Diagnostics) void {
        for (self.lines.items) |line| std.log.err("{s}", .{line});
        if (self.truncated) std.log.err("(some diagnostics were dropped: out of memory)", .{});
    }

    /// Writes every line prefixed with `label`, the source the lines describe.
    /// A line starting with ':' carries its own position and attaches directly
    /// (`schema.json:3:7: invalid JSON`). With no lines recorded, logs the
    /// error name so every failure still names its source.
    pub fn logFor(self: *const Diagnostics, label: []const u8, err: anyerror) void {
        if (self.lines.items.len == 0) {
            std.log.err("{s}: {s}", .{ label, @errorName(err) });
        }
        for (self.lines.items) |line| {
            if (line.len > 0 and line[0] == ':') {
                std.log.err("{s}{s}", .{ label, line });
            } else {
                std.log.err("{s}: {s}", .{ label, line });
            }
        }
        if (self.truncated) std.log.err("(some diagnostics were dropped: out of memory)", .{});
    }
};

/// Records a line when a sink is present. Parsers take an optional sink so
/// trusted input, such as canonical schema JSON read back from the database,
/// can skip reporting.
pub fn note(diag: ?*Diagnostics, comptime fmt: []const u8, args: anytype) void {
    if (diag) |d| d.add(fmt, args);
}

/// Records a line and returns `err`, so a failure site stays one statement.
pub fn fail(diag: ?*Diagnostics, err: anytype, comptime fmt: []const u8, args: anytype) @TypeOf(err) {
    note(diag, fmt, args);
    return err;
}
