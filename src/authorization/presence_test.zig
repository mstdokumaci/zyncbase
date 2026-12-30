const std = @import("std");

const msgpack = @import("msgpack");

const schema_types = @import("../schema/types.zig");
const typed_doc_id = @import("../typed/doc_id.zig");
const authorization_presence = @import("presence.zig");
const auth_helpers = @import("test_helpers.zig");

const testing = std.testing;

test "authorizePresenceWrite enforces presenceWrite condition" {
    const allocator = std.heap.smp_allocator;
    const json =
        \\{"namespaces":[{"pattern":"room:{room_id}","storeFilter":true,"presenceRead":true,"presenceWrite":true}],"store":[]}
    ;
    var config = try auth_helpers.initTestConfig(allocator, json);
    defer config.deinit();

    const user_id = try typed_doc_id.generateUuidV7(std.testing.io);
    const presence_fields = [_]schema_types.PresenceField{
        .{ .name = "cursor_x", .declared_type = .real },
    };
    var patch = try makePatch(allocator, 0, .{ .float = 42.0 });
    defer patch.free(allocator);

    try authorization_presence.authorizePresenceWrite(allocator, &config, "room:lobby", user_id, "external-1", null, &presence_fields, &patch, false, null);
    try testing.expectError(error.NamespaceUnauthorized, authorization_presence.authorizePresenceWrite(allocator, &config, "unknown:xyz", user_id, "external-1", null, &presence_fields, &patch, false, null));
}

test "authorizePresenceWrite denies when presenceWrite is false" {
    const allocator = std.heap.smp_allocator;
    const json =
        \\{"namespaces":[{"pattern":"readonly:{id}","storeFilter":true,"presenceRead":true,"presenceWrite":false}],"store":[]}
    ;
    var config = try auth_helpers.initTestConfig(allocator, json);
    defer config.deinit();

    const user_id = try typed_doc_id.generateUuidV7(std.testing.io);
    const presence_fields = [_]schema_types.PresenceField{
        .{ .name = "status", .declared_type = .text },
    };
    var patch = try makePatch(allocator, 0, try msgpack.Payload.strToPayload("online", allocator));
    defer patch.free(allocator);

    try testing.expectError(error.NamespaceUnauthorized, authorization_presence.authorizePresenceWrite(allocator, &config, "readonly:ns", user_id, "external-1", null, &presence_fields, &patch, false, null));
}

test "authorizePresenceSharedWrite enforces presenceSharedWrite condition" {
    const allocator = std.heap.smp_allocator;
    const json =
        \\{"namespaces":[{"pattern":"room:{room_id}","storeFilter":true,"presenceRead":true,"presenceWrite":true,"presenceSharedWrite":false}],"store":[]}
    ;
    var config = try auth_helpers.initTestConfig(allocator, json);
    defer config.deinit();

    const user_id = try typed_doc_id.generateUuidV7(std.testing.io);
    const presence_fields = [_]schema_types.PresenceField{
        .{ .name = "slide", .declared_type = .integer },
    };
    var patch = try makePatch(allocator, 0, .{ .uint = 5 });
    defer patch.free(allocator);

    try testing.expectError(error.NamespaceUnauthorized, authorization_presence.authorizePresenceWrite(allocator, &config, "room:lobby", user_id, "external-1", null, &presence_fields, &patch, true, null));
    try authorization_presence.authorizePresenceWrite(allocator, &config, "room:lobby", user_id, "external-1", null, &presence_fields, &patch, false, null);
}

test "authorizePresenceSharedWrite falls back to presenceWrite when not specified" {
    const allocator = std.heap.smp_allocator;
    const json =
        \\{"namespaces":[{"pattern":"room:{room_id}","storeFilter":true,"presenceRead":true,"presenceWrite":false}],"store":[]}
    ;
    var config = try auth_helpers.initTestConfig(allocator, json);
    defer config.deinit();

    const user_id = try typed_doc_id.generateUuidV7(std.testing.io);
    const presence_fields = [_]schema_types.PresenceField{
        .{ .name = "slide", .declared_type = .integer },
    };
    var patch = try makePatch(allocator, 0, .{ .uint = 5 });
    defer patch.free(allocator);

    try testing.expectError(error.NamespaceUnauthorized, authorization_presence.authorizePresenceWrite(allocator, &config, "room:lobby", user_id, "external-1", null, &presence_fields, &patch, true, null));
}

fn makePatch(allocator: std.mem.Allocator, field_index: usize, value: msgpack.Payload) !msgpack.Payload {
    errdefer value.free(allocator);
    const flat = try allocator.alloc(msgpack.Payload, 2);
    errdefer allocator.free(flat);
    flat[0] = msgpack.Payload.uintToPayload(field_index);
    flat[1] = value;
    return .{ .arr = flat };
}
