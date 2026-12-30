const std = @import("std");

const msgpack = @import("msgpack");

pub const Payload = msgpack.Payload;

/// Security-appropriate parse limits for WebSocket message handling.
/// These align with the ZyncBase Wire Protocol Specification.
pub const wire_limits: msgpack.ParseLimits = .{
    .max_depth = 32,
    .max_array_length = 100_000,
    .max_map_size = 100_000,
    .max_string_length = 1 * 1024 * 1024, // 1 MB
    .max_bin_length = 1 * 1024 * 1024, // 1 MB
    .max_ext_length = 1 * 1024 * 1024, // 1 MB
};

fn writerCtx(comptime W: type) type { // zwanzig-disable-line: identifier-style
    _ = @typeName(W);
    return struct {
        writer: W,

        fn write(self: @This(), bytes: []const u8) !usize {
            try self.writer.writeAll(bytes);
            return bytes.len;
        }
    };
}

fn readerCtx(comptime R: type) type { // zwanzig-disable-line: identifier-style
    _ = @typeName(R);
    return struct {
        reader: R,

        fn read(self: @This(), buf: []u8) error{ EndOfStream, ReadFailed }!usize {
            self.reader.readSliceAll(buf) catch |err| switch (err) {
                error.EndOfStream => return error.EndOfStream,
                else => return error.ReadFailed,
            };
            return buf.len;
        }
    };
}

pub fn tightPacker(comptime W: type, comptime R: type, comptime limits: msgpack.ParseLimits) type { // zwanzig-disable-line: identifier-style
    return msgpack.PackWithLimits(
        writerCtx(W),
        readerCtx(R),
        anyerror,
        error{ EndOfStream, ReadFailed },
        writerCtx(W).write,
        readerCtx(R).read,
        limits,
    );
}

/// Standard wrapper for decoding MsgPack payloads with wire security limits.
/// Rejects payloads that exceed wire_limits (depth, array/map size, string/bin/ext length).
/// The returned Payload must be freed using `payload.free(allocator)`.
pub fn decode(allocator: std.mem.Allocator, reader: *std.Io.Reader) !Payload {
    const tp = tightPacker(void, @TypeOf(reader), wire_limits);
    var packer = tp.init(
        // SAFETY: reader Context is provided, writer is not used for decoding
        undefined,
        .{ .reader = reader },
    );
    return packer.read(allocator);
}

/// Like `decode`, but returns the number of bytes consumed from `reader`.
/// `reader` must be a `*std.Io.Reader` so consumption is observed via
/// `reader.seek` after the read (the packer holds the pointer, not a copy).
/// Enables a single-pass decode that also advances a caller's cursor, removing
/// the need to `skipValue` first.
pub fn decodeConsumed(
    allocator: std.mem.Allocator,
    reader: *std.Io.Reader,
) !struct { payload: Payload, consumed: usize } {
    const tp = tightPacker(void, @TypeOf(reader), wire_limits);
    var packer = tp.init(
        // SAFETY: reader Context is provided, writer is not used for decoding
        undefined,
        .{ .reader = reader },
    );
    const payload = try packer.read(allocator);
    return .{ .payload = payload, .consumed = reader.seek };
}

/// Zero-copy single-value decode from an in-memory frame using the wire
/// limits. Container nodes (arrays/maps) are allocated with `allocator`;
/// `str`/`bin`/`ext` bodies are slices into `input` and must not outlive the
/// synchronous request that owns `input`. Release containers by resetting the
/// arena (do not call `Payload.free`, which would free borrowed bodies).
/// Returns the payload and the number of input bytes consumed.
pub fn decodeSubtreeBorrowed(
    allocator: std.mem.Allocator,
    input: []const u8,
) !struct { payload: Payload, consumed: usize } {
    var decoder = msgpack.SliceDecoder{
        .input = input,
        .limits = wire_limits,
    };
    const payload = try decoder.read(allocator);
    return .{ .payload = payload, .consumed = decoder.pos };
}

/// Standard wrapper for encoding MsgPack payloads for wire transmission.
/// Enforces wire_limits to ensure clients can parse the response.
pub fn encode(payload: Payload, writer: anytype) !void {
    const tp = tightPacker(@TypeOf(writer), void, wire_limits);
    var packer = tp.init(
        .{ .writer = writer },
        // SAFETY: writer Context is provided, reader is not used for encoding
        undefined,
    );
    return packer.write(payload);
}

/// Writes a string to the output using MessagePack fixstr/str8/str16/str32 encoding.
pub fn writeMsgPackStr(writer: anytype, s: []const u8) !void {
    if (s.len <= 31) {
        try writer.writeByte(0xa0 | @as(u8, @intCast(s.len)));
    } else if (s.len <= 0xff) {
        try writer.writeByte(0xd9);
        try writer.writeByte(@as(u8, @intCast(s.len)));
    } else if (s.len <= 0xffff) {
        try writer.writeByte(0xda);
        try writer.writeInt(u16, @as(u16, @intCast(s.len)), .big);
    } else {
        try writer.writeByte(0xdb);
        try writer.writeInt(u32, @as(u32, @intCast(s.len)), .big);
    }
    try writer.writeAll(s);
}

/// Writes bytes to the output using MessagePack bin8/bin16/bin32 encoding.
pub fn writeMsgPackBin(writer: anytype, bytes: []const u8) !void {
    if (bytes.len <= 0xff) {
        try writer.writeByte(0xc4);
        try writer.writeByte(@as(u8, @intCast(bytes.len)));
    } else if (bytes.len <= 0xffff) {
        try writer.writeByte(0xc5);
        try writer.writeInt(u16, @as(u16, @intCast(bytes.len)), .big);
    } else {
        try writer.writeByte(0xc6);
        try writer.writeInt(u32, @as(u32, @intCast(bytes.len)), .big);
    }
    try writer.writeAll(bytes);
}

pub fn encodeArrayHeader(writer: anytype, len: usize) !void {
    if (len <= 15) {
        try writer.writeByte(0x90 | @as(u8, @intCast(len)));
    } else if (len <= 0xffff) {
        try writer.writeByte(0xdc);
        try writer.writeInt(u16, @as(u16, @intCast(len)), .big);
    } else {
        try writer.writeByte(0xdd);
        try writer.writeInt(u32, @as(u32, @intCast(len)), .big);
    }
}

pub fn encodeMapHeader(writer: anytype, len: usize) !void {
    if (len <= 15) {
        try writer.writeByte(0x80 | @as(u8, @intCast(len)));
    } else if (len <= 0xffff) {
        try writer.writeByte(0xde);
        try writer.writeInt(u16, @as(u16, @intCast(len)), .big);
    } else {
        try writer.writeByte(0xdf);
        try writer.writeInt(u32, @as(u32, @intCast(len)), .big);
    }
}

/// Safely extract a usize from an integer Payload. Returns null on type mismatch.
pub fn extractPayloadUsize(p: Payload) ?usize {
    return switch (p) {
        .uint => |v| std.math.cast(usize, v),
        .int => |v| std.math.cast(usize, v),
        else => null,
    };
}

pub fn payloadToInt(p: Payload) !i64 {
    return switch (p) {
        .int => |v| v,
        .uint => |v| std.math.cast(i64, v) orelse return error.Overflow,
        else => error.TypeMismatch,
    };
}

pub fn payloadToFloat(p: Payload) !f64 {
    const value: f64 = switch (p) {
        .float => |v| v,
        .int => |v| @floatFromInt(v),
        .uint => |v| @floatFromInt(v),
        else => return error.TypeMismatch,
    };
    if (!std.math.isFinite(value)) return error.TypeMismatch;
    return value;
}

pub fn payloadToBool(p: Payload) !bool {
    return switch (p) {
        .bool => |v| v,
        else => error.TypeMismatch,
    };
}
