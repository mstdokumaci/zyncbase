const std = @import("std");

const msgpack = @import("msgpack");

const msgpack_utils = @import("msgpack_utils.zig");

/// Wrapper for decode to maintain compatibility with zig-msgpack v0.0.16
pub const Payload = msgpack_utils.Payload;
pub const decode = msgpack_utils.decode;
pub const encode = msgpack_utils.encode;
pub const writeMsgPackStr = msgpack_utils.writeMsgPackStr;

/// Decode with standard msgpack limits (moved from msgpack_utils; test-only callers).
pub fn decodeTrusted(allocator: std.mem.Allocator, reader: *std.Io.Reader) !Payload {
    const tp = msgpack_utils.tightPacker(void, @TypeOf(reader), msgpack.DEFAULT_LIMITS);
    var packer = tp.init(
        // SAFETY: reader Context is provided, writer is not used for decoding
        undefined,
        .{ .reader = reader },
    );
    return packer.read(allocator);
}

pub fn getMapValue(payload: Payload, key: []const u8) !?Payload {
    if (payload != .map) return null;
    return try payload.mapGet(key);
}

pub fn anyToPayload(allocator: std.mem.Allocator, val: anytype) !Payload {
    const T = @TypeOf(val);
    if (T == Payload) return try val.deepClone(allocator);

    switch (@typeInfo(T)) {
        .pointer => |ptr| {
            if (ptr.child == u8 or (@typeInfo(ptr.child) == .array and @typeInfo(ptr.child).array.child == u8)) {
                return try Payload.strToPayload(val, allocator);
            }
        },
        .int, .comptime_int => {
            return Payload.intToPayload(@intCast(val));
        },
        .bool => {
            return Payload{ .bool = val };
        },
        else => {},
    }
    return error.UnsupportedType;
}

pub fn encodeAnyToPayload(allocator: std.mem.Allocator, writer: anytype, val: anytype) !void {
    const ValType = @TypeOf(val);
    if (ValType == Payload) {
        try msgpack_utils.encode(val, writer);
    } else {
        switch (@typeInfo(ValType)) {
            .pointer => |ptr| {
                if (ptr.child == u8 or (@typeInfo(ptr.child) == .array and @typeInfo(ptr.child).array.child == u8)) {
                    try msgpack_utils.writeMsgPackStr(writer, val);
                } else {
                    @compileError("Unsupported pointer type: " ++ @typeName(ValType));
                }
            },
            .int, .comptime_int => {
                try msgpack_utils.encode(msgpack_utils.Payload.uintToPayload(@intCast(val)), writer);
            },
            .bool => {
                try msgpack_utils.encode(.{ .bool = val }, writer);
            },
            else => @compileError("Unsupported value type: " ++ @typeName(ValType)),
        }
    }
    _ = allocator;
}
