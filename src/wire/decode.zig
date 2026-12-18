const std = @import("std");

const msgpack = @import("../msgpack_utils.zig");
const query_parser = @import("../query/parser.zig");
const MessageType = @import("message_type.zig").MessageType;

const Payload = msgpack.Payload;
pub const QueryFields = query_parser.QueryFields;

pub const Envelope = struct {
    type: u64,
    id: u64,
};

pub const StoreSetNamespaceRequest = struct {
    namespace: []const u8,
};

pub const StoreUnsubscribeRequest = struct {
    subId: u64,
};

pub const StoreLoadMoreRequest = struct {
    subId: u64,
    nextCursor: []const u8,
};

pub const StoreQueryRequest = struct {
    table_index: usize,
    fields: QueryFields,
};

// === Low-Level MessagePack Parser Primitives ===

fn readArrayHeader(bytes: []const u8, pos: *usize) !usize {
    if (pos.* >= bytes.len) return error.InvalidMessageFormat;
    const m = bytes[pos.*];
    pos.* += 1;

    if (m >= 0x90 and m <= 0x9f) return @intCast(m & 0x0f);
    if (m == 0xdc) {
        if (pos.* + 2 > bytes.len) return error.InvalidMessageFormat;
        const len = std.mem.readInt(u16, bytes[pos.*..][0..2], .big);
        pos.* += 2;
        return len;
    }
    if (m == 0xdd) {
        if (pos.* + 4 > bytes.len) return error.InvalidMessageFormat;
        const len = std.mem.readInt(u32, bytes[pos.*..][0..4], .big);
        pos.* += 4;
        return len;
    }
    return error.InvalidMessageFormat;
}

fn readStr(bytes: []const u8, pos: *usize) ![]const u8 {
    if (pos.* >= bytes.len) return error.InvalidMessageFormat;
    const m = bytes[pos.*];
    pos.* += 1;

    if (m >= 0xa0 and m <= 0xbf) {
        const len: usize = @intCast(m & 0x1f);
        if (pos.* + len > bytes.len) return error.InvalidMessageFormat;
        const s = bytes[pos.* .. pos.* + len];
        pos.* += len;
        return s;
    }
    if (m == 0xd9) {
        if (pos.* + 1 > bytes.len) return error.InvalidMessageFormat;
        const len: usize = bytes[pos.*];
        pos.* += 1;
        if (pos.* + len > bytes.len) return error.InvalidMessageFormat;
        const s = bytes[pos.* .. pos.* + len];
        pos.* += len;
        return s;
    }
    if (m == 0xda) {
        if (pos.* + 2 > bytes.len) return error.InvalidMessageFormat;
        const len = std.mem.readInt(u16, bytes[pos.*..][0..2], .big);
        pos.* += 2;
        if (pos.* + len > bytes.len) return error.InvalidMessageFormat;
        const s = bytes[pos.* .. pos.* + len];
        pos.* += len;
        return s;
    }
    if (m == 0xdb) {
        if (pos.* + 4 > bytes.len) return error.InvalidMessageFormat;
        const len = std.mem.readInt(u32, bytes[pos.*..][0..4], .big);
        pos.* += 4;
        if (pos.* + len > bytes.len) return error.InvalidMessageFormat;
        const s = bytes[pos.* .. pos.* + len];
        pos.* += len;
        return s;
    }
    return error.InvalidMessageFormat;
}

fn readU64(bytes: []const u8, pos: *usize) !u64 {
    if (pos.* >= bytes.len) return error.InvalidMessageFormat;
    const m = bytes[pos.*];
    pos.* += 1;

    if (m <= 0x7f) return m;
    if (m == 0xcc) {
        if (pos.* + 1 > bytes.len) return error.InvalidMessageFormat;
        const v = bytes[pos.*];
        pos.* += 1;
        return v;
    }
    if (m == 0xcd) {
        if (pos.* + 2 > bytes.len) return error.InvalidMessageFormat;
        const v = std.mem.readInt(u16, bytes[pos.*..][0..2], .big);
        pos.* += 2;
        return v;
    }
    if (m == 0xce) {
        if (pos.* + 4 > bytes.len) return error.InvalidMessageFormat;
        const v = std.mem.readInt(u32, bytes[pos.*..][0..4], .big);
        pos.* += 4;
        return v;
    }
    if (m == 0xcf) {
        if (pos.* + 8 > bytes.len) return error.InvalidMessageFormat;
        const v = std.mem.readInt(u64, bytes[pos.*..][0..8], .big);
        pos.* += 8;
        return v;
    }
    return error.InvalidMessageFormat;
}

fn readBool(bytes: []const u8, pos: *usize) !bool {
    if (pos.* >= bytes.len) return error.InvalidMessageFormat;
    const m = bytes[pos.*];
    pos.* += 1;
    if (m == 0xc2) return false;
    if (m == 0xc3) return true;
    return error.InvalidMessageFormat;
}

/// Reads the common `[type, id, ...]` request prefix. Trailing elements beyond
/// `expected_len` are ignored so appended fields stay additive.
fn readRequestPrefix(bytes: []const u8, pos: *usize, expected_len: usize) !void {
    const len = try readArrayHeader(bytes, pos);
    if (len < expected_len) return error.InvalidMessageFormat;
    _ = try readU64(bytes, pos); // dispatch already validated the type ID
    _ = try readU64(bytes, pos); // request id, correlated by the caller
}

fn readOptionalSubtree(bytes: []const u8, pos: *usize, allocator: std.mem.Allocator) !?Payload {
    if (pos.* >= bytes.len) return error.InvalidMessageFormat;
    if (bytes[pos.*] == 0xc0) {
        pos.* += 1;
        return null;
    }
    return try readSubtree(bytes, pos, allocator);
}

pub fn readSubtree(bytes: []const u8, pos: *usize, allocator: std.mem.Allocator) !Payload {
    // Single-pass: decode the value directly from the cursor and let the reader
    // report how many bytes it consumed, so we don't need a separate skipValue
    // walk first. `reader` is a pointer so `decodeConsumed` can read back `seek`.
    var reader: std.Io.Reader = .fixed(bytes[pos.*..]);
    const res = try msgpack.decodeConsumed(allocator, &reader);
    pos.* += res.consumed;
    return res.payload;
}

// === Fast Envelope Extractor ===

pub fn extractEnvelopeFast(bytes: []const u8) !Envelope {
    var pos: usize = 0;
    const len = try readArrayHeader(bytes, &pos);
    if (len < 2) return error.MissingRequiredFields;
    const message_type = try readU64(bytes, &pos);
    const message_id = try readU64(bytes, &pos);
    return .{ .type = message_type, .id = message_id };
}

/// Extract only the exact two-element Ping tuple without walking the body.
/// Malformed and non-Ping messages fall through to the ordinary decoder.
pub fn extractMinimalPingEnvelopeFast(bytes: []const u8) ?Envelope {
    return extractMinimalPingEnvelope(bytes) catch null; // zwanzig-disable-line: swallowed-error
}

fn extractMinimalPingEnvelope(bytes: []const u8) !?Envelope {
    var pos: usize = 0;
    if (try readArrayHeader(bytes, &pos) != 2) return null;
    const message_type = try readU64(bytes, &pos);
    const message_id = try readU64(bytes, &pos);
    if (pos != bytes.len or message_type != @backingInt(MessageType.ping)) return null;
    return .{ .type = message_type, .id = message_id };
}

// === Type-Specific Fast Decoders ===

pub fn extractStoreSetNamespaceFast(bytes: []const u8) !StoreSetNamespaceRequest {
    var pos: usize = 0;
    try readRequestPrefix(bytes, &pos, 3);
    return .{ .namespace = try readStr(bytes, &pos) };
}

pub fn extractPresenceSetNamespaceFast(bytes: []const u8) !StoreSetNamespaceRequest {
    var pos: usize = 0;
    try readRequestPrefix(bytes, &pos, 3);
    return .{ .namespace = try readStr(bytes, &pos) };
}

pub fn extractAuthRefreshFast(bytes: []const u8) ![]const u8 {
    var pos: usize = 0;
    try readRequestPrefix(bytes, &pos, 3);
    return try readStr(bytes, &pos);
}

pub fn extractStoreUnsubscribeFast(bytes: []const u8) !StoreUnsubscribeRequest {
    var pos: usize = 0;
    try readRequestPrefix(bytes, &pos, 3);
    return .{ .subId = try readU64(bytes, &pos) };
}

pub fn extractStoreLoadMoreFast(bytes: []const u8) !StoreLoadMoreRequest {
    var pos: usize = 0;
    try readRequestPrefix(bytes, &pos, 4);
    const sub_id = try readU64(bytes, &pos);
    return .{
        .subId = sub_id,
        .nextCursor = try readStr(bytes, &pos),
    };
}

// === Subtree Payload Extractors (for Group B handlers that need Payload) ===

pub const StorePathPayloads = struct {
    path: Payload,
    value: ?Payload = null,
    if_predicate: ?Payload = null,
};

pub fn extractStoreSetPayloads(bytes: []const u8, allocator: std.mem.Allocator) !StorePathPayloads {
    var pos: usize = 0;
    try readRequestPrefix(bytes, &pos, 5);
    const path = try readSubtree(bytes, &pos, allocator);
    const value = try readSubtree(bytes, &pos, allocator);
    const if_predicate = try readOptionalSubtree(bytes, &pos, allocator);
    return .{ .path = path, .value = value, .if_predicate = if_predicate };
}

pub fn extractStoreRemovePayloads(bytes: []const u8, allocator: std.mem.Allocator) !StorePathPayloads {
    var pos: usize = 0;
    try readRequestPrefix(bytes, &pos, 4);
    const path = try readSubtree(bytes, &pos, allocator);
    const if_predicate = try readOptionalSubtree(bytes, &pos, allocator);
    return .{ .path = path, .if_predicate = if_predicate };
}

pub const StoreBatchPayloads = struct {
    ops: Payload,
};

pub fn extractStoreBatchPayloads(
    bytes: []const u8,
    allocator: std.mem.Allocator,
) !StoreBatchPayloads {
    var pos: usize = 0;
    try readRequestPrefix(bytes, &pos, 3);
    return .{ .ops = try readSubtree(bytes, &pos, allocator) };
}

fn extractStoreRead(bytes: []const u8, allocator: std.mem.Allocator) !StoreQueryRequest {
    var pos: usize = 0;
    try readRequestPrefix(bytes, &pos, 8);
    const raw_table_index = try readU64(bytes, &pos);
    const table_index = std.math.cast(usize, raw_table_index) orelse return error.InvalidMessageFormat;
    return .{
        .table_index = table_index,
        .fields = .{
            .conditions = try readOptionalSubtree(bytes, &pos, allocator),
            .or_conditions = try readOptionalSubtree(bytes, &pos, allocator),
            .order_by = try readOptionalSubtree(bytes, &pos, allocator),
            .limit = try readOptionalSubtree(bytes, &pos, allocator),
            .after = try readOptionalSubtree(bytes, &pos, allocator),
        },
    };
}

pub fn extractStoreQueryFast(bytes: []const u8, allocator: std.mem.Allocator) !StoreQueryRequest {
    return extractStoreRead(bytes, allocator);
}

pub fn extractStoreSubscribeFast(bytes: []const u8, allocator: std.mem.Allocator) !StoreQueryRequest {
    return extractStoreRead(bytes, allocator);
}

pub const PresenceSetRequest = struct {
    data: Payload,
};

pub fn extractPresenceSetFast(bytes: []const u8, allocator: std.mem.Allocator) !PresenceSetRequest {
    var pos: usize = 0;
    try readRequestPrefix(bytes, &pos, 3);
    return .{ .data = try readSubtree(bytes, &pos, allocator) };
}

pub fn extractPresenceSetSharedFast(bytes: []const u8, allocator: std.mem.Allocator) !PresenceSetRequest {
    var pos: usize = 0;
    try readRequestPrefix(bytes, &pos, 3);
    return .{ .data = try readSubtree(bytes, &pos, allocator) };
}

pub const PresenceUnsubscribeRequest = struct {
    subId: u64,
};

pub fn extractPresenceUnsubscribeFast(bytes: []const u8) !PresenceUnsubscribeRequest {
    var pos: usize = 0;
    try readRequestPrefix(bytes, &pos, 3);
    return .{ .subId = try readU64(bytes, &pos) };
}

pub fn extractPresenceUnsubscribeSharedFast(bytes: []const u8) !PresenceUnsubscribeRequest {
    var pos: usize = 0;
    try readRequestPrefix(bytes, &pos, 3);
    return .{ .subId = try readU64(bytes, &pos) };
}

pub const PresenceSubscribeRequest = struct {};

pub fn extractPresenceSubscribeFast(bytes: []const u8) !PresenceSubscribeRequest {
    var pos: usize = 0;
    try readRequestPrefix(bytes, &pos, 2);
    return .{};
}

pub fn extractPresenceSubscribeSharedFast(bytes: []const u8) !PresenceSubscribeRequest {
    var pos: usize = 0;
    try readRequestPrefix(bytes, &pos, 2);
    return .{};
}

pub const PresenceRemoveRequest = struct {};

pub fn extractPresenceRemoveFast(bytes: []const u8) !PresenceRemoveRequest {
    var pos: usize = 0;
    try readRequestPrefix(bytes, &pos, 2);
    return .{};
}

// === Action Message Extractors ===

pub const ActionCallRequest = struct {
    action_id: u64,
    params: Payload,
    timeoutMs: ?u64 = null,
};

pub fn extractActionCallFast(bytes: []const u8, allocator: std.mem.Allocator) !ActionCallRequest {
    var pos: usize = 0;
    try readRequestPrefix(bytes, &pos, 5);
    const action_id = try readU64(bytes, &pos);
    const timeout_ms = blk: {
        if (pos >= bytes.len) return error.InvalidMessageFormat;
        if (bytes[pos] == 0xc0) {
            pos += 1;
            break :blk null;
        }
        break :blk try readU64(bytes, &pos);
    };
    return .{
        .action_id = action_id,
        .timeoutMs = timeout_ms,
        .params = try readSubtree(bytes, &pos, allocator),
    };
}

pub const ActionRegisterRequest = struct {
    action_ids: Payload,
    /// `null` registers for the connection's bound namespace.
    pattern: ?[]const u8,
};

pub fn extractActionRegisterFast(bytes: []const u8, allocator: std.mem.Allocator) !ActionRegisterRequest {
    var pos: usize = 0;
    try readRequestPrefix(bytes, &pos, 4);
    const action_ids = try readSubtree(bytes, &pos, allocator);
    const pattern = blk: {
        if (pos >= bytes.len) return error.InvalidMessageFormat;
        if (bytes[pos] == 0xc0) {
            pos += 1;
            break :blk null;
        }
        break :blk try readStr(bytes, &pos);
    };
    return .{ .action_ids = action_ids, .pattern = pattern };
}

pub const ActionUnregisterRequest = struct {
    /// `null` unregisters every action of the sending connection.
    action_ids: ?Payload,
};

pub fn extractActionUnregisterFast(bytes: []const u8, allocator: std.mem.Allocator) !ActionUnregisterRequest {
    var pos: usize = 0;
    try readRequestPrefix(bytes, &pos, 3);
    return .{ .action_ids = try readOptionalSubtree(bytes, &pos, allocator) };
}

pub const ActionReplyRequest = struct {
    execId: u64,
    ok: bool,
    payload: Payload,
};

pub fn extractActionReplyFast(bytes: []const u8, allocator: std.mem.Allocator) !ActionReplyRequest {
    var pos: usize = 0;
    try readRequestPrefix(bytes, &pos, 5);
    const exec_id = try readU64(bytes, &pos);
    const ok = try readBool(bytes, &pos);
    return .{
        .execId = exec_id,
        .ok = ok,
        .payload = try readSubtree(bytes, &pos, allocator),
    };
}
