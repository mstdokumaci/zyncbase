const std = @import("std");

const msgpack = @import("../msgpack_utils.zig");
const decode = @import("decode.zig");
const helpers = @import("test_helpers.zig");
const MessageType = @import("message_type.zig").MessageType;

const testing = std.testing;
const Payload = msgpack.Payload;
const encodePayload = helpers.encodePayload;

fn tuple(allocator: std.mem.Allocator, items: []const Payload) ![]const u8 {
    const out = try allocator.alloc(Payload, items.len);
    defer allocator.free(out);
    @memcpy(out, items);
    return encodePayload(allocator, .{ .arr = out });
}

fn arrayOf(allocator: std.mem.Allocator, items: []const Payload) !Payload {
    const out = try allocator.alloc(Payload, items.len);
    @memcpy(out, items);
    return .{ .arr = out };
}

fn str(allocator: std.mem.Allocator, value: []const u8) !Payload {
    return Payload.strToPayload(value, allocator);
}

fn u(value: u64) Payload {
    return Payload.uintToPayload(value);
}

fn emptyArr(allocator: std.mem.Allocator) !Payload {
    return .{ .arr = try allocator.alloc(Payload, 0) };
}

// === Envelope ===

test "extractEnvelopeFast: positional envelope" {
    const allocator = std.heap.smp_allocator;
    const bytes = try tuple(allocator, &.{ u(@backingInt(MessageType.store_set)), u(42) });
    defer allocator.free(bytes);

    const result = try decode.extractEnvelopeFast(bytes);
    try testing.expectEqual(@as(u64, @backingInt(MessageType.store_set)), result.type);
    try testing.expectEqual(@as(u64, 42), result.id);
}

test "extractEnvelopeFast: trailing elements are additive" {
    const allocator = std.heap.smp_allocator;
    const bytes = try tuple(allocator, &.{ u(@backingInt(MessageType.store_set)), u(99), u(1) });
    defer allocator.free(bytes);

    const result = try decode.extractEnvelopeFast(bytes);
    try testing.expectEqual(@as(u64, 99), result.id);
}

test "extractEnvelopeFast: missing id" {
    const allocator = std.heap.smp_allocator;
    const bytes = try tuple(allocator, &.{u(@backingInt(MessageType.store_set))});
    defer allocator.free(bytes);

    try testing.expectError(error.MissingRequiredFields, decode.extractEnvelopeFast(bytes));
}

test "extractEnvelopeFast: map envelopes are rejected" {
    const allocator = std.heap.smp_allocator;
    var map = Payload.mapPayload(allocator);
    defer map.free(allocator);
    try map.mapPut("type", u(@backingInt(MessageType.store_set)));
    const bytes = try encodePayload(allocator, map);
    defer allocator.free(bytes);

    try testing.expectError(error.InvalidMessageFormat, decode.extractEnvelopeFast(bytes));
}

test "extractEnvelopeFast: string type is rejected" {
    const allocator = std.heap.smp_allocator;
    const bytes = try tuple(allocator, &.{ try str(allocator, "StoreSet"), u(1) });
    defer allocator.free(bytes);

    try testing.expectError(error.InvalidMessageFormat, decode.extractEnvelopeFast(bytes));
}

test "extractMinimalPingEnvelopeFast accepts only a minimal correlated Ping" {
    const allocator = std.heap.smp_allocator;
    const bytes = try tuple(allocator, &.{ u(@backingInt(MessageType.ping)), u(42) });
    defer allocator.free(bytes);

    const ping = decode.extractMinimalPingEnvelopeFast(bytes) orelse return error.TestExpectedEqual;
    try testing.expectEqual(@as(u64, 42), ping.id);

    const extended = try tuple(allocator, &.{ u(@backingInt(MessageType.ping)), u(42), u(1) });
    defer allocator.free(extended);
    try testing.expect(decode.extractMinimalPingEnvelopeFast(extended) == null);
}

// === Scalar requests ===

test "extractStoreSetNamespaceFast: valid positional request" {
    const allocator = std.heap.smp_allocator;
    const bytes = try tuple(allocator, &.{ u(@backingInt(MessageType.store_set_namespace)), u(1), try str(allocator, "my-ns") });
    defer allocator.free(bytes);

    const result = try decode.extractStoreSetNamespaceFast(bytes);
    try testing.expectEqualStrings("my-ns", result.namespace);
}

test "extractStoreSetNamespaceFast: wrong arity" {
    const allocator = std.heap.smp_allocator;
    const bytes = try tuple(allocator, &.{ u(@backingInt(MessageType.store_set_namespace)), u(1) });
    defer allocator.free(bytes);

    try testing.expectError(error.InvalidMessageFormat, decode.extractStoreSetNamespaceFast(bytes));
}

test "extractStoreUnsubscribeFast: valid positional request" {
    const allocator = std.heap.smp_allocator;
    const bytes = try tuple(allocator, &.{ u(@backingInt(MessageType.store_unsubscribe)), u(1), u(12345) });
    defer allocator.free(bytes);

    const result = try decode.extractStoreUnsubscribeFast(bytes);
    try testing.expectEqual(@as(u64, 12345), result.subId);
}

test "extractStoreLoadMoreFast: valid positional request" {
    const allocator = std.heap.smp_allocator;
    const bytes = try tuple(allocator, &.{
        u(@backingInt(MessageType.store_load_more)),
        u(1),
        u(99),
        try str(allocator, "abc123"),
    });
    defer allocator.free(bytes);

    const result = try decode.extractStoreLoadMoreFast(bytes);
    try testing.expectEqual(@as(u64, 99), result.subId);
    try testing.expectEqualStrings("abc123", result.nextCursor);
}

test "extractAuthRefreshFast: valid positional request" {
    const allocator = std.heap.smp_allocator;
    const bytes = try tuple(allocator, &.{ u(@backingInt(MessageType.auth_refresh)), u(1), try str(allocator, "token") });
    defer allocator.free(bytes);

    try testing.expectEqualStrings("token", try decode.extractAuthRefreshFast(bytes));
}

// === Store writes ===

test "extractStoreSetPayloads: path, value, and optional precondition" {
    const allocator = std.heap.smp_allocator;
    const path = try arrayOf(allocator, &.{ u(0), Payload.uintToPayload(7) });
    const value = try arrayOf(allocator, &.{ u(1), try str(allocator, "Ada") });
    const bytes = try tuple(allocator, &.{
        u(@backingInt(MessageType.store_set)),
        u(5),
        path,
        value,
        Payload{ .nil = {} },
    });
    defer allocator.free(bytes);

    const result = try decode.extractStoreSetPayloads(bytes, allocator);
    try testing.expect(result.path == .arr);
    try testing.expectEqual(@as(usize, 2), result.path.arr.len);
    try testing.expect(result.value != null);
    try testing.expect(result.if_predicate == null);
}

test "extractStoreSetPayloads: precondition tuple is returned" {
    const allocator = std.heap.smp_allocator;
    const precondition = try arrayOf(allocator, &.{ try emptyArr(allocator), try emptyArr(allocator) });
    const bytes = try tuple(allocator, &.{
        u(@backingInt(MessageType.store_set)),
        u(5),
        try arrayOf(allocator, &.{u(0)}),
        try emptyArr(allocator),
        precondition,
    });
    defer allocator.free(bytes);

    const result = try decode.extractStoreSetPayloads(bytes, allocator);
    const if_payload = result.if_predicate orelse return error.TestExpectedValue;
    try testing.expect(if_payload == .arr);
    try testing.expectEqual(@as(usize, 2), if_payload.arr.len);
}

test "extractStoreRemovePayloads: path and nil precondition" {
    const allocator = std.heap.smp_allocator;
    const bytes = try tuple(allocator, &.{
        u(@backingInt(MessageType.store_remove)),
        u(6),
        try arrayOf(allocator, &.{u(0)}),
        Payload{ .nil = {} },
    });
    defer allocator.free(bytes);

    const result = try decode.extractStoreRemovePayloads(bytes, allocator);
    try testing.expect(result.path == .arr);
    try testing.expect(result.if_predicate == null);
}

test "extractStoreBatchPayloads: ops array" {
    const allocator = std.heap.smp_allocator;
    const ops = try arrayOf(allocator, &.{try arrayOf(allocator, &.{ u(1), try arrayOf(allocator, &.{u(0)}) })});
    const bytes = try tuple(allocator, &.{ u(@backingInt(MessageType.store_batch)), u(7), ops });
    defer allocator.free(bytes);

    const result = try decode.extractStoreBatchPayloads(bytes, allocator);
    try testing.expect(result.ops == .arr);
    try testing.expectEqual(@as(usize, 1), result.ops.arr.len);
}

// === Reads ===

test "extractStoreQueryFast: all positional slots" {
    const allocator = std.heap.smp_allocator;
    const conditions = try arrayOf(allocator, &.{try arrayOf(allocator, &.{ u(3), u(4), u(18) })});
    const or_conditions = try arrayOf(allocator, &.{try arrayOf(allocator, &.{ u(4), u(0) })});
    const order_by = try arrayOf(allocator, &.{try arrayOf(allocator, &.{ u(2), u(0) })});
    const bytes = try tuple(allocator, &.{
        u(@backingInt(MessageType.store_query)),
        u(8),
        u(1),
        conditions,
        or_conditions,
        order_by,
        u(50),
        try str(allocator, "cursor"),
    });
    defer allocator.free(bytes);

    const result = try decode.extractStoreQueryFast(bytes, allocator);
    try testing.expectEqual(@as(usize, 1), result.table_index);
    try testing.expect(result.fields.conditions != null);
    try testing.expect(result.fields.or_conditions != null);
    try testing.expect(result.fields.order_by != null);
    try testing.expect(result.fields.limit != null);
    try testing.expect(result.fields.after != null);
}

test "extractStoreQueryFast: nil slots are absent" {
    const allocator = std.heap.smp_allocator;
    const bytes = try tuple(allocator, &.{
        u(@backingInt(MessageType.store_query)),
        u(9),
        u(0),
        try emptyArr(allocator),
        try emptyArr(allocator),
        Payload{ .nil = {} },
        Payload{ .nil = {} },
        Payload{ .nil = {} },
    });
    defer allocator.free(bytes);

    const result = try decode.extractStoreQueryFast(bytes, allocator);
    try testing.expect(result.fields.order_by == null);
    try testing.expect(result.fields.limit == null);
    try testing.expect(result.fields.after == null);
}

test "extractStoreSubscribeFast: shares the read layout" {
    const allocator = std.heap.smp_allocator;
    const bytes = try tuple(allocator, &.{
        u(@backingInt(MessageType.store_subscribe)),
        u(10),
        u(2),
        try emptyArr(allocator),
        try emptyArr(allocator),
        Payload{ .nil = {} },
        Payload{ .nil = {} },
        Payload{ .nil = {} },
    });
    defer allocator.free(bytes);

    const result = try decode.extractStoreSubscribeFast(bytes, allocator);
    try testing.expectEqual(@as(usize, 2), result.table_index);
}

// === Presence ===

test "extractPresenceSetFast: data payload" {
    const allocator = std.heap.smp_allocator;
    const bytes = try tuple(allocator, &.{
        u(@backingInt(MessageType.presence_set)),
        u(11),
        try arrayOf(allocator, &.{ u(2), try str(allocator, "active") }),
    });
    defer allocator.free(bytes);

    const result = try decode.extractPresenceSetFast(bytes, allocator);
    try testing.expect(result.data == .arr);
}

test "presence requests: empty bodies" {
    const allocator = std.heap.smp_allocator;

    const subscribe = try tuple(allocator, &.{ u(@backingInt(MessageType.presence_subscribe)), u(1) });
    defer allocator.free(subscribe);
    try decode.extractPresenceSubscribeFast(subscribe);

    const subscribe_shared = try tuple(allocator, &.{ u(@backingInt(MessageType.presence_subscribe_shared)), u(2) });
    defer allocator.free(subscribe_shared);
    try decode.extractPresenceSubscribeSharedFast(subscribe_shared);

    const remove = try tuple(allocator, &.{ u(@backingInt(MessageType.presence_remove)), u(3) });
    defer allocator.free(remove);
    try decode.extractPresenceRemoveFast(remove);

    const unsubscribe = try tuple(allocator, &.{ u(@backingInt(MessageType.presence_unsubscribe)), u(4) });
    defer allocator.free(unsubscribe);
    try decode.extractPresenceUnsubscribeFast(unsubscribe);

    const unsubscribe_shared = try tuple(allocator, &.{ u(@backingInt(MessageType.presence_unsubscribe_shared)), u(5) });
    defer allocator.free(unsubscribe_shared);
    try decode.extractPresenceUnsubscribeSharedFast(unsubscribe_shared);
}

// === Actions ===

test "extractActionCallFast: timeout and params" {
    const allocator = std.heap.smp_allocator;
    const bytes = try tuple(allocator, &.{
        u(@backingInt(MessageType.action_call)),
        u(12),
        u(3),
        u(250),
        try arrayOf(allocator, &.{u(0)}),
    });
    defer allocator.free(bytes);

    const result = try decode.extractActionCallFast(bytes, allocator);
    try testing.expectEqual(@as(u64, 3), result.action_id);
    try testing.expectEqual(@as(?u64, 250), result.timeoutMs);
    try testing.expect(result.params == .arr);
}

test "extractActionCallFast: nil timeout" {
    const allocator = std.heap.smp_allocator;
    const bytes = try tuple(allocator, &.{
        u(@backingInt(MessageType.action_call)),
        u(13),
        u(3),
        Payload{ .nil = {} },
        try emptyArr(allocator),
    });
    defer allocator.free(bytes);

    const result = try decode.extractActionCallFast(bytes, allocator);
    try testing.expect(result.timeoutMs == null);
}

test "extractActionRegisterFast and extractActionReplyFast" {
    const allocator = std.heap.smp_allocator;

    const register = try tuple(allocator, &.{
        u(@backingInt(MessageType.action_register)),
        u(14),
        try arrayOf(allocator, &.{u(1)}),
        Payload{ .nil = {} },
    });
    defer allocator.free(register);
    const register_req = try decode.extractActionRegisterFast(register, allocator);
    try testing.expect(register_req.action_ids == .arr);
    try testing.expect(register_req.pattern == null);

    const pattern_register = try tuple(allocator, &.{
        u(@backingInt(MessageType.action_register)),
        u(16),
        try arrayOf(allocator, &.{u(1)}),
        try str(allocator, "room:*"),
    });
    defer allocator.free(pattern_register);
    const pattern_req = try decode.extractActionRegisterFast(pattern_register, allocator);
    try testing.expectEqualStrings("room:*", pattern_req.pattern.?);

    // The pattern slot is required; a non-string pattern is malformed.
    const short_register = try tuple(allocator, &.{
        u(@backingInt(MessageType.action_register)),
        u(17),
        try arrayOf(allocator, &.{u(1)}),
    });
    defer allocator.free(short_register);
    try testing.expectError(error.InvalidMessageFormat, decode.extractActionRegisterFast(short_register, allocator));
    const bad_pattern = try tuple(allocator, &.{
        u(@backingInt(MessageType.action_register)),
        u(18),
        try arrayOf(allocator, &.{u(1)}),
        u(5),
    });
    defer allocator.free(bad_pattern);
    try testing.expectError(error.InvalidMessageFormat, decode.extractActionRegisterFast(bad_pattern, allocator));

    const reply = try tuple(allocator, &.{
        u(@backingInt(MessageType.action_reply)),
        u(15),
        u(9),
        Payload{ .bool = true },
        try emptyArr(allocator),
    });
    defer allocator.free(reply);
    const reply_req = try decode.extractActionReplyFast(reply, allocator);
    try testing.expectEqual(@as(u64, 9), reply_req.execId);
    try testing.expect(reply_req.ok);
}

test "extractActionUnregisterFast reads listed or all actions" {
    const allocator = std.heap.smp_allocator;
    const listed = try tuple(allocator, &.{
        u(@backingInt(MessageType.action_unregister)),
        u(20),
        try arrayOf(allocator, &.{ u(0), u(2) }),
    });
    defer allocator.free(listed);
    const listed_req = try decode.extractActionUnregisterFast(listed, allocator);
    try testing.expectEqual(@as(usize, 2), listed_req.action_ids.?.arr.len);

    const all = try tuple(allocator, &.{
        u(@backingInt(MessageType.action_unregister)),
        u(21),
        Payload{ .nil = {} },
    });
    defer allocator.free(all);
    const all_req = try decode.extractActionUnregisterFast(all, allocator);
    try testing.expect(all_req.action_ids == null);

    const short = try tuple(allocator, &.{
        u(@backingInt(MessageType.action_unregister)),
        u(22),
    });
    defer allocator.free(short);
    try testing.expectError(error.InvalidMessageFormat, decode.extractActionUnregisterFast(short, allocator));
}

// === Zero-copy subtree decode (PR1 Task 1.2) ===

fn expectBorrowed(frame: []const u8, slice: []const u8) !void {
    const f0 = @intFromPtr(frame.ptr);
    const s0 = @intFromPtr(slice.ptr);
    try testing.expect(s0 >= f0);
    try testing.expect(s0 + slice.len <= f0 + frame.len);
}

test "readSubtree: scalars decode and advance pos exactly" {
    const allocator = std.heap.smp_allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const cases = [_]Payload{
        .nil,
        .{ .bool = true },
        .{ .int = -7 },
        .{ .uint = 42 },
        .{ .float = 1.5 },
    };
    for (cases) |value| {
        const frame = try encodePayload(allocator, value);
        defer allocator.free(frame);

        var pos: usize = 0;
        const decoded = try decode.readSubtree(frame, &pos, arena.allocator());
        try testing.expectEqual(frame.len, pos);
        switch (value) {
            .nil => try testing.expect(decoded == .nil),
            .bool => try testing.expectEqual(value.bool, decoded.bool),
            .int => try testing.expectEqual(value.int, decoded.int),
            .uint => try testing.expectEqual(value.uint, decoded.uint),
            .float => try testing.expectEqual(value.float, decoded.float),
            else => unreachable,
        }
    }
}

test "readSubtree: str/bin/ext bodies borrow the frame and pos advances" {
    const allocator = std.heap.smp_allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const str_body = "zero-copy-tenant";
    const bin_body = [_]u8{ 0xde, 0xad, 0xbe, 0xef };
    const ext_body = [_]u8{ 1, 2, 3, 4 };

    const str_p = try str(allocator, str_body);
    const bin_p = try Payload.binToPayload(&bin_body, allocator);
    const ext_p = try Payload.extToPayload(7, &ext_body, allocator);
    const arr = try arrayOf(allocator, &.{ str_p, bin_p, ext_p, u(42) });
    defer arr.free(allocator);

    const frame = try encodePayload(allocator, arr);
    defer allocator.free(frame);

    var pos: usize = 0;
    const decoded = try decode.readSubtree(frame, &pos, arena.allocator());
    try testing.expectEqual(frame.len, pos);
    try testing.expect(decoded == .arr);
    try testing.expectEqual(@as(usize, 4), decoded.arr.len);

    const got_str = decoded.arr[0].str.value();
    try testing.expectEqualStrings(str_body, got_str);
    try expectBorrowed(frame, got_str);

    const got_bin = decoded.arr[1].bin.value();
    try testing.expectEqualSlices(u8, &bin_body, got_bin);
    try expectBorrowed(frame, got_bin);

    const got_ext = decoded.arr[2].ext;
    try testing.expectEqual(@as(i8, 7), got_ext.type);
    try testing.expectEqualSlices(u8, &ext_body, got_ext.data);
    try expectBorrowed(frame, got_ext.data);

    try testing.expectEqual(@as(u64, 42), decoded.arr[3].uint);
}

test "readSubtree: decodes from a nonzero cursor offset" {
    const allocator = std.heap.smp_allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const body = try str(allocator, "cursor");
    defer body.free(allocator);
    const subtree = try encodePayload(allocator, body);
    defer allocator.free(subtree);

    const frame = try allocator.alloc(u8, 1 + subtree.len);
    defer allocator.free(frame);
    frame[0] = 0x2a; // positive fixint 42 prefix
    @memcpy(frame[1..], subtree);

    var pos: usize = 1;
    const decoded = try decode.readSubtree(frame, &pos, arena.allocator());
    try testing.expectEqualStrings("cursor", decoded.str.value());
    try testing.expectEqual(@as(usize, 1 + subtree.len), pos);
}

test "readSubtree: truncated input is rejected" {
    const allocator = std.heap.smp_allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    // A cut string body trips the slice source's bounds check.
    const body = try str(allocator, "a reasonably long string body");
    defer body.free(allocator);
    const full = try encodePayload(allocator, body);
    defer allocator.free(full);
    const truncated = full[0 .. full.len - 4];
    var pos: usize = 0;
    try testing.expectError(error.EndOfStream, decode.readSubtree(truncated, &pos, arena.allocator()));

    // An array header promising elements that never arrive fails while reading
    // the missing marker byte. The slice source reports LengthReading here;
    // both truncation tags map to the same fallback wire error.
    const arr_header = [_]u8{0x93}; // fixarray of 3, no elements
    var pos2: usize = 0;
    try testing.expectError(error.LengthReading, decode.readSubtree(&arr_header, &pos2, arena.allocator()));

    const wire_errors = @import("../wire/errors.zig");
    try testing.expectEqualStrings(
        wire_errors.getWireError(error.EndOfStream).code,
        wire_errors.getWireError(error.LengthReading).code,
    );
}

fn oversizedHeader(allocator: std.mem.Allocator, marker: u8, len: u32, with_type: bool) ![]u8 {
    const body_len: usize = msgpack.wire_limits.max_string_length + 1;
    const header_len: usize = if (with_type) 6 else 5; // marker + u32 (+ ext type)
    const raw = try allocator.alloc(u8, header_len + body_len);
    raw[0] = marker;
    std.mem.writeInt(u32, raw[1..5], len, .big);
    if (with_type) raw[5] = 7;
    @memset(raw[header_len..], 'x');
    return raw;
}

test "readSubtree: every wire length limit keeps its error tag" {
    const allocator = std.heap.smp_allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const over: u32 = @intCast(msgpack.wire_limits.max_string_length + 1);

    // str32 0xdb, bin32 0xc6, ext32 0xc9 (type byte after length).
    const str_raw = try oversizedHeader(allocator, 0xdb, over, false);
    defer allocator.free(str_raw);
    var p1: usize = 0;
    try testing.expectError(error.StringTooLong, decode.readSubtree(str_raw, &p1, a));

    const bin_raw = try oversizedHeader(allocator, 0xc6, over, false);
    defer allocator.free(bin_raw);
    var p2: usize = 0;
    try testing.expectError(error.BinDataLengthTooLong, decode.readSubtree(bin_raw, &p2, a));

    const ext_raw = try oversizedHeader(allocator, 0xc9, over, true);
    defer allocator.free(ext_raw);
    var p3: usize = 0;
    try testing.expectError(error.ExtDataTooLarge, decode.readSubtree(ext_raw, &p3, a));

    // array32 / map32 headers are rejected from the header before elements.
    const arr_raw = [_]u8{ 0xdd, 0x00, 0x01, 0x86, 0xa1 }; // 100_001
    var p4: usize = 0;
    try testing.expectError(error.ArrayTooLarge, decode.readSubtree(&arr_raw, &p4, a));

    const map_raw = [_]u8{ 0xdf, 0x00, 0x01, 0x86, 0xa1 }; // 100_001
    var p5: usize = 0;
    try testing.expectError(error.MapTooLarge, decode.readSubtree(&map_raw, &p5, a));

    // Depth: 40 nested fixarray(1) headers exceed max_depth 32.
    var depth_raw: [41]u8 = undefined;
    for (depth_raw[0..40]) |*b| b.* = 0x91;
    depth_raw[40] = 0x01;
    var p6: usize = 0;
    try testing.expectError(error.MaxDepthExceeded, decode.readSubtree(&depth_raw, &p6, a));
}

test "readSubtree: repeated violations do not corrupt later valid decodes" {
    const allocator = std.heap.smp_allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const over: u32 = @intCast(msgpack.wire_limits.max_string_length + 1);
    const bad = try oversizedHeader(allocator, 0xdb, over, false);
    defer allocator.free(bad);

    for (0..5) |_| {
        var pos: usize = 0;
        try testing.expectError(error.StringTooLong, decode.readSubtree(bad, &pos, arena.allocator()));
    }

    const good_body = try str(allocator, "still works");
    defer good_body.free(allocator);
    const good = try encodePayload(allocator, good_body);
    defer allocator.free(good);
    var pos: usize = 0;
    const decoded = try decode.readSubtree(good, &pos, arena.allocator());
    try testing.expectEqualStrings("still works", decoded.str.value());
    try testing.expectEqual(good.len, pos);
}
