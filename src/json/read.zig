const std = @import("std");

const diagnostics = @import("../diagnostics.zig");

const ObjectMap = std.json.ObjectMap;
const Allocator = std.mem.Allocator;
const Diagnostics = diagnostics.Diagnostics;

// Every helper takes an optional diagnostics sink. On failure it records one
// line naming the offending key; the caller that knows the file adds its name.

// ---------------------------------------------------------------------------
// High-level parsing helpers
// ---------------------------------------------------------------------------

pub fn parseValue(allocator: Allocator, json_text: []const u8, diag: ?*Diagnostics) !std.json.Parsed(std.json.Value) {
    var scanner = std.json.Scanner.initCompleteInput(allocator, json_text);
    defer scanner.deinit();
    var position: std.json.Diagnostics = .{};
    scanner.enableDiagnostics(&position);
    return std.json.parseFromTokenSource(std.json.Value, allocator, &scanner, .{}) catch |err| {
        if (syntaxErrorText(err)) |text| {
            // A leading ':' attaches the position to the file name: `schema.json:3:7: ...`.
            diagnostics.note(diag, ":{d}:{d}: {s}", .{ position.getLine(), position.getColumn(), text });
        }
        return err;
    };
}

fn syntaxErrorText(err: anyerror) ?[]const u8 {
    return switch (err) {
        error.OutOfMemory => null,
        error.UnexpectedEndOfInput => "unexpected end of JSON",
        error.DuplicateField => "duplicate key",
        else => "invalid JSON",
    };
}

// ---------------------------------------------------------------------------
// Object-map access helpers (type-safe getters)
// ---------------------------------------------------------------------------

pub fn getString(diag: ?*Diagnostics, obj: ObjectMap, key: []const u8) !?[]const u8 {
    const v = obj.get(key) orelse return null;
    if (v == .null) return null;
    if (v != .string) return mismatch(diag, key, "a string");
    return v.string;
}

pub fn getInt(diag: ?*Diagnostics, obj: ObjectMap, key: []const u8) !?i64 {
    const v = obj.get(key) orelse return null;
    if (v == .null) return null;
    if (v != .integer) return mismatch(diag, key, "an integer");
    return v.integer;
}

pub fn getBool(diag: ?*Diagnostics, obj: ObjectMap, key: []const u8) !?bool {
    const v = obj.get(key) orelse return null;
    if (v == .null) return null;
    if (v != .bool) return mismatch(diag, key, "true or false");
    return v.bool;
}

pub fn getObject(diag: ?*Diagnostics, obj: ObjectMap, key: []const u8) !?ObjectMap {
    const v = obj.get(key) orelse return null;
    if (v == .null) return null;
    if (v != .object) return mismatch(diag, key, "an object");
    return v.object;
}

pub fn getArray(diag: ?*Diagnostics, obj: ObjectMap, key: []const u8) !?std.json.Array {
    const v = obj.get(key) orelse return null;
    if (v == .null) return null;
    if (v != .array) return mismatch(diag, key, "an array");
    return v.array;
}

fn mismatch(diag: ?*Diagnostics, key: []const u8, expected: []const u8) error{TypeMismatch} {
    return diagnostics.fail(diag, error.TypeMismatch, "\"{s}\" must be {s}", .{ key, expected });
}

pub fn setString(
    diag: ?*Diagnostics,
    allocator: Allocator,
    field: *?[]const u8,
    obj: ObjectMap,
    key: []const u8,
) !void {
    const s = try getString(diag, obj, key);
    const val = s orelse return;
    const new = try allocator.dupe(u8, val);
    if (field.*) |old| allocator.free(old);
    field.* = new;
}

pub fn replaceString(
    diag: ?*Diagnostics,
    allocator: Allocator,
    field: *[]const u8,
    obj: ObjectMap,
    key: []const u8,
) !void {
    const s = try getString(diag, obj, key);
    const val = s orelse return;
    const new = try allocator.dupe(u8, val);
    allocator.free(field.*);
    field.* = new;
}

pub fn setBool(diag: ?*Diagnostics, field: *bool, obj: ObjectMap, key: []const u8) !void {
    if (try getBool(diag, obj, key)) |v| field.* = v;
}

pub fn setInt(diag: ?*Diagnostics, comptime T: type, field: *T, obj: ObjectMap, key: []const u8) !void {
    if (try getInt(diag, obj, key)) |v| {
        field.* = std.math.cast(T, v) orelse
            return diagnostics.fail(diag, error.Overflow, "\"{s}\" is out of range", .{key});
    }
}

// ---------------------------------------------------------------------------
// Object-map validation helpers
// ---------------------------------------------------------------------------

/// Rejects any keys in `obj` that are not in the comptime `allowed` list.
/// Returns the caller-supplied error tag on first unknown key.
pub fn rejectUnknownKeys(
    diag: ?*Diagnostics,
    comptime err: anytype,
    comptime allowed: []const []const u8,
    obj: ObjectMap,
) !void {
    var it = obj.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        inline for (allowed) |ak| {
            if (std.mem.eql(u8, key, ak)) break;
        } else {
            return diagnostics.fail(diag, err, "unknown key \"{s}\"", .{key});
        }
    }
}
