const std = @import("std");

const msgpack = @import("../msgpack_utils.zig");
const schema_types = @import("../schema/types.zig");
const typed_doc_id = @import("../typed/doc_id.zig");
const wire_encode = @import("../wire/encode.zig");
const th = @import("test_helpers.zig");
const SendQueueType = @import("../connection/send_queue.zig").SendQueue;
const MemoryStrategy = @import("../memory/strategy.zig").MemoryStrategy;
const PresenceEventTag = @import("../wire/message_type.zig").PresenceEventTag;
const PresenceManager = @import("manager.zig").PresenceManager;
const PresenceWorker = @import("worker.zig").PresenceWorker;

const testing = std.testing;
const docIdFromBytes = typed_doc_id.fromBytes;
const zeroDocId = typed_doc_id.zero;
const freeTestFields = th.freeTestFields;
const makePresencePatch = th.makePresencePatch;
const makeTestSharedFields = th.makeTestSharedFields;
const makeTestUserFields = th.makeTestUserFields;

test "PresenceManager - setUser creates record and queues pending update" {
    const allocator = std.testing.allocator;
    const user_fields = try makeTestUserFields(allocator);
    defer freeTestFields(allocator, user_fields);
    const shared_fields = try makeTestSharedFields(allocator);
    defer freeTestFields(allocator, shared_fields);

    var manager: PresenceManager = undefined;
    manager.init(testing.io, allocator, user_fields, shared_fields);
    defer manager.deinit();

    var patch = try makePresencePatch(allocator, &.{
        .{ .idx = 0, .value = .{ .float = 100.0 } },
    });
    defer patch.free(allocator);

    try manager.setUser(1, zeroDocId, 1, patch);

    try testing.expectEqual(@as(usize, 1), manager.namespaces.get(1).?.users.count());
    try testing.expectEqual(@as(usize, 1), manager.pendingUpdateCount());
    const ns = manager.namespaces.get(1) orelse return error.TestExpectedValue;
    try testing.expectEqual(@as(usize, 1), ns.dirty_users.items.len);
    const user = ns.users.get(zeroDocId) orelse return error.TestExpectedValue;
    try testing.expect(user.broadcast == .join);
}

test "PresenceManager - nil patch clears a user field in the snapshot" {
    const allocator = std.testing.allocator;
    const user_fields = try makeTestUserFields(allocator);
    defer freeTestFields(allocator, user_fields);
    const shared_fields = try makeTestSharedFields(allocator);
    defer freeTestFields(allocator, shared_fields);

    var manager: PresenceManager = undefined;
    manager.init(testing.io, allocator, user_fields, shared_fields);
    defer manager.deinit();

    var set_patch = try makePresencePatch(allocator, &.{
        .{ .idx = 0, .value = .{ .float = 100.0 } },
    });
    defer set_patch.free(allocator);
    try manager.setUser(1, zeroDocId, 1, set_patch);

    var clear_patch = try makePresencePatch(allocator, &.{
        .{ .idx = 0, .value = .nil },
    });
    defer clear_patch.free(allocator);
    try manager.setUser(1, zeroDocId, 1, clear_patch);

    const info = try manager.onSubscribeUser(1, 100, 0);
    const user = info.ns.users.get(zeroDocId) orelse return error.TestExpectedValue;
    const value = user.record.values[0];
    try testing.expect(value != null);
    try testing.expectEqual(.nil, std.meta.activeTag(value.?));
}

test "PresenceManager - setShared creates record and queues pending update" {
    const allocator = std.testing.allocator;
    const user_fields = try makeTestUserFields(allocator);
    defer freeTestFields(allocator, user_fields);
    const shared_fields = try makeTestSharedFields(allocator);
    defer freeTestFields(allocator, shared_fields);

    var manager: PresenceManager = undefined;
    manager.init(testing.io, allocator, user_fields, shared_fields);
    defer manager.deinit();

    var patch = try makePresencePatch(allocator, &.{
        .{ .idx = 0, .value = .{ .uint = 5 } },
    });
    defer patch.free(allocator);

    try manager.setShared(1, patch, 42);

    try testing.expect(manager.namespaces.get(1).?.shared != null);
    try testing.expect(manager.namespaces.get(1).?.shared_pending);
    try testing.expectEqual(@as(usize, 1), manager.pendingUpdateCount());
}

test "PresenceManager - setUser coalesces pending updates for same user" {
    const allocator = std.testing.allocator;
    const user_fields = try makeTestUserFields(allocator);
    defer freeTestFields(allocator, user_fields);
    const shared_fields = try makeTestSharedFields(allocator);
    defer freeTestFields(allocator, shared_fields);

    var manager: PresenceManager = undefined;
    manager.init(testing.io, allocator, user_fields, shared_fields);
    defer manager.deinit();

    var patch1 = try makePresencePatch(allocator, &.{
        .{ .idx = 0, .value = .{ .uint = 1 } },
    });
    defer patch1.free(allocator);
    try manager.setUser(1, zeroDocId, 1, patch1);

    var patch2 = try makePresencePatch(allocator, &.{
        .{ .idx = 1, .value = .{ .uint = 2 } },
    });
    defer patch2.free(allocator);
    try manager.setUser(1, zeroDocId, 1, patch2);

    try testing.expectEqual(@as(usize, 1), manager.pendingUpdateCount());
    try testing.expectEqual(@as(usize, 1), manager.namespaces.get(1).?.dirty_users.items.len);

    const decoded = try encodePendingUserBroadcast(allocator, &manager, 1);
    defer decoded.free(allocator);
    const entry = findUserEntry(decoded.arr[1], zeroDocId) orelse return error.TestExpectedValue;
    try testing.expectEqual(@as(usize, 1), decoded.arr[1].arr.len);
    try testing.expectEqual(@as(usize, 4), entry.arr[2].arr.len);
}

test "PresenceManager - coalesced pending update replaces duplicate field last-wins" {
    const allocator = std.testing.allocator;
    const user_fields = try makeTestUserFields(allocator);
    defer freeTestFields(allocator, user_fields);
    const shared_fields = try makeTestSharedFields(allocator);
    defer freeTestFields(allocator, shared_fields);

    var manager: PresenceManager = undefined;
    manager.init(testing.io, allocator, user_fields, shared_fields);
    defer manager.deinit();

    var patch1 = try makePresencePatch(allocator, &.{
        .{ .idx = 0, .value = .{ .float = 1.0 } },
    });
    defer patch1.free(allocator);
    try manager.setUser(1, zeroDocId, 1, patch1);

    var patch2 = try makePresencePatch(allocator, &.{
        .{ .idx = 0, .value = .{ .float = 2.0 } },
    });
    defer patch2.free(allocator);
    try manager.setUser(1, zeroDocId, 1, patch2);

    const decoded = try encodePendingUserBroadcast(allocator, &manager, 1);
    defer decoded.free(allocator);
    const entry = findUserEntry(decoded.arr[1], zeroDocId) orelse return error.TestExpectedValue;
    try testing.expectEqual(@as(usize, 2), entry.arr[2].arr.len);
    try testing.expectEqual(@as(u64, 0), entry.arr[2].arr[0].uint);
    try testing.expectEqual(@as(f64, 2.0), entry.arr[2].arr[1].float);

    // Duplicate indices inside one patch stay one field with last-wins value.
    var dup = try makePresencePatch(allocator, &.{
        .{ .idx = 0, .value = .{ .float = 1.0 } },
        .{ .idx = 0, .value = .{ .float = 2.0 } },
    });
    defer dup.free(allocator);
    try manager.setUser(1, zeroDocId, 1, dup);

    const decoded_dup = try encodePendingUserBroadcast(allocator, &manager, 1);
    defer decoded_dup.free(allocator);
    const dup_entry = findUserEntry(decoded_dup.arr[1], zeroDocId) orelse return error.TestExpectedValue;
    try testing.expectEqual(@as(usize, 2), dup_entry.arr[2].arr.len);
    try testing.expectEqual(@as(f64, 2.0), dup_entry.arr[2].arr[1].float);
}

test "PresenceManager - setShared coalesces pending shared updates for same namespace" {
    const allocator = std.testing.allocator;
    const user_fields = try makeTestUserFields(allocator);
    defer freeTestFields(allocator, user_fields);
    const shared_fields = try makeTestSharedFields(allocator);
    defer freeTestFields(allocator, shared_fields);

    var manager: PresenceManager = undefined;
    manager.init(testing.io, allocator, user_fields, shared_fields);
    defer manager.deinit();

    var patch1 = try makePresencePatch(allocator, &.{
        .{ .idx = 0, .value = .{ .uint = 5 } },
    });
    defer patch1.free(allocator);
    try manager.setShared(1, patch1, 42);

    var patch2 = try makePresencePatch(allocator, &.{
        .{ .idx = 1, .value = .{ .bool = true } },
    });
    defer patch2.free(allocator);
    try manager.setShared(1, patch2, 43);

    try testing.expectEqual(@as(usize, 1), manager.pendingUpdateCount());
    const ns = manager.namespaces.get(1) orelse return error.TestExpectedValue;
    try testing.expect(ns.shared_pending);

    const shared = ns.shared orelse return error.TestExpectedValue;
    const bytes = try wire_encode.encodeSharedStateBroadcast(allocator, &shared);
    defer allocator.free(bytes);
    var reader: std.Io.Reader = .fixed(bytes);
    const decoded = try msgpack.decode(allocator, &reader);
    defer decoded.free(allocator);
    try testing.expectEqual(@as(usize, 1), decoded.arr[1].arr.len);
    try testing.expectEqual(@as(usize, 4), decoded.arr[1].arr[0].arr.len);
}

test "PresenceManager - removeConnection drops empty namespace without shared state immediately" {
    const allocator = std.testing.allocator;
    const user_fields = try makeTestUserFields(allocator);
    defer freeTestFields(allocator, user_fields);
    const shared_fields = try makeTestSharedFields(allocator);
    defer freeTestFields(allocator, shared_fields);

    var manager: PresenceManager = undefined;
    manager.init(testing.io, allocator, user_fields, shared_fields);
    defer manager.deinit();

    var patch = try makePresencePatch(allocator, &.{
        .{ .idx = 0, .value = .{ .float = 1.0 } },
    });
    defer patch.free(allocator);
    try manager.setUser(1, zeroDocId, 1, patch);
    try testing.expectEqual(@as(usize, 1), manager.pendingUpdateCount());

    try manager.removeConnection(1, zeroDocId, 1);

    // Unflushed join canceled; no shared state so namespace entry is freed immediately.
    try testing.expectEqual(@as(usize, 0), manager.pendingUpdateCount());
    try testing.expect(manager.namespaces.get(1) == null);
}

test "PresenceManager - failed leave reservation preserves user and pending state" {
    const allocator = std.testing.allocator;
    const user_fields = try makeTestUserFields(allocator);
    defer freeTestFields(allocator, user_fields);
    const shared_fields = try makeTestSharedFields(allocator);
    defer freeTestFields(allocator, shared_fields);

    var failing = std.testing.FailingAllocator.init(allocator, .{});
    var manager: PresenceManager = undefined;
    manager.init(testing.io, failing.allocator(), user_fields, shared_fields);
    defer manager.deinit();

    _ = try manager.onSubscribeUser(1, 500, 0);

    var patch = try makePresencePatch(allocator, &.{
        .{ .idx = 0, .value = .{ .float = 1.0 } },
    });
    defer patch.free(allocator);
    try manager.setUser(1, zeroDocId, 1, patch);
    manager.clearSharedPending(1);
    manager.clearUserPending(1);

    // The next allocation is the leaves reservation for a `.none` user.
    failing.fail_index = failing.allocations;
    try testing.expectError(error.OutOfMemory, manager.removeConnection(1, zeroDocId, 1));

    const ns = manager.namespaces.getPtr(1) orelse return error.TestExpectedValue;
    const user = ns.users.getPtr(zeroDocId) orelse return error.TestExpectedValue;
    try testing.expect(user.conns.contains(1));
    try testing.expect(user.broadcast == .none);
    try testing.expectEqual(@as(usize, 0), ns.leaves.items.len);
    try testing.expectEqual(@as(usize, 0), manager.pendingUpdateCount());

    // Retrying after the transient failure completes the leave normally.
    failing.fail_index = std.math.maxInt(usize);
    try manager.removeConnection(1, zeroDocId, 1);
    try testing.expectEqual(@as(usize, 0), ns.users.count());
    try testing.expectEqual(@as(usize, 1), ns.leaves.items.len);
    try testing.expectEqual(@as(usize, 1), manager.pendingUpdateCount());
}

test "PresenceManager - removeConnection on nonexistent namespace is no-op" {
    const allocator = std.testing.allocator;
    const user_fields = try makeTestUserFields(allocator);
    defer freeTestFields(allocator, user_fields);
    const shared_fields = try makeTestSharedFields(allocator);
    defer freeTestFields(allocator, shared_fields);

    var manager: PresenceManager = undefined;
    manager.init(testing.io, allocator, user_fields, shared_fields);
    defer manager.deinit();

    try manager.removeConnection(999, zeroDocId, 1);
    try testing.expectEqual(@as(usize, 0), manager.pendingUpdateCount());
}

test "PresenceManager - onSubscribeUser returns snapshot" {
    const allocator = std.testing.allocator;
    const user_fields = try makeTestUserFields(allocator);
    defer freeTestFields(allocator, user_fields);
    const shared_fields = try makeTestSharedFields(allocator);
    defer freeTestFields(allocator, shared_fields);

    var manager: PresenceManager = undefined;
    manager.init(testing.io, allocator, user_fields, shared_fields);
    defer manager.deinit();

    var patch = try makePresencePatch(allocator, &.{
        .{ .idx = 2, .value = try msgpack.Payload.strToPayload("online", allocator) },
    });
    defer patch.free(allocator);
    try manager.setUser(1, zeroDocId, 1, patch);

    const info = try manager.onSubscribeUser(1, 100, 0);

    try testing.expect(info.ns.users.get(zeroDocId) != null);

    const subs = info.ns.user_subs.values();
    try testing.expectEqual(@as(usize, 1), subs.len);
    try testing.expectEqual(@as(u64, 100), subs[0].conn_id);
}

test "PresenceManager - onSubscribeShared returns current state" {
    const allocator = std.testing.allocator;
    const user_fields = try makeTestUserFields(allocator);
    defer freeTestFields(allocator, user_fields);
    const shared_fields = try makeTestSharedFields(allocator);
    defer freeTestFields(allocator, shared_fields);

    var manager: PresenceManager = undefined;
    manager.init(testing.io, allocator, user_fields, shared_fields);
    defer manager.deinit();

    var set_patch = try makePresencePatch(allocator, &.{
        .{ .idx = 0, .value = .{ .uint = 3 } },
    });
    defer set_patch.free(allocator);
    try manager.setShared(1, set_patch, 42);

    const info = try manager.onSubscribeShared(1, 200, 0);
    try testing.expect(info.ns.shared != null);
    try testing.expect(info.ns.shared.?.values[0] != null);

    try testing.expectEqual(@as(usize, 1), manager.namespaces.get(1).?.shared_subs.count());
}

test "PresenceManager - onSubscribeShared returns null when no state" {
    const allocator = std.testing.allocator;
    const user_fields = try makeTestUserFields(allocator);
    defer freeTestFields(allocator, user_fields);
    const shared_fields = try makeTestSharedFields(allocator);
    defer freeTestFields(allocator, shared_fields);

    var manager: PresenceManager = undefined;
    manager.init(testing.io, allocator, user_fields, shared_fields);
    defer manager.deinit();

    const info = try manager.onSubscribeShared(1, 200, 0);
    try testing.expect(info.ns.shared == null);
}

test "PresenceManager - onUnsubscribeUser removes subscriber and frees empty namespace" {
    const allocator = std.testing.allocator;
    const user_fields = try makeTestUserFields(allocator);
    defer freeTestFields(allocator, user_fields);
    const shared_fields = try makeTestSharedFields(allocator);
    defer freeTestFields(allocator, shared_fields);

    var manager: PresenceManager = undefined;
    manager.init(testing.io, allocator, user_fields, shared_fields);
    defer manager.deinit();

    _ = try manager.onSubscribeUser(1, 100, 0);
    _ = try manager.onSubscribeUser(1, 200, 0);

    try testing.expectEqual(@as(usize, 2), manager.namespaces.get(1).?.user_subs.count());

    manager.onUnsubscribeUser(1, 100);
    {
        const ns = manager.namespaces.getPtr(1) orelse return error.TestExpectedValue;
        const subs = ns.user_subs.values();
        try testing.expectEqual(@as(usize, 1), subs.len);
        try testing.expectEqual(@as(u64, 200), subs[0].conn_id);
    }

    manager.onUnsubscribeUser(1, 200);
    try testing.expect(manager.namespaces.get(1) == null);
}

test "PresenceManager - setUser and setShared cancel grace period" {
    const allocator = std.testing.allocator;
    const user_fields = try makeTestUserFields(allocator);
    defer freeTestFields(allocator, user_fields);
    const shared_fields = try makeTestSharedFields(allocator);
    defer freeTestFields(allocator, shared_fields);

    var manager: PresenceManager = undefined;
    manager.init(testing.io, allocator, user_fields, shared_fields);
    defer manager.deinit();

    var shared_patch = try makePresencePatch(allocator, &.{
        .{ .idx = 0, .value = .{ .uint = 5 } },
    });
    defer shared_patch.free(allocator);
    try manager.setShared(1, shared_patch, 1);
    try manager.removeAllForConnection(1, zeroDocId, 1);

    try testing.expect(manager.namespaces.get(1).?.empty_at != null);

    var user_patch = try makePresencePatch(allocator, &.{
        .{ .idx = 0, .value = .{ .float = 2.0 } },
    });
    defer user_patch.free(allocator);
    try manager.setUser(1, zeroDocId, 2, user_patch);
    try testing.expect(manager.namespaces.get(1).?.empty_at == null);

    try manager.removeAllForConnection(1, zeroDocId, 2);
    try testing.expect(manager.namespaces.get(1).?.empty_at != null);

    try manager.setShared(1, shared_patch, 3);
    try testing.expect(manager.namespaces.get(1).?.empty_at == null);
}

test "PresenceManager - multiple users in same namespace" {
    const allocator = std.testing.allocator;
    const user_fields = try makeTestUserFields(allocator);
    defer freeTestFields(allocator, user_fields);
    const shared_fields = try makeTestSharedFields(allocator);
    defer freeTestFields(allocator, shared_fields);

    var manager: PresenceManager = undefined;
    manager.init(testing.io, allocator, user_fields, shared_fields);
    defer manager.deinit();

    const user_a = zeroDocId;
    var user_b_bytes: [16]u8 = @splat(1);
    const user_b = try docIdFromBytes(&user_b_bytes);

    var patch_a = try makePresencePatch(allocator, &.{
        .{ .idx = 2, .value = try msgpack.Payload.strToPayload("a", allocator) },
    });
    defer patch_a.free(allocator);
    try manager.setUser(1, user_a, 1, patch_a);

    var patch_b = try makePresencePatch(allocator, &.{
        .{ .idx = 2, .value = try msgpack.Payload.strToPayload("b", allocator) },
    });
    defer patch_b.free(allocator);
    try manager.setUser(1, user_b, 2, patch_b);

    try testing.expectEqual(@as(usize, 2), manager.namespaces.get(1).?.users.count());

    const info = try manager.onSubscribeUser(1, 300, 0);
    try testing.expectEqual(@as(usize, 2), info.ns.users.count());
}

test "PresenceManager - setUser tracks joined_at timestamp" {
    const allocator = std.testing.allocator;
    const user_fields = try makeTestUserFields(allocator);
    defer freeTestFields(allocator, user_fields);
    const shared_fields = try makeTestSharedFields(allocator);
    defer freeTestFields(allocator, shared_fields);

    var manager: PresenceManager = undefined;
    manager.init(testing.io, allocator, user_fields, shared_fields);
    defer manager.deinit();

    var patch = try makePresencePatch(allocator, &.{
        .{ .idx = 0, .value = .{ .float = 100.0 } },
    });
    defer patch.free(allocator);
    try manager.setUser(1, zeroDocId, 1, patch);

    const ns = manager.namespaces.getPtr(1) orelse return error.TestExpectedValue;
    const user = ns.users.get(zeroDocId) orelse return error.TestExpectedValue;
    const original_joined_at = user.joined_at;
    try testing.expect(original_joined_at > 0);

    var patch2 = try makePresencePatch(allocator, &.{
        .{ .idx = 0, .value = .{ .float = 200.0 } },
    });
    defer patch2.free(allocator);
    try manager.setUser(1, zeroDocId, 1, patch2);

    try testing.expectEqual(original_joined_at, manager.namespaces.get(1).?.users.get(zeroDocId).?.joined_at);
}

test "PresenceManager - kind set correctly before flush" {
    const allocator = std.testing.allocator;
    const user_fields = try makeTestUserFields(allocator);
    defer freeTestFields(allocator, user_fields);
    const shared_fields = try makeTestSharedFields(allocator);
    defer freeTestFields(allocator, shared_fields);

    var manager: PresenceManager = undefined;
    manager.init(testing.io, allocator, user_fields, shared_fields);
    defer manager.deinit();

    var patch1 = try makePresencePatch(allocator, &.{
        .{ .idx = 0, .value = .{ .float = 100.0 } },
    });
    defer patch1.free(allocator);
    try manager.setUser(1, zeroDocId, 1, patch1);

    var ns = manager.namespaces.getPtr(1) orelse return error.TestExpectedValue;
    try testing.expect(ns.users.get(zeroDocId).?.broadcast == .join);
    try testing.expectEqual(@as(usize, 1), ns.dirty_users.items.len);
    try testing.expectEqual(@as(usize, 1), manager.pendingUpdateCount());

    var patch2 = try makePresencePatch(allocator, &.{
        .{ .idx = 0, .value = .{ .float = 200.0 } },
    });
    defer patch2.free(allocator);
    try manager.setUser(1, zeroDocId, 1, patch2);
    ns = manager.namespaces.getPtr(1) orelse return error.TestExpectedValue;
    try testing.expectEqual(@as(usize, 1), ns.dirty_users.items.len);
    try testing.expect(ns.users.get(zeroDocId).?.broadcast == .join);
    try testing.expectEqual(@as(usize, 1), manager.pendingUpdateCount());

    try manager.removeConnection(1, zeroDocId, 1);
    try testing.expectEqual(@as(usize, 0), manager.pendingUpdateCount());
    try testing.expect(manager.namespaces.get(1) == null);

    // With a watcher, an update -> leave transition stays deliverable.
    _ = try manager.onSubscribeUser(1, 500, 0);
    try manager.setUser(1, zeroDocId, 1, patch1);
    manager.clearSharedPending(1);
    manager.clearUserPending(1);
    try manager.setUser(1, zeroDocId, 1, patch2);
    try manager.removeConnection(1, zeroDocId, 1);

    ns = manager.namespaces.getPtr(1) orelse return error.TestExpectedValue;
    try testing.expectEqual(@as(usize, 1), ns.leaves.items.len);
    try testing.expectEqual(zeroDocId, ns.leaves.items[0]);
    try testing.expectEqual(@as(usize, 1), manager.pendingUpdateCount());
}

test "PresenceManager - snapshot includes joined_at" {
    const allocator = std.testing.allocator;
    const user_fields = try makeTestUserFields(allocator);
    defer freeTestFields(allocator, user_fields);
    const shared_fields = try makeTestSharedFields(allocator);
    defer freeTestFields(allocator, shared_fields);

    var manager: PresenceManager = undefined;
    manager.init(testing.io, allocator, user_fields, shared_fields);
    defer manager.deinit();

    var patch = try makePresencePatch(allocator, &.{
        .{ .idx = 2, .value = try msgpack.Payload.strToPayload("online", allocator) },
    });
    defer patch.free(allocator);
    try manager.setUser(1, zeroDocId, 1, patch);

    const info = try manager.onSubscribeUser(1, 100, 0);

    try testing.expectEqual(@as(usize, 1), info.ns.users.count());
    try testing.expect(info.ns.users.get(zeroDocId).?.joined_at > 0);
}

test "PresenceManager - leave event after successful flush is preserved" {
    const allocator = std.testing.allocator;
    const user_fields = try makeTestUserFields(allocator);
    defer freeTestFields(allocator, user_fields);
    const shared_fields = try makeTestSharedFields(allocator);
    defer freeTestFields(allocator, shared_fields);

    var manager: PresenceManager = undefined;
    manager.init(testing.io, allocator, user_fields, shared_fields);
    defer manager.deinit();

    var patch = try makePresencePatch(allocator, &.{
        .{ .idx = 2, .value = try msgpack.Payload.strToPayload("online", allocator) },
    });
    defer patch.free(allocator);
    _ = try manager.onSubscribeUser(1, 500, 0);
    try manager.setUser(1, zeroDocId, 1, patch);
    manager.clearSharedPending(1);
    manager.clearUserPending(1);

    try manager.removeConnection(1, zeroDocId, 1);
    try testing.expectEqual(@as(usize, 1), manager.pendingUpdateCount());
    try testing.expectEqual(@as(usize, 1), manager.namespaces.get(1).?.leaves.items.len);

    const decoded = try encodePendingUserBroadcast(allocator, &manager, 1);
    defer decoded.free(allocator);
    try testing.expectEqual(@as(usize, 1), decoded.arr[1].arr.len);
    const entry = findUserEntry(decoded.arr[1], zeroDocId) orelse return error.TestExpectedValue;
    try testing.expectEqual(@as(usize, 2), entry.arr.len);
    try testing.expectEqual(@as(u64, @backingInt(PresenceEventTag.leave)), entry.arr[1].uint);

    // Without a watcher the same leave has no audience and the namespace is
    // dropped immediately, discarding the pending leave.
    manager.onUnsubscribeUser(1, 500);
    try testing.expectEqual(@as(usize, 0), manager.pendingUpdateCount());
    try testing.expect(manager.namespaces.get(1) == null);
}

test "PresenceManager - setUser after removeConnection coalesce resets kind to join" {
    const allocator = std.testing.allocator;
    const user_fields = try makeTestUserFields(allocator);
    defer freeTestFields(allocator, user_fields);
    const shared_fields = try makeTestSharedFields(allocator);
    defer freeTestFields(allocator, shared_fields);

    var manager: PresenceManager = undefined;
    manager.init(testing.io, allocator, user_fields, shared_fields);
    defer manager.deinit();

    _ = try manager.onSubscribeUser(1, 500, 0);

    var patch = try makePresencePatch(allocator, &.{
        .{ .idx = 2, .value = try msgpack.Payload.strToPayload("online", allocator) },
    });
    defer patch.free(allocator);
    try manager.setUser(1, zeroDocId, 1, patch);
    manager.clearSharedPending(1);
    manager.clearUserPending(1);

    var patch2 = try makePresencePatch(allocator, &.{
        .{ .idx = 0, .value = .{ .float = 42.0 } },
    });
    defer patch2.free(allocator);
    try manager.setUser(1, zeroDocId, 1, patch2);

    try manager.removeConnection(1, zeroDocId, 1);
    try testing.expectEqual(@as(usize, 1), manager.namespaces.get(1).?.leaves.items.len);

    var patch3 = try makePresencePatch(allocator, &.{
        .{ .idx = 1, .value = .{ .float = 99.0 } },
    });
    defer patch3.free(allocator);
    try manager.setUser(1, zeroDocId, 1, patch3);

    const ns = manager.namespaces.getPtr(1) orelse return error.TestExpectedValue;
    const user = ns.users.get(zeroDocId) orelse return error.TestExpectedValue;
    try testing.expect(user.broadcast == .join);
    try testing.expectEqual(@as(usize, 0), ns.leaves.items.len);
    try testing.expectEqual(@as(usize, 1), ns.dirty_users.items.len);
    try testing.expectEqual(@as(usize, 1), manager.pendingUpdateCount());
    try testing.expect(user.joined_at > 0);

    const decoded = try encodePendingUserBroadcast(allocator, &manager, 1);
    defer decoded.free(allocator);
    try testing.expectEqual(@as(usize, 1), decoded.arr[1].arr.len);
    const entry = findUserEntry(decoded.arr[1], zeroDocId) orelse return error.TestExpectedValue;
    try testing.expectEqual(@as(usize, 4), entry.arr.len);
    try testing.expectEqual(@as(u64, @backingInt(PresenceEventTag.join)), entry.arr[1].uint);
    try testing.expectEqual(@as(usize, 2), entry.arr[2].arr.len);
    try testing.expectEqual(@as(u64, 1), entry.arr[2].arr[0].uint);
    try testing.expectEqual(@as(f64, 99.0), entry.arr[2].arr[1].float);
}

test "PresenceManager - second connection keeps user after first leaves" {
    const allocator = std.testing.allocator;
    const user_fields = try makeTestUserFields(allocator);
    defer freeTestFields(allocator, user_fields);
    const shared_fields = try makeTestSharedFields(allocator);
    defer freeTestFields(allocator, shared_fields);

    var manager: PresenceManager = undefined;
    manager.init(testing.io, allocator, user_fields, shared_fields);
    defer manager.deinit();

    var patch1 = try makePresencePatch(allocator, &.{
        .{ .idx = 0, .value = .{ .float = 100.0 } },
    });
    defer patch1.free(allocator);
    var patch2 = try makePresencePatch(allocator, &.{
        .{ .idx = 1, .value = .{ .float = 200.0 } },
    });
    defer patch2.free(allocator);

    try manager.setUser(1, zeroDocId, 100, patch1);
    try manager.setUser(1, zeroDocId, 200, patch2);
    manager.clearSharedPending(1);
    manager.clearUserPending(1);

    try manager.removeConnection(1, zeroDocId, 100);
    try testing.expect(manager.namespaces.get(1) != null);
    try testing.expectEqual(@as(usize, 0), manager.pendingUpdateCount());

    try manager.removeConnection(1, zeroDocId, 200);
    try testing.expect(manager.namespaces.get(1) == null);
    try testing.expectEqual(@as(usize, 0), manager.pendingUpdateCount());
}

test "PresenceManager - removeAllForConnection only clears the last connection" {
    const allocator = std.testing.allocator;
    const user_fields = try makeTestUserFields(allocator);
    defer freeTestFields(allocator, user_fields);
    const shared_fields = try makeTestSharedFields(allocator);
    defer freeTestFields(allocator, shared_fields);

    var manager: PresenceManager = undefined;
    manager.init(testing.io, allocator, user_fields, shared_fields);
    defer manager.deinit();

    var patch1 = try makePresencePatch(allocator, &.{
        .{ .idx = 0, .value = .{ .float = 100.0 } },
    });
    defer patch1.free(allocator);
    var patch2 = try makePresencePatch(allocator, &.{
        .{ .idx = 1, .value = .{ .float = 200.0 } },
    });
    defer patch2.free(allocator);

    try manager.setUser(1, zeroDocId, 100, patch1);
    try manager.setUser(1, zeroDocId, 200, patch2);
    manager.clearSharedPending(1);
    manager.clearUserPending(1);

    try manager.removeAllForConnection(1, zeroDocId, 100);
    try testing.expect(manager.namespaces.get(1) != null);

    try manager.removeAllForConnection(1, zeroDocId, 200);
    try testing.expect(manager.namespaces.get(1) == null);
    try testing.expectEqual(@as(usize, 0), manager.pendingUpdateCount());
}

test "PresenceManager - removeConnection ignores unknown and repeated connections" {
    const allocator = std.testing.allocator;
    const user_fields = try makeTestUserFields(allocator);
    defer freeTestFields(allocator, user_fields);
    const shared_fields = try makeTestSharedFields(allocator);
    defer freeTestFields(allocator, shared_fields);

    var manager: PresenceManager = undefined;
    manager.init(testing.io, allocator, user_fields, shared_fields);
    defer manager.deinit();

    var patch = try makePresencePatch(allocator, &.{
        .{ .idx = 0, .value = .{ .float = 100.0 } },
    });
    defer patch.free(allocator);

    try manager.setUser(1, zeroDocId, 100, patch);

    try manager.removeConnection(1, zeroDocId, 999);
    try testing.expect(manager.namespaces.get(1) != null);

    try manager.removeConnection(1, zeroDocId, 100);
    try testing.expect(manager.namespaces.get(1) == null);

    try manager.removeConnection(1, zeroDocId, 100);
    try testing.expect(manager.namespaces.get(1) == null);

    var patch2 = try makePresencePatch(allocator, &.{
        .{ .idx = 0, .value = .{ .float = 101.0 } },
    });
    defer patch2.free(allocator);
    try manager.setUser(1, zeroDocId, 100, patch2);
    try testing.expect(manager.namespaces.get(1) != null);
    try manager.removeConnection(1, zeroDocId, 100);
    try testing.expect(manager.namespaces.get(1) == null);
}

test "PresenceManager - failed setUser does not keep a stale connection registration" {
    const allocator = std.testing.allocator;
    const user_fields = try makeTestUserFields(allocator);
    defer freeTestFields(allocator, user_fields);
    const shared_fields = try makeTestSharedFields(allocator);
    defer freeTestFields(allocator, shared_fields);

    var manager: PresenceManager = undefined;
    manager.init(testing.io, allocator, user_fields, shared_fields);
    defer manager.deinit();

    var valid = try makePresencePatch(allocator, &.{
        .{ .idx = 0, .value = .{ .float = 100.0 } },
    });
    defer valid.free(allocator);

    try manager.setUser(1, zeroDocId, 100, valid);
    manager.clearSharedPending(1);
    manager.clearUserPending(1);

    var invalid = try makePresencePatch(allocator, &.{
        .{ .idx = 99, .value = .{ .float = 1.0 } },
    });
    defer invalid.free(allocator);
    try testing.expectError(error.InvalidFieldIndex, manager.setUser(1, zeroDocId, 200, invalid));

    try manager.removeConnection(1, zeroDocId, 100);
    try testing.expect(manager.namespaces.get(1) == null);
}

test "PresenceManager - failed setUser keeps an existing connection registration" {
    const allocator = std.testing.allocator;
    const user_fields = try makeTestUserFields(allocator);
    defer freeTestFields(allocator, user_fields);
    const shared_fields = try makeTestSharedFields(allocator);
    defer freeTestFields(allocator, shared_fields);

    var manager: PresenceManager = undefined;
    manager.init(testing.io, allocator, user_fields, shared_fields);
    defer manager.deinit();

    var valid = try makePresencePatch(allocator, &.{
        .{ .idx = 0, .value = .{ .float = 100.0 } },
    });
    defer valid.free(allocator);
    var invalid = try makePresencePatch(allocator, &.{
        .{ .idx = 99, .value = .{ .float = 1.0 } },
    });
    defer invalid.free(allocator);

    try manager.setUser(1, zeroDocId, 100, valid);
    manager.clearSharedPending(1);
    manager.clearUserPending(1);

    try testing.expectError(error.InvalidFieldIndex, manager.setUser(1, zeroDocId, 100, invalid));

    try manager.removeConnection(1, zeroDocId, 100);
    try testing.expect(manager.namespaces.get(1) == null);
}

test "PresenceManager - shared state survives grace eviction while subscribers or writers remain and evicts after last leaves" {
    const allocator = std.testing.allocator;
    const user_fields = try makeTestUserFields(allocator);
    defer freeTestFields(allocator, user_fields);
    const shared_fields = try makeTestSharedFields(allocator);
    defer freeTestFields(allocator, shared_fields);

    var manager: PresenceManager = undefined;
    manager.init(testing.io, allocator, user_fields, shared_fields);
    defer manager.deinit();

    var user_patch = try makePresencePatch(allocator, &.{
        .{ .idx = 0, .value = .{ .float = 10.0 } },
    });
    defer user_patch.free(allocator);
    var slide_patch = try makePresencePatch(allocator, &.{
        .{ .idx = 0, .value = .{ .uint = 5 } },
    });
    defer slide_patch.free(allocator);
    var playing_patch = try makePresencePatch(allocator, &.{
        .{ .idx = 1, .value = .{ .bool = true } },
    });
    defer playing_patch.free(allocator);

    try manager.setUser(1, zeroDocId, 100, user_patch);
    _ = try manager.onSubscribeShared(1, 200, 0);
    try manager.setShared(1, slide_patch, 100);

    // User 100 hides presence while subscriber 200 and writer 100 remain connected.
    try manager.removeConnection(1, zeroDocId, 100);
    try manager.setShared(1, playing_patch, 100);
    try testing.expect(manager.namespaces.get(1).?.empty_at == null);
    manager.evictExpiredGracePeriods();

    const late_joiner = try manager.onSubscribeShared(1, 300, 0);
    try testing.expect(late_joiner.ns.shared != null);
    try testing.expectEqual(@as(i64, 5), late_joiner.ns.shared.?.values[0].?.scalar.integer);
    try testing.expectEqual(true, late_joiner.ns.shared.?.values[1].?.scalar.boolean);

    // Writer 100 and subscriber 200 leave; subscriber 300 still keeps shared state alive.
    try manager.removeAllForConnection(1, zeroDocId, 100);
    manager.onUnsubscribeShared(1, 200);
    try testing.expect(manager.namespaces.get(1).?.empty_at == null);

    // Last subscriber 300 leaves -> grace period arms and evicts after 5s.
    manager.onUnsubscribeShared(1, 300);
    const ns = manager.namespaces.getPtr(1) orelse return error.TestExpectedValue;
    try testing.expect(ns.empty_at != null);
    ns.empty_at.? -= 6_000;
    manager.evictExpiredGracePeriods();
    try testing.expect(manager.namespaces.get(1) == null);
}

test "PresenceManager - duplicate subscribe from same connection does not multiply fanout" {
    const allocator = std.testing.allocator;
    const user_fields = try makeTestUserFields(allocator);
    defer freeTestFields(allocator, user_fields);
    const shared_fields = try makeTestSharedFields(allocator);
    defer freeTestFields(allocator, shared_fields);

    var manager: PresenceManager = undefined;
    manager.init(testing.io, allocator, user_fields, shared_fields);
    defer manager.deinit();

    _ = try manager.onSubscribeUser(1, 100, 0);
    _ = try manager.onSubscribeUser(1, 100, 0);
    _ = try manager.onSubscribeShared(1, 100, 0);
    _ = try manager.onSubscribeShared(1, 100, 0);

    var patch = try makePresencePatch(allocator, &.{
        .{ .idx = 0, .value = .{ .float = 1.0 } },
    });
    defer patch.free(allocator);
    try manager.setUser(1, zeroDocId, 200, patch);

    var shared_patch = try makePresencePatch(allocator, &.{
        .{ .idx = 0, .value = .{ .uint = 1 } },
    });
    defer shared_patch.free(allocator);
    try manager.setShared(1, shared_patch, 200);

    const ns = manager.namespaces.getPtr(1) orelse return error.TestExpectedValue;
    try testing.expectEqual(@as(usize, 1), ns.user_subs.count());
    try testing.expectEqual(@as(usize, 1), ns.shared_subs.count());
    try testing.expectEqual(@as(u8, 0), ns.user_subs.values()[0].loop_id);
}

fn encodePendingUserBroadcast(allocator: std.mem.Allocator, manager: *PresenceManager, namespace_id: i64) !msgpack.Payload {
    const ns = manager.namespaces.getPtr(namespace_id) orelse return error.TestExpectedValue;
    const bytes = try wire_encode.encodePresenceBroadcast(allocator, ns);
    defer allocator.free(bytes);
    var reader: std.Io.Reader = .fixed(bytes);
    return msgpack.decode(allocator, &reader);
}

fn findUserEntry(entries: msgpack.Payload, user_id: typed_doc_id.DocId) ?msgpack.Payload {
    const id_bytes = typed_doc_id.toBytes(user_id);
    for (entries.arr) |entry| {
        if (entry != .arr or entry.arr.len < 1) continue;
        const id = entry.arr[0];
        if (id == .bin and std.mem.eql(u8, id.bin.value(), &id_bytes)) return entry;
    }
    return null;
}

test "PresenceManager: wire parity coalescing matrix" {
    const allocator = std.testing.allocator;
    const user_fields = try makeTestUserFields(allocator);
    defer freeTestFields(allocator, user_fields);
    const shared_fields = try makeTestSharedFields(allocator);
    defer freeTestFields(allocator, shared_fields);

    var manager: PresenceManager = undefined;
    manager.init(testing.io, allocator, user_fields, shared_fields);
    defer manager.deinit();

    // Empty {} join -> one join entry with empty data.
    {
        var patch = try makePresencePatch(allocator, &.{});
        defer patch.free(allocator);
        try manager.setUser(1, zeroDocId, 1, patch);
        try testing.expectEqual(@as(usize, 1), manager.pendingUpdateCount());

        const decoded = try encodePendingUserBroadcast(allocator, &manager, 1);
        defer decoded.free(allocator);
        try testing.expectEqual(@as(usize, 1), decoded.arr[1].arr.len);
        const entry = findUserEntry(decoded.arr[1], zeroDocId) orelse return error.TestExpectedValue;
        try testing.expectEqual(@as(usize, 4), entry.arr.len);
        try testing.expectEqual(@as(u64, @backingInt(PresenceEventTag.join)), entry.arr[1].uint);
        try testing.expectEqual(@as(usize, 0), entry.arr[2].arr.len);
    }

    // Join then clear in the same window -> join data carries field 0 as nil.
    {
        var set_patch = try makePresencePatch(allocator, &.{
            .{ .idx = 0, .value = .{ .float = 1.0 } },
        });
        defer set_patch.free(allocator);
        try manager.setUser(2, zeroDocId, 1, set_patch);

        var clear_patch = try makePresencePatch(allocator, &.{
            .{ .idx = 0, .value = .nil },
        });
        defer clear_patch.free(allocator);
        try manager.setUser(2, zeroDocId, 1, clear_patch);

        const decoded = try encodePendingUserBroadcast(allocator, &manager, 2);
        defer decoded.free(allocator);
        try testing.expectEqual(@as(usize, 1), decoded.arr[1].arr.len);
        const entry = findUserEntry(decoded.arr[1], zeroDocId) orelse return error.TestExpectedValue;
        try testing.expectEqual(@as(usize, 4), entry.arr.len);
        try testing.expectEqual(@as(u64, @backingInt(PresenceEventTag.join)), entry.arr[1].uint);
        try testing.expectEqual(@as(usize, 2), entry.arr[2].arr.len);
        try testing.expectEqual(@as(u64, 0), entry.arr[2].arr[0].uint);
        try testing.expect(entry.arr[2].arr[1] == .nil);
    }

    // Join then leave before any flush -> no pending entry and no namespace.
    {
        manager.clearUserPending(1);
        manager.clearUserPending(2);

        var patch = try makePresencePatch(allocator, &.{
            .{ .idx = 0, .value = .{ .float = 1.0 } },
        });
        defer patch.free(allocator);
        try manager.setUser(3, zeroDocId, 1, patch);
        try manager.removeConnection(3, zeroDocId, 1);
        try testing.expectEqual(@as(usize, 0), manager.pendingUpdateCount());
        try testing.expect(manager.namespaces.get(3) == null);
    }

    // Update then leave before flush -> exactly one leave entry.
    {
        _ = try manager.onSubscribeUser(4, 500, 0);
        var patch = try makePresencePatch(allocator, &.{
            .{ .idx = 0, .value = .{ .float = 1.0 } },
        });
        defer patch.free(allocator);
        try manager.setUser(4, zeroDocId, 1, patch);
        manager.clearSharedPending(4);
        manager.clearUserPending(4);
        try manager.setUser(4, zeroDocId, 1, patch);
        try manager.removeConnection(4, zeroDocId, 1);

        const ns = manager.namespaces.getPtr(4) orelse return error.TestExpectedValue;
        try testing.expectEqual(@as(usize, 1), ns.leaves.items.len);
        try testing.expectEqual(@as(usize, 0), ns.dirty_users.items.len);
        try testing.expectEqual(@as(usize, 1), manager.pendingUpdateCount());

        const decoded = try encodePendingUserBroadcast(allocator, &manager, 4);
        defer decoded.free(allocator);
        try testing.expectEqual(@as(usize, 1), decoded.arr[1].arr.len);
        const entry = findUserEntry(decoded.arr[1], zeroDocId) orelse return error.TestExpectedValue;
        try testing.expectEqual(@as(usize, 2), entry.arr.len);
        try testing.expectEqual(@as(u64, @backingInt(PresenceEventTag.leave)), entry.arr[1].uint);
    }

    // Leave then rejoin before flush -> one join with only the rejoin fields.
    {
        manager.clearUserPending(4);
        _ = try manager.onSubscribeUser(5, 500, 0);
        var patch1 = try makePresencePatch(allocator, &.{
            .{ .idx = 0, .value = .{ .float = 1.0 } },
        });
        defer patch1.free(allocator);
        try manager.setUser(5, zeroDocId, 1, patch1);
        manager.clearSharedPending(5);
        manager.clearUserPending(5);
        try manager.setUser(5, zeroDocId, 1, patch1);
        try manager.removeConnection(5, zeroDocId, 1);

        var patch2 = try makePresencePatch(allocator, &.{
            .{ .idx = 1, .value = .{ .float = 3.0 } },
        });
        defer patch2.free(allocator);
        try manager.setUser(5, zeroDocId, 1, patch2);

        const ns = manager.namespaces.getPtr(5) orelse return error.TestExpectedValue;
        try testing.expectEqual(@as(usize, 0), ns.leaves.items.len);
        try testing.expectEqual(@as(usize, 1), ns.dirty_users.items.len);
        try testing.expect(ns.users.get(zeroDocId).?.broadcast == .join);
        try testing.expect(ns.users.get(zeroDocId).?.joined_at > 0);
        try testing.expectEqual(@as(usize, 1), manager.pendingUpdateCount());

        const decoded = try encodePendingUserBroadcast(allocator, &manager, 5);
        defer decoded.free(allocator);
        try testing.expectEqual(@as(usize, 1), decoded.arr[1].arr.len);
        const entry = findUserEntry(decoded.arr[1], zeroDocId) orelse return error.TestExpectedValue;
        try testing.expectEqual(@as(usize, 4), entry.arr.len);
        try testing.expectEqual(@as(u64, @backingInt(PresenceEventTag.join)), entry.arr[1].uint);
        try testing.expectEqual(@as(usize, 2), entry.arr[2].arr.len);
        try testing.expectEqual(@as(u64, 1), entry.arr[2].arr[0].uint);
        try testing.expectEqual(@as(f64, 3.0), entry.arr[2].arr[1].float);
    }
}

fn assertManagerInvariants(manager: *const PresenceManager) !void {
    var pending_total: usize = 0;
    var ns_it = manager.namespaces.iterator();
    while (ns_it.next()) |ns_entry| {
        const ns = ns_entry.value_ptr;
        pending_total += ns.leaves.items.len + ns.dirty_users.items.len + @intFromBool(ns.shared_pending);

        var broadcast_count: usize = 0;
        var user_it = ns.users.iterator();
        while (user_it.next()) |user_entry| {
            const user = user_entry.value_ptr;
            if (user.broadcast == .none) {
                try testing.expectEqual(std.math.maxInt(u32), user.dirty_pos);
            } else {
                broadcast_count += 1;
                try testing.expect(user.dirty_pos < ns.dirty_users.items.len);
                try testing.expectEqual(user_entry.key_ptr.*, ns.dirty_users.items[user.dirty_pos]);
            }
            for (user.record.values, user.record.dirty) |value, is_dirty| {
                if (is_dirty) try testing.expect(value != null);
            }
        }
        try testing.expectEqual(broadcast_count, ns.dirty_users.items.len);

        for (ns.dirty_users.items, 0..) |user_id, idx| {
            const user = ns.users.getPtr(user_id) orelse return error.TestExpectedValue;
            try testing.expect(user.broadcast != .none);
            try testing.expectEqual(@as(u32, @intCast(idx)), user.dirty_pos);
        }
        for (ns.leaves.items, 0..) |user_id, idx| {
            try testing.expect(!ns.users.contains(user_id));
            for (ns.leaves.items[0..idx]) |previous| try testing.expect(previous != user_id);
        }
        if (!ns.shared_pending) {
            if (ns.shared) |rec| {
                for (rec.dirty) |is_dirty| try testing.expect(!is_dirty);
            }
        }
    }
    try testing.expectEqual(manager.pendingUpdateCount(), pending_total);
}

fn runInvariantFuzzPass(
    allocator: std.mem.Allocator,
    user_fields: []const schema_types.PresenceField,
    shared_fields: []const schema_types.PresenceField,
    pinned_watchers: bool,
) !void {
    // SAFETY: initialized immediately below via init().
    var manager: PresenceManager = undefined;
    manager.init(testing.io, allocator, user_fields, shared_fields);
    defer manager.deinit();

    // SAFETY: initialized immediately below via init().
    var memory_strategy: MemoryStrategy = undefined;
    try memory_strategy.init();
    defer memory_strategy.deinit();

    var send_queue = try SendQueueType.init(allocator);
    defer {
        for (0..4) |loop| {
            while (send_queue.popFrom(loop)) |entry| entry.deinit();
        }
        send_queue.deinit();
    }

    // SAFETY: initialized immediately below via init().
    var worker: PresenceWorker = undefined;
    try worker.init(allocator, &memory_strategy, &manager, &send_queue, .{}, null, null);
    defer worker.deinit();

    if (pinned_watchers) {
        for (1..5) |ns| {
            _ = try manager.onSubscribeUser(@intCast(ns), 9_000 + ns, 0);
        }
    }

    var prng = std.Random.DefaultPrng.init(0x5eed);
    const random = prng.random();

    for (0..20_000) |iteration| {
        const ns_id: i64 = @intCast(random.intRangeAtMost(u8, 1, 4));
        const user_id: typed_doc_id.DocId = @intCast(random.intRangeAtMost(u8, 1, 16));
        const conn_id: u64 = @intCast(random.intRangeAtMost(u8, 1, 64));
        const op = random.intRangeAtMost(u8, 0, 99);

        switch (op) {
            0...39 => {
                const invalid = random.intRangeAtMost(u8, 0, 9) == 0;
                const idx: usize = if (invalid) 99 else random.intRangeAtMost(u8, 0, 1);
                var patch = try makePresencePatch(allocator, &.{
                    .{ .idx = idx, .value = .{ .float = @floatFromInt(iteration % 7) } },
                });
                defer patch.free(allocator);
                if (invalid) {
                    try testing.expectError(error.InvalidFieldIndex, manager.setUser(ns_id, user_id, conn_id, patch));
                } else {
                    try manager.setUser(ns_id, user_id, conn_id, patch);
                }
            },
            40...54 => {
                const invalid = random.intRangeAtMost(u8, 0, 9) == 0;
                if (invalid) {
                    var patch = try makePresencePatch(allocator, &.{
                        .{ .idx = 99, .value = .{ .uint = 1 } },
                    });
                    defer patch.free(allocator);
                    try testing.expectError(error.InvalidFieldIndex, manager.setShared(ns_id, patch, conn_id));
                } else if (random.intRangeAtMost(u8, 0, 1) == 0) {
                    var patch = try makePresencePatch(allocator, &.{
                        .{ .idx = 0, .value = .{ .uint = iteration } },
                    });
                    defer patch.free(allocator);
                    try manager.setShared(ns_id, patch, conn_id);
                } else {
                    var patch = try makePresencePatch(allocator, &.{
                        .{ .idx = 1, .value = .{ .bool = iteration % 2 == 0 } },
                    });
                    defer patch.free(allocator);
                    try manager.setShared(ns_id, patch, conn_id);
                }
            },
            55...69 => try manager.removeConnection(ns_id, user_id, conn_id),
            70...74 => try manager.removeAllForConnection(ns_id, user_id, conn_id),
            75...81 => {
                _ = try manager.onSubscribeUser(ns_id, conn_id, @intCast(random.intRangeAtMost(u8, 0, 3)));
            },
            82...87 => {
                _ = try manager.onSubscribeShared(ns_id, conn_id, @intCast(random.intRangeAtMost(u8, 0, 3)));
            },
            88...91 => manager.onUnsubscribeUser(ns_id, conn_id),
            92...94 => manager.onUnsubscribeShared(ns_id, conn_id),
            95...98 => {
                worker.flush();
                for (0..4) |loop| {
                    while (send_queue.popFrom(loop)) |entry| entry.deinit();
                }
                try testing.expectEqual(@as(usize, 0), manager.pendingUpdateCount());
            },
            else => manager.evictExpiredGracePeriods(),
        }

        try assertManagerInvariants(&manager);

        if (iteration % 500 == 0) {
            var snapshot_it = manager.namespaces.iterator();
            while (snapshot_it.next()) |entry| {
                const user_bytes = try wire_encode.encodePresenceUserSnapshot(allocator, 1, entry.value_ptr);
                defer allocator.free(user_bytes);
                var user_reader: std.Io.Reader = .fixed(user_bytes);
                const user_decoded = try msgpack.decode(allocator, &user_reader);
                user_decoded.free(allocator);

                const shared_bytes = try wire_encode.encodePresenceSharedSnapshot(
                    allocator,
                    1,
                    if (entry.value_ptr.shared) |*rec| rec else null,
                );
                defer allocator.free(shared_bytes);
                var shared_reader: std.Io.Reader = .fixed(shared_bytes);
                const shared_decoded = try msgpack.decode(allocator, &shared_reader);
                shared_decoded.free(allocator);
            }
        }
    }

    worker.flush();
    for (0..4) |loop| {
        while (send_queue.popFrom(loop)) |entry| entry.deinit();
    }
    try testing.expectEqual(@as(usize, 0), manager.pendingUpdateCount());
}

test "PresenceManager: invariant fuzz across churn, eviction and flush" {
    // A local leak-checked allocator keeps the fuzz churn from perturbing the
    // process-global test allocator used by later timing-sensitive tests.
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer {
        const leaked = gpa.deinit();
        if (leaked == .leak) @panic("leak in presence invariant fuzz");
    }
    const allocator = gpa.allocator();

    const user_fields = try makeTestUserFields(allocator);
    defer freeTestFields(allocator, user_fields);
    const shared_fields = try makeTestSharedFields(allocator);
    defer freeTestFields(allocator, shared_fields);

    // Pass 1 pins watchers in every namespace; pass 2 lets free churn remove them.
    try runInvariantFuzzPass(allocator, user_fields, shared_fields, true);
    try runInvariantFuzzPass(allocator, user_fields, shared_fields, false);
}
