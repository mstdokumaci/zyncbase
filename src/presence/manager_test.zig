const std = @import("std");

const msgpack = @import("../msgpack_utils.zig");
const typed_doc_id = @import("../typed/doc_id.zig");
const th = @import("test_helpers.zig");
const PresenceManager = @import("manager.zig").PresenceManager;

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
    try testing.expectEqual(@as(usize, 1), manager.pending_user_updates.items.len);
    try testing.expectEqual(@as(i64, 1), manager.pending_user_updates.items[0].namespace_id);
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

    var snapshot = try manager.onSubscribeUser(1, 100, 0);
    defer snapshot.deinit(allocator);
    try testing.expectEqual(@as(usize, 1), snapshot.users.items.len);
    const value = snapshot.users.items[0].data.values[0];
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
    try testing.expectEqual(@as(usize, 1), manager.pending_shared_updates.items.len);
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

    try testing.expectEqual(@as(usize, 1), manager.pending_user_updates.items.len);
    try testing.expectEqual(@as(usize, 4), manager.pending_user_updates.items[0].patch.arr.len);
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

    const merged_patch = manager.pending_user_updates.items[0].patch;
    try testing.expectEqual(@as(usize, 2), merged_patch.arr.len);
    try testing.expectEqual(@as(u64, 0), merged_patch.arr[0].uint);
    try testing.expectEqual(@as(f64, 2.0), merged_patch.arr[1].float);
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

    try testing.expectEqual(@as(usize, 1), manager.pending_shared_updates.items.len);
    try testing.expectEqual(@as(usize, 4), manager.pending_shared_updates.items[0].patch.arr.len);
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
    try testing.expectEqual(@as(usize, 1), manager.pending_user_updates.items.len);

    try manager.removeConnection(1, zeroDocId, 1);

    // Unflushed join canceled; no shared state so namespace entry is freed immediately.
    try testing.expectEqual(@as(usize, 0), manager.pending_user_updates.items.len);
    try testing.expect(manager.namespaces.get(1) == null);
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
    try testing.expectEqual(@as(usize, 0), manager.pending_user_updates.items.len);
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

    var snapshot = try manager.onSubscribeUser(1, 100, 0);
    defer snapshot.deinit(allocator);

    try testing.expectEqual(@as(usize, 1), snapshot.users.items.len);
    try testing.expectEqual(zeroDocId, snapshot.users.items[0].user_id);

    const ns = manager.namespaces.getPtr(1) orelse return error.TestExpectedValue;
    const subs = ns.user_subs.values();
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

    var shared = try manager.onSubscribeShared(1, 200, 0);
    try testing.expect(shared != null);
    if (shared) |*rec| {
        defer rec.deinit(allocator);
        try testing.expect(rec.values[0] != null);
    }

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

    const shared = try manager.onSubscribeShared(1, 200, 0);
    try testing.expect(shared == null);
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

    var s1 = try manager.onSubscribeUser(1, 100, 0);
    defer s1.deinit(allocator);
    var s2 = try manager.onSubscribeUser(1, 200, 0);
    defer s2.deinit(allocator);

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

    var snapshot = try manager.onSubscribeUser(1, 300, 0);
    defer snapshot.deinit(allocator);
    try testing.expectEqual(@as(usize, 2), snapshot.users.items.len);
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

test "PresenceManager - is_new_user flag set correctly" {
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
    try testing.expect(manager.pending_user_updates.items[0].is_new_user);

    var patch2 = try makePresencePatch(allocator, &.{
        .{ .idx = 0, .value = .{ .float = 200.0 } },
    });
    defer patch2.free(allocator);
    try manager.setUser(1, zeroDocId, 1, patch2);
    try testing.expectEqual(@as(usize, 1), manager.pending_user_updates.items.len);
    try testing.expect(manager.pending_user_updates.items[0].is_new_user);

    try manager.removeConnection(1, zeroDocId, 1);
    try testing.expectEqual(@as(usize, 0), manager.pending_user_updates.items.len);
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

    var snapshot = try manager.onSubscribeUser(1, 100, 0);
    defer snapshot.deinit(allocator);

    try testing.expectEqual(@as(usize, 1), snapshot.users.items.len);
    try testing.expect(snapshot.users.items[0].joined_at > 0);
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
    try manager.setUser(1, zeroDocId, 1, patch);
    try flushPending(&manager, allocator);

    try manager.removeConnection(1, zeroDocId, 1);
    try testing.expectEqual(@as(usize, 1), manager.pending_user_updates.items.len);
    try testing.expect(manager.pending_user_updates.items[0].is_leave);
    try testing.expect(manager.pending_user_updates.items[0].patch == .nil);

    var user_batches = std.ArrayList(PresenceManager.UserUpdateBatch).empty;
    defer {
        for (user_batches.items) |*batch| {
            for (batch.updates.items) |*u| u.patch.free(allocator);
            batch.updates.deinit(allocator);
            batch.subscribers.deinit(allocator);
        }
        user_batches.deinit(allocator);
    }
    var shared_batches = std.ArrayList(PresenceManager.SharedUpdateBatch).empty;
    defer shared_batches.deinit(allocator);

    try manager.drainPendingBatches(&user_batches, &shared_batches);
    try testing.expectEqual(@as(usize, 1), user_batches.items.len);
    try testing.expectEqual(@as(usize, 1), user_batches.items[0].updates.items.len);
    try testing.expect(user_batches.items[0].updates.items[0].is_leave);
}

test "PresenceManager - leave event with leftover transferred item is preserved" {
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
    try flushPending(&manager, allocator);

    var patch2 = try makePresencePatch(allocator, &.{
        .{ .idx = 0, .value = .{ .float = 42.0 } },
    });
    defer patch2.free(allocator);
    try manager.setUser(1, zeroDocId, 1, patch2);

    if (manager.pending_user_updates.items[0].patch != .nil) manager.pending_user_updates.items[0].patch.free(allocator);
    manager.pending_user_updates.items[0].patch = .nil;

    try manager.removeConnection(1, zeroDocId, 1);
    try testing.expectEqual(@as(usize, 1), manager.pending_user_updates.items.len);
    try testing.expect(manager.pending_user_updates.items[0].is_leave);
}

test "PresenceManager - setUser after removeConnection coalesce resets is_leave" {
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
    try flushPending(&manager, allocator);

    var patch2 = try makePresencePatch(allocator, &.{
        .{ .idx = 0, .value = .{ .float = 42.0 } },
    });
    defer patch2.free(allocator);
    try manager.setUser(1, zeroDocId, 1, patch2);

    try manager.removeConnection(1, zeroDocId, 1);
    try testing.expect(manager.pending_user_updates.items[0].is_leave);

    var patch3 = try makePresencePatch(allocator, &.{
        .{ .idx = 1, .value = .{ .float = 99.0 } },
    });
    defer patch3.free(allocator);
    try manager.setUser(1, zeroDocId, 1, patch3);

    try testing.expectEqual(@as(usize, 1), manager.pending_user_updates.items.len);
    try testing.expect(!manager.pending_user_updates.items[0].is_leave);
    try testing.expect(manager.pending_user_updates.items[0].is_new_user);
    try testing.expect(manager.pending_user_updates.items[0].patch != .nil);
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
    try flushPending(&manager, allocator);

    try manager.removeConnection(1, zeroDocId, 100);
    try testing.expect(manager.namespaces.get(1) != null);
    for (manager.pending_user_updates.items) |update| {
        try testing.expect(!update.is_leave);
    }

    try manager.removeConnection(1, zeroDocId, 200);
    try testing.expect(manager.namespaces.get(1) == null);
    try testing.expectEqual(@as(usize, 1), manager.pending_user_updates.items.len);
    try testing.expect(manager.pending_user_updates.items[0].is_leave);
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
    try flushPending(&manager, allocator);

    try manager.removeAllForConnection(1, zeroDocId, 100);
    try testing.expect(manager.namespaces.get(1) != null);

    try manager.removeAllForConnection(1, zeroDocId, 200);
    try testing.expect(manager.namespaces.get(1) == null);
    try testing.expectEqual(@as(usize, 1), manager.pending_user_updates.items.len);
    try testing.expect(manager.pending_user_updates.items[0].is_leave);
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
    try flushPending(&manager, allocator);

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
    try flushPending(&manager, allocator);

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
    var initial_shared = try manager.onSubscribeShared(1, 200, 0);
    defer if (initial_shared) |*r| r.deinit(allocator);
    try manager.setShared(1, slide_patch, 100);

    // User 100 hides presence while subscriber 200 and writer 100 remain connected.
    try manager.removeConnection(1, zeroDocId, 100);
    try manager.setShared(1, playing_patch, 100);
    try testing.expect(manager.namespaces.get(1).?.empty_at == null);
    manager.evictExpiredGracePeriods();

    var late_joiner = try manager.onSubscribeShared(1, 300, 0);
    defer if (late_joiner) |*r| r.deinit(allocator);
    try testing.expect(late_joiner != null);
    try testing.expectEqual(@as(i64, 5), late_joiner.?.values[0].?.scalar.integer);
    try testing.expectEqual(true, late_joiner.?.values[1].?.scalar.boolean);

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

    var s1 = try manager.onSubscribeUser(1, 100, 0);
    defer s1.deinit(allocator);
    var s2 = try manager.onSubscribeUser(1, 100, 0);
    defer s2.deinit(allocator);

    var sh1 = try manager.onSubscribeShared(1, 100, 0);
    defer if (sh1) |*r| r.deinit(allocator);
    var sh2 = try manager.onSubscribeShared(1, 100, 0);
    defer if (sh2) |*r| r.deinit(allocator);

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

    var user_batches = std.ArrayList(PresenceManager.UserUpdateBatch).empty;
    defer {
        for (user_batches.items) |*batch| {
            for (batch.updates.items) |*u| u.patch.free(allocator);
            batch.updates.deinit(allocator);
            batch.subscribers.deinit(allocator);
        }
        user_batches.deinit(allocator);
    }
    var shared_batches = std.ArrayList(PresenceManager.SharedUpdateBatch).empty;
    defer {
        for (shared_batches.items) |*batch| {
            for (batch.updates.items) |*u| u.patch.free(allocator);
            batch.updates.deinit(allocator);
            batch.subscribers.deinit(allocator);
        }
        shared_batches.deinit(allocator);
    }

    try manager.drainPendingBatches(&user_batches, &shared_batches);
    try testing.expectEqual(@as(usize, 1), user_batches.items[0].subscribers.items.len);
    try testing.expectEqual(@as(usize, 1), shared_batches.items[0].subscribers.items.len);
}

fn flushPending(manager: *PresenceManager, allocator: std.mem.Allocator) !void {
    var user_batches = std.ArrayList(PresenceManager.UserUpdateBatch).empty;
    defer {
        for (user_batches.items) |*batch| {
            for (batch.updates.items) |*update| update.patch.free(allocator);
            batch.updates.deinit(allocator);
            batch.subscribers.deinit(allocator);
        }
        user_batches.deinit(allocator);
    }
    var shared_batches = std.ArrayList(PresenceManager.SharedUpdateBatch).empty;
    defer {
        for (shared_batches.items) |*batch| {
            for (batch.updates.items) |*update| update.patch.free(allocator);
            batch.updates.deinit(allocator);
            batch.subscribers.deinit(allocator);
        }
        shared_batches.deinit(allocator);
    }
    try manager.drainPendingBatches(&user_batches, &shared_batches);
}
