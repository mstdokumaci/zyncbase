const std = @import("std");

const helpers = @import("../app_test_helpers.zig");
const auth_parse = @import("../authorization/parse.zig");
const msgpack = @import("../msgpack_utils.zig");
const typed_doc_id = @import("../typed/doc_id.zig");
const WebSocket = @import("../uwebsockets_wrapper.zig").WebSocket;
const MessageType = @import("../wire/message_type.zig").MessageType;
const Connection = @import("state.zig").Connection;

const testing = std.testing;
const AppTestContext = helpers.AppTestContext;

const schema_json =
    \\{
    \\  "version": "1.0.0",
    \\  "store": { "users": { "fields": {} } },
    \\  "presence": { "user": { "status": { "type": "string" } } }
    \\}
;

const auth_json =
    \\{
    \\  "namespaces": [
    \\    { "pattern": "tenant:{tenant}", "storeFilter": true, "presenceRead": true, "presenceWrite": true }
    \\  ],
    \\  "store": []
    \\}
;

const RawConn = struct {
    app: *AppTestContext,
    ws: *WebSocket,
    conn: *Connection,

    fn close(self: *RawConn) void {
        self.app.connection_manager.onClose(self.ws, 1000, "");
        if (self.conn.release()) self.app.releaseConnection(self.conn);
        self.app.memory_strategy.generalAllocator().destroy(self.ws);
    }
};

fn openRaw(app: *AppTestContext) !RawConn {
    const gpa = app.memory_strategy.generalAllocator();
    const ws = try gpa.create(WebSocket);
    ws.* = helpers.createMockWebSocketWithExternalId(gpa, helpers.test_external_user_id);
    try app.connection_manager.onOpen(ws);
    const conn = try app.connection_manager.acquireConnection(ws.getConnId());
    return .{ .app = app, .ws = ws, .conn = conn };
}

fn presenceNamespaceFrame(allocator: std.mem.Allocator, msg_id: u64, namespace: []const u8) ![]const u8 {
    const ns = try msgpack.Payload.strToPayload(namespace, allocator);
    defer ns.free(allocator);
    var tuple = [_]msgpack.Payload{
        msgpack.Payload.uintToPayload(@backingInt(MessageType.presence_set_namespace)),
        msgpack.Payload.uintToPayload(msg_id),
        ns,
    };
    return helpers.encodePayloadToBytes(allocator, .{ .arr = tuple[0..] });
}

fn expectCaptureBorrowsNamespace(conn: *const Connection) !void {
    const ns = conn.presence_namespace orelse return error.TestExpectedValue;
    const caps = conn.presence_binding.captures;
    try testing.expect(caps.len >= 1);
    const ptr = caps[0].value.ptr;
    const start = @intFromPtr(ns.ptr);
    try testing.expect(@intFromPtr(ptr) >= start);
    try testing.expect(@intFromPtr(ptr) + caps[0].value.len <= start + ns.len);
}

test "namespace binding: populated on handshake, rebuilt on switch, freed on reset" {
    const allocator = std.testing.allocator;
    var app: AppTestContext = undefined;
    try app.initWithSchemaJSON(allocator, "binding-lifecycle", schema_json);
    defer app.deinit();

    app.auth_config.deinit();
    app.auth_config = try auth_parse.initFromJson(allocator, auth_json, &app.schema, .{});
    app.handler.security_config.max_messages_per_second = 0;

    _ = try app.resolveStoreScopeForTest("tenant:acme", helpers.test_external_user_id);

    var raw = try openRaw(&app);
    defer raw.close();
    const conn = raw.conn;

    try testing.expect(!conn.presence_binding.populated);

    const frame1 = try presenceNamespaceFrame(allocator, 1, "tenant:acme");
    defer allocator.free(frame1);
    try app.handler.handleMessage(conn, frame1);

    try testing.expect(conn.presence_ready);
    try testing.expect(conn.presence_binding.populated);
    try testing.expect(conn.presence_binding.rule != null);
    try testing.expectEqual(@as(usize, 1), conn.presence_binding.captures.len);
    try testing.expectEqualStrings("tenant", conn.presence_binding.captures[0].name);
    try testing.expectEqualStrings("acme", conn.presence_binding.captures[0].value);
    try expectCaptureBorrowsNamespace(conn);

    // Switch to a second namespace through the same cached handshake.
    _ = try app.resolveStoreScopeForTest("tenant:globex", helpers.test_external_user_id);
    const frame2 = try presenceNamespaceFrame(allocator, 2, "tenant:globex");
    defer allocator.free(frame2);
    try app.handler.handleMessage(conn, frame2);

    try testing.expectEqualStrings("globex", conn.presence_binding.captures[0].value);
    try expectCaptureBorrowsNamespace(conn);

    // Scope reset releases the connection-owned capture slice and clears state.
    conn.resetPresenceScopeLocked();
    try testing.expect(!conn.presence_binding.populated);
    try testing.expectEqual(@as(usize, 0), conn.presence_binding.captures.len);
    try testing.expect(conn.presence_namespace == null);
}

test "namespace binding: populated by asynchronous resolution outcome" {
    const allocator = std.testing.allocator;
    var app: AppTestContext = undefined;
    try app.initWithSchemaJSON(allocator, "binding-async", schema_json);
    defer app.deinit();

    app.auth_config.deinit();
    app.auth_config = try auth_parse.initFromJson(allocator, auth_json, &app.schema, .{});

    var raw = try openRaw(&app);
    defer raw.close();
    const conn = raw.conn;

    const ns_owned = try conn.allocator.dupe(u8, "tenant:acme");
    conn.beginPresenceScopeResolutionLocked(ns_owned);
    const seq = conn.presence_scope_seq;

    const bytes = app.handler.applyResolutionOutcome(conn, &.{
        .msg_id = 7,
        .scope_seq = seq,
        .namespace_id = 1,
        .user_doc_id = typed_doc_id.zero,
        .is_presence = true,
    }, allocator) orelse return error.TestExpectedValue;
    defer allocator.free(bytes);

    try testing.expect(conn.presence_ready);
    try testing.expect(conn.presence_binding.populated);
    try testing.expect(conn.presence_binding.rule != null);
    try testing.expectEqualStrings("acme", conn.presence_binding.captures[0].value);
    try expectCaptureBorrowsNamespace(conn);
}

test "namespace binding: pooled connection reuse starts unpopulated" {
    const allocator = std.testing.allocator;
    var app: AppTestContext = undefined;
    try app.initWithSchemaJSON(allocator, "binding-reuse", schema_json);
    defer app.deinit();

    app.auth_config.deinit();
    app.auth_config = try auth_parse.initFromJson(allocator, auth_json, &app.schema, .{});
    app.handler.security_config.max_messages_per_second = 0;
    _ = try app.resolveStoreScopeForTest("tenant:acme", helpers.test_external_user_id);

    {
        var raw = try openRaw(&app);
        const frame = try presenceNamespaceFrame(allocator, 1, "tenant:acme");
        defer allocator.free(frame);
        try app.handler.handleMessage(raw.conn, frame);
        try testing.expect(raw.conn.presence_binding.populated);
        raw.close();
    }

    // The pooled object (or a fresh preallocated one) must carry no binding.
    // A direct pool acquire/release is not refcount-gated like a manager conn.
    const reused = try app.memory_strategy.acquireConnection();
    defer app.memory_strategy.releaseConnection(reused);
    try testing.expect(!reused.store_binding.populated);
    try testing.expect(!reused.presence_binding.populated);
    try testing.expectEqual(@as(usize, 0), reused.store_binding.captures.len);
    try testing.expectEqual(@as(usize, 0), reused.presence_binding.captures.len);
}

fn appendUint(buf: *std.ArrayList(u8), allocator: std.mem.Allocator, value: u64) !void {
    if (value <= 0x7f) {
        try buf.append(allocator, @intCast(value));
    } else if (value <= std.math.maxInt(u8)) {
        try buf.append(allocator, 0xcc);
        try buf.append(allocator, @intCast(value));
    } else if (value <= std.math.maxInt(u16)) {
        try buf.append(allocator, 0xcd);
        try buf.append(allocator, @intCast(value >> 8));
        try buf.append(allocator, @intCast(value & 0xff));
    } else {
        try buf.append(allocator, 0xce);
        try buf.append(allocator, @intCast((value >> 24) & 0xff));
        try buf.append(allocator, @intCast((value >> 16) & 0xff));
        try buf.append(allocator, @intCast((value >> 8) & 0xff));
        try buf.append(allocator, @intCast(value & 0xff));
    }
}

/// Builds a StoreSet frame whose value subtree is an oversized str32, without
/// going through the encoder (which enforces the same length limit).
fn oversizedStoreSetFrame(allocator: std.mem.Allocator) ![]u8 {
    const big_len: u32 = 1024 * 1024 + 1;
    var buf = std.ArrayList(u8).empty;
    errdefer buf.deinit(allocator);

    try buf.append(allocator, 0x95); // fixarray(5)
    try appendUint(&buf, allocator, @backingInt(MessageType.store_set));
    try appendUint(&buf, allocator, 1);

    // path = [table_index 0, 16-byte doc id bin]
    try buf.append(allocator, 0x92);
    try buf.append(allocator, 0x00);
    try buf.append(allocator, 0xc4); // bin8
    try buf.append(allocator, 16);
    try buf.appendNTimes(allocator, 0, 16);

    // value = str32 with big_len bytes
    try buf.append(allocator, 0xdb);
    var len_bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &len_bytes, big_len, .big);
    try buf.appendSlice(allocator, &len_bytes);
    try buf.appendNTimes(allocator, 'z', big_len);

    // optional precondition = nil
    try buf.append(allocator, 0xc0);

    return buf.toOwnedSlice(allocator);
}

test "repeated wire-limit violations are recorded for the connection" {
    const allocator = std.testing.allocator;
    var app: AppTestContext = undefined;
    try app.init(allocator, "binding-violations", &.{});
    defer app.deinit();
    app.handler.security_config.max_messages_per_second = 0;

    const sc = try app.setupMockConnection();
    defer sc.deinit();

    const frame = try oversizedStoreSetFrame(allocator);
    defer allocator.free(frame);

    for (0..10) |_| {
        try app.handler.handleMessage(sc.conn, frame);
    }

    const count = app.violation_tracker.violations.get(sc.conn.id) orelse 0;
    try testing.expectEqual(@as(u32, 10), count);
}
