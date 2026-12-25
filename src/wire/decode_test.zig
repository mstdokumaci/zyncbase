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
