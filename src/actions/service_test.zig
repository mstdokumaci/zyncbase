const std = @import("std");

const helpers = @import("../app_test_helpers.zig");
const authorization_parse = @import("../authorization/parse.zig");
const authorization_test_helpers = @import("../authorization/test_helpers.zig");
const authorization_types = @import("../authorization/types.zig");
const msgpack = @import("../msgpack_utils.zig");
const schema_parse = @import("../schema/parse.zig");
const schema_types = @import("../schema/types.zig");
const thread_budget = @import("../thread_budget.zig");
const typed_doc_id = @import("../typed/doc_id.zig");
const typed = @import("../typed/types.zig");
const service_mod = @import("service.zig");
const RequestContext = @import("../connection/request_context.zig").RequestContext;
const Connection = @import("../connection/state.zig").Connection;
const WebSocket = @import("../uwebsockets_wrapper.zig").WebSocket;
const MessageType = @import("../wire/message_type.zig").MessageType;

const testing = std.testing;
const AppTestContext = helpers.AppTestContext;
const ActionsService = service_mod.ActionsService;
const RegistryKey = service_mod.RegistryKey;

/// Actions sends are queued on the owning reactor; the drain is what puts them
/// on the wire.
fn drain(app: *AppTestContext) void {
    const send_queue = if (app.test_context.send_queue) |*sq| sq else @panic("test context has no send queue");
    app.connection_manager.drainSendQueue(send_queue, 0);
}

fn flushAndDrain(app: *AppTestContext) void {
    app.actions_service.flushOutbox();
    drain(app);
}

fn connectionContext(conn: anytype) RequestContext {
    return .{
        .conn_id = conn.id,
        .loop_id = 0,
        .user_doc_id = conn.user_doc_id,
        .external_user_id = conn.getExternalUserId() orelse "",
        .session_claims = conn.getSessionClaimsPtr(),
        .store_namespace = conn.getStoreNamespace(),
        .store_namespace_id = conn.namespace_id,
        .presence_namespace = conn.getPresenceNamespace(),
        .presence_namespace_id = conn.presence_namespace_id,
    };
}

/// Mock connections carry a user subject; registration needs a service session.
fn workerContext(conn: anytype) RequestContext {
    var ctx = connectionContext(conn);
    ctx.external_user_id = "service:worker";
    return ctx;
}

const schema_json =
    \\{"version":"1.0.0","store":{},"actions":{
    \\  "checkout":{
    \\    "params":{"cart_id":{"type":"string"},"qty":{"type":"integer","minimum":0}},
    \\    "required":["cart_id"],
    \\    "returns":{"order_id":{"type":"string"}}
    \\  },
    \\  "ping":{"params":{"seq":{"type":"integer"}},"returns":null,"scope":"presence"}
    \\}}
;

const auth_json =
    \\{"namespaces":[{"pattern":"public","storeFilter":true,"presenceRead":true,"presenceWrite":true}],
    \\ "store":[],
    \\ "actions":[
    \\   {"action":"checkout","invoke":true},
    \\   {"action":"ping","invoke":true}
    \\ ]}
;

/// `auth_json` uses `$session.role`, so map the claim the way a real config would.
fn loadAuth(allocator: std.mem.Allocator, schema: *const schema_types.Schema) !authorization_types.AuthConfig {
    var claims: authorization_parse.ClaimsMapping = .{};
    defer claims.deinit(allocator);
    try claims.put(allocator, "role", "role");
    return authorization_parse.initFromJson(allocator, auth_json, schema, .{ .claims = &claims });
}

const Pair = struct { index: usize, value: msgpack.Payload };

fn makePairs(allocator: std.mem.Allocator, pairs: []const Pair) !msgpack.Payload {
    const flat = try allocator.alloc(msgpack.Payload, pairs.len * 2);
    errdefer allocator.free(flat);
    for (pairs, 0..) |p, i| {
        flat[i * 2] = msgpack.Payload.uintToPayload(p.index);
        flat[i * 2 + 1] = p.value;
    }
    return .{ .arr = flat };
}

fn makeClaims(allocator: std.mem.Allocator, role: []const u8) !std.StringHashMapUnmanaged(typed.Value) {
    var claims = std.StringHashMapUnmanaged(typed.Value){};
    try claims.put(allocator, "role", .{ .scalar = .{ .text = role } });
    return claims;
}

fn workerCtx(conn_id: u64, user_id: typed_doc_id.DocId, claims: ?*const std.StringHashMapUnmanaged(typed.Value)) RequestContext {
    return .{
        .conn_id = conn_id,
        .loop_id = 0,
        .user_doc_id = user_id,
        .external_user_id = "service:worker",
        .session_claims = claims,
        .store_namespace = "public",
        .store_namespace_id = 1,
        .presence_namespace = "public",
        .presence_namespace_id = 2,
    };
}

fn callerCtx(conn_id: u64, user_id: typed_doc_id.DocId) RequestContext {
    return .{
        .conn_id = conn_id,
        .loop_id = 0,
        .user_doc_id = user_id,
        .external_user_id = "caller",
        .store_namespace = "public",
        .store_namespace_id = 1,
    };
}

test "actions service: pickWorker round-robins across registered workers" {
    const allocator = std.testing.allocator;

    var schema = try schema_parse.initFromJson(allocator, schema_json);
    defer schema.deinit();
    var config = try loadAuth(allocator, &schema);
    defer config.deinit();

    var service = ActionsService.init(allocator, std.testing.io, &schema, &config);
    defer service.deinit();

    const user_id = try typed_doc_id.generateUuidV7(std.testing.io);
    var claims = try makeClaims(allocator, "worker");
    defer claims.deinit(allocator);

    try service.register(workerCtx(10, user_id, &claims), &.{0}, null);
    try service.register(workerCtx(11, user_id, &claims), &.{0}, null);

    const key = RegistryKey{ .scope = .store, .namespace_id = 1, .action_id = 0 };
    try testing.expectEqual(@as(?u64, 10), service.pickWorker(key));
    try testing.expectEqual(@as(?u64, 11), service.pickWorker(key));
    try testing.expectEqual(@as(?u64, 10), service.pickWorker(key));

    // Unregistering a worker removes it from the rotation.
    service.unregister(10, null);
    try testing.expectEqual(@as(usize, 1), if (service.registry.getPtr(key)) |bucket| bucket.workers.items.len else 0);
    try testing.expectEqual(@as(?u64, 11), service.pickWorker(key));
    try testing.expectEqual(@as(?u64, 11), service.pickWorker(key));
}

test "actions service: round-robin registration and sync pending bookkeeping" {
    const allocator = std.testing.allocator;

    var schema = try schema_parse.initFromJson(allocator, schema_json);
    defer schema.deinit();
    var config = try loadAuth(allocator, &schema);
    defer config.deinit();

    var service = ActionsService.init(allocator, std.testing.io, &schema, &config);
    defer service.deinit();

    const user_id = try typed_doc_id.generateUuidV7(std.testing.io);

    var claims = try makeClaims(allocator, "worker");
    defer claims.deinit(allocator);

    try service.register(workerCtx(10, user_id, &claims), &.{0}, null);
    try service.register(workerCtx(11, user_id, &claims), &.{0}, null);

    const key = RegistryKey{ .scope = .store, .namespace_id = 1, .action_id = 0 };
    try testing.expectEqual(@as(usize, 2), if (service.registry.getPtr(key)) |bucket| bucket.workers.items.len else 0);

    const caller = callerCtx(20, user_id);
    var params = try makePairs(allocator, &.{
        .{ .index = 0, .value = try msgpack.Payload.strToPayload("cart-1", allocator) },
    });
    defer params.free(allocator);

    try testing.expectEqual(service_mod.CallOutcome.pending, try service.call(caller, 7, 0, &params, null));
    try testing.expectEqual(@as(usize, 1), service.tables[0].counts.get(20) orelse 0);

    // Foreign worker reply is discarded.
    service.onWorkerReply(11, 1, true, &params, "");
    try testing.expectEqual(@as(usize, 1), service.tables[0].counts.get(20) orelse 0);

    // Owning worker reply with a valid returns payload settles the call.
    var returns = try makePairs(allocator, &.{
        .{ .index = 0, .value = try msgpack.Payload.strToPayload("order-1", allocator) },
    });
    defer returns.free(allocator);
    service.onWorkerReply(10, 1, true, &returns, "");
    try testing.expectEqual(@as(usize, 0), service.tables[0].counts.get(20) orelse 0);

    // Expired deadlines are swept.
    try testing.expectEqual(service_mod.CallOutcome.pending, try service.call(caller, 8, 0, &params, null));
    try testing.expectEqual(@as(usize, 1), service.tables[0].counts.get(20) orelse 0);
    service.sweepDeadlinesAt(0, std.math.maxInt(i96));
    try testing.expectEqual(@as(usize, 0), service.tables[0].counts.get(20) orelse 0);

    // Worker disconnect removes registrations and fails its in-flight calls.
    try testing.expectEqual(service_mod.CallOutcome.pending, try service.call(caller, 9, 0, &params, null));
    service.removeAllForConnection(10);
    try testing.expectEqual(@as(usize, 1), if (service.registry.getPtr(key)) |bucket| bucket.workers.items.len else 0);
    try testing.expectEqual(@as(usize, 0), service.tables[0].counts.get(20) orelse 0);
}

test "actions service: rate-limited sync calls are not forwarded" {
    const allocator = std.heap.smp_allocator;
    var app: AppTestContext = undefined;
    try app.initWithSchemaJSON(allocator, "actions-pending-limit", schema_json);
    defer app.deinit();

    const worker = try app.setupMockConnection();
    defer worker.deinit();
    const caller = try app.setupMockConnection();
    defer caller.deinit();

    var capture: [1]u8 = undefined;
    var recorder = helpers.SendRecorder.init(&capture);
    worker.conn.ws.test_send_observer = helpers.sendRecorderObserver;
    worker.conn.ws.test_send_observer_ctx = &recorder;
    recorder.reset();

    try app.actions_service.register(workerContext(worker.conn), &.{0}, null);
    var params = try makePairs(allocator, &.{
        .{ .index = 0, .value = try msgpack.Payload.strToPayload("cart-1", allocator) },
    });
    defer params.free(allocator);

    var accepted: usize = 0;
    while (true) {
        _ = app.actions_service.call(connectionContext(caller.conn), accepted + 1, 0, &params, null) catch |err| {
            if (err != error.RateLimited) return err;
            break;
        };
        accepted += 1;
        drain(&app); // one frame per call keeps the count equal to the forwards
    }

    try testing.expect(accepted > 0);
    try testing.expectEqual(accepted, app.actions_service.tables[0].counts.get(caller.conn.id) orelse 0);
    try testing.expectEqual(@as(u64, @intCast(accepted)), recorder.send_count.load(.monotonic));
}

test "actions service: late worker reply times out instead of succeeding" {
    const allocator = std.heap.smp_allocator;
    var app: AppTestContext = undefined;
    try app.initWithSchemaJSON(allocator, "actions-late-reply", schema_json);
    defer app.deinit();

    const worker = try app.setupMockConnection();
    defer worker.deinit();
    const caller = try app.setupMockConnection();
    defer caller.deinit();

    var capture: [512]u8 = undefined;
    var recorder = helpers.SendRecorder.init(&capture);
    caller.conn.ws.test_send_observer = helpers.sendRecorderObserver;
    caller.conn.ws.test_send_observer_ctx = &recorder;
    recorder.reset();

    try app.actions_service.register(workerContext(worker.conn), &.{0}, null);
    var params = try makePairs(allocator, &.{
        .{ .index = 0, .value = try msgpack.Payload.strToPayload("cart-1", allocator) },
    });
    defer params.free(allocator);

    try testing.expectEqual(service_mod.CallOutcome.pending, try app.actions_service.call(connectionContext(caller.conn), 7, 0, &params, null));
    var pending_it = app.actions_service.tables[0].map.iterator();
    const pending_entry = pending_it.next() orelse return error.TestExpectedValue;
    pending_entry.value_ptr.deadline_ns = std.math.minInt(i96);

    app.actions_service.onWorkerReply(worker.conn.id, pending_entry.key_ptr.*, true, &params, "");
    drain(&app);

    try testing.expectEqual(@as(usize, 0), app.actions_service.tables[0].counts.get(caller.conn.id) orelse 0);
    const response = try helpers.parseResponse(allocator, recorder.bytes());
    defer if (response.code) |code| allocator.free(code);
    try testing.expectEqual(MessageType.@"error", response.resp_type);
    try testing.expectEqualStrings("ACTION_TIMEOUT", response.code.?);
}

test "actions service: validates params and requires ready bound scope" {
    const allocator = std.testing.allocator;

    var schema = try schema_parse.initFromJson(allocator, schema_json);
    defer schema.deinit();
    var config = try loadAuth(allocator, &schema);
    defer config.deinit();

    var service = ActionsService.init(allocator, std.testing.io, &schema, &config);
    defer service.deinit();

    const user_id = try typed_doc_id.generateUuidV7(std.testing.io);
    const caller = callerCtx(20, user_id);

    // No worker registered → fail fast.
    var params = try makePairs(allocator, &.{
        .{ .index = 0, .value = try msgpack.Payload.strToPayload("cart-1", allocator) },
    });
    defer params.free(allocator);
    try testing.expectError(error.NoActionWorker, service.call(caller, 1, 0, &params, null));

    var claims = try makeClaims(allocator, "worker");
    defer claims.deinit(allocator);
    try service.register(workerCtx(10, user_id, &claims), &.{0}, null);

    // Required param missing.
    var empty = try makePairs(allocator, &.{});
    defer empty.free(allocator);
    try testing.expectError(error.SchemaValidationFailed, service.call(caller, 1, 0, &empty, null));

    // Type mismatch.
    var bad_type = try makePairs(allocator, &.{
        .{ .index = 0, .value = try msgpack.Payload.strToPayload("cart-1", allocator) },
        .{ .index = 1, .value = try msgpack.Payload.strToPayload("nope", allocator) },
    });
    defer bad_type.free(allocator);
    try testing.expectError(error.TypeMismatch, service.call(caller, 1, 0, &bad_type, null));

    // Constraint violation.
    var bad_range = try makePairs(allocator, &.{
        .{ .index = 0, .value = try msgpack.Payload.strToPayload("cart-1", allocator) },
        .{ .index = 1, .value = .{ .int = -1 } },
    });
    defer bad_range.free(allocator);
    try testing.expectError(error.RangeViolation, service.call(caller, 1, 0, &bad_range, null));

    // Out-of-range field index.
    var bad_index = try makePairs(allocator, &.{
        .{ .index = 9, .value = try msgpack.Payload.strToPayload("x", allocator) },
    });
    defer bad_index.free(allocator);
    try testing.expectError(error.SchemaValidationFailed, service.call(caller, 1, 0, &bad_index, null));

    // Unknown action id.
    try testing.expectError(error.UnknownAction, service.call(caller, 1, 99, &params, null));

    // Bound scope not ready.
    var offline = caller;
    offline.store_namespace = null;
    try testing.expectError(error.SessionNotReady, service.call(offline, 1, 0, &params, null));
}

test "actions service: register requires a service session and ready scope" {
    const allocator = std.testing.allocator;

    var schema = try schema_parse.initFromJson(allocator, schema_json);
    defer schema.deinit();
    var config = try loadAuth(allocator, &schema);
    defer config.deinit();

    var service = ActionsService.init(allocator, std.testing.io, &schema, &config);
    defer service.deinit();

    const user_id = try typed_doc_id.generateUuidV7(std.testing.io);

    // User sessions cannot register, exact or pattern; no session is not ready.
    var user = workerCtx(10, user_id, null);
    user.external_user_id = "user-1";
    try testing.expectError(error.PermissionDenied, service.register(user, &.{0}, null));
    try testing.expectError(error.PermissionDenied, service.register(user, &.{0}, "room:*"));
    var anonymous = workerCtx(10, user_id, null);
    anonymous.external_user_id = null;
    try testing.expectError(error.SessionNotReady, service.register(anonymous, &.{0}, null));
    try testing.expectEqual(@as(usize, 0), service.registry.count());
    try testing.expectEqual(@as(usize, 0), service.pattern_registry.count());

    // Presence-scoped action requires the presence scope.
    var no_presence = workerCtx(10, user_id, null);
    no_presence.presence_namespace = null;
    try testing.expectError(error.SessionNotReady, service.register(no_presence, &.{1}, null));

    // Unknown action id.
    try testing.expectError(error.UnknownAction, service.register(workerCtx(10, user_id, null), &.{42}, null));

    // A service session needs no claims.
    try service.register(workerCtx(10, user_id, null), &.{0}, null);
}

test "actions service: namespace change drops registrations and pending calls" {
    const allocator = std.testing.allocator;

    var schema = try schema_parse.initFromJson(allocator, schema_json);
    defer schema.deinit();
    var config = try loadAuth(allocator, &schema);
    defer config.deinit();

    var service = ActionsService.init(allocator, std.testing.io, &schema, &config);
    defer service.deinit();

    const user_id = try typed_doc_id.generateUuidV7(std.testing.io);
    var claims = try makeClaims(allocator, "worker");
    defer claims.deinit(allocator);

    const worker = workerCtx(10, user_id, &claims);
    try service.register(worker, &.{0}, null);

    const caller = callerCtx(20, user_id);
    var params = try makePairs(allocator, &.{
        .{ .index = 0, .value = try msgpack.Payload.strToPayload("cart-1", allocator) },
    });
    defer params.free(allocator);

    const key = RegistryKey{ .scope = .store, .namespace_id = 1, .action_id = 0 };

    // Namespace change on the caller's bound scope drops registrations and pending calls.
    try testing.expectEqual(service_mod.CallOutcome.pending, try service.call(caller, 1, 0, &params, null));
    service.invalidateScope(20, .store);
    try testing.expectEqual(@as(usize, 0), service.tables[0].counts.get(20) orelse 0);
    // Worker registrations are untouched by the caller's scope change.
    try testing.expectEqual(@as(usize, 1), if (service.registry.getPtr(key)) |bucket| bucket.workers.items.len else 0);
}

test "actions service: worker error tuples and return validation settle callers" {
    const allocator = std.heap.smp_allocator;
    var app: AppTestContext = undefined;
    try app.initWithSchemaJSON(allocator, "actions-worker-error", schema_json);
    defer app.deinit();

    const worker = try app.setupMockConnection();
    defer worker.deinit();
    const caller = try app.setupMockConnection();
    defer caller.deinit();

    var capture: [512]u8 = undefined;
    var recorder = helpers.SendRecorder.init(&capture);
    caller.conn.ws.test_send_observer = helpers.sendRecorderObserver;
    caller.conn.ws.test_send_observer_ctx = &recorder;
    recorder.reset();

    try app.actions_service.register(workerContext(worker.conn), &.{0}, null);
    var params = try makePairs(allocator, &.{
        .{ .index = 0, .value = try msgpack.Payload.strToPayload("cart-1", allocator) },
    });
    defer params.free(allocator);

    // Worker error tuple: flat [code, message] forwarded verbatim to the caller.
    try testing.expectEqual(service_mod.CallOutcome.pending, try app.actions_service.call(connectionContext(caller.conn), 1, 0, &params, null));

    const err_items = try allocator.alloc(msgpack.Payload, 2);
    err_items[0] = try msgpack.Payload.strToPayload("INSUFFICIENT_FUNDS", allocator);
    err_items[1] = try msgpack.Payload.strToPayload("too poor", allocator);
    var err_tuple = msgpack.Payload{ .arr = err_items };
    defer err_tuple.free(allocator);

    app.actions_service.onWorkerReply(worker.conn.id, 1, false, &err_tuple, "");
    drain(&app);
    try testing.expectEqual(@as(usize, 0), app.actions_service.tables[0].counts.get(caller.conn.id) orelse 0);
    const error_response = try helpers.parseResponse(allocator, recorder.bytes());
    defer if (error_response.code) |code| allocator.free(code);
    try testing.expectEqual(MessageType.@"error", error_response.resp_type);
    try testing.expectEqualStrings("INSUFFICIENT_FUNDS", error_response.code.?);

    // Missing required return field fails validation and drains.
    recorder.reset();
    try testing.expectEqual(service_mod.CallOutcome.pending, try app.actions_service.call(connectionContext(caller.conn), 2, 0, &params, null));

    var empty_returns = msgpack.Payload{ .arr = &.{} };
    app.actions_service.onWorkerReply(worker.conn.id, 2, true, &empty_returns, "");
    drain(&app);
    try testing.expectEqual(@as(usize, 0), app.actions_service.tables[0].counts.get(caller.conn.id) orelse 0);
    const validation_response = try helpers.parseResponse(allocator, recorder.bytes());
    defer if (validation_response.code) |code| allocator.free(code);
    try testing.expectEqual(MessageType.@"error", validation_response.resp_type);
    try testing.expectEqualStrings("SCHEMA_VALIDATION_FAILED", validation_response.code.?);
}

test "actions service: validatePayload enforces required, arrays, and nil" {
    const allocator = std.testing.allocator;

    const fields = [_]schema_types.ActionField{
        .{ .name = "cart_id", .declared_type = .text, .required = true },
        .{ .name = "tags", .declared_type = .array, .items_type = .text },
    };

    var ok = try makePairs(allocator, &.{
        .{ .index = 0, .value = try msgpack.Payload.strToPayload("cart-1", allocator) },
    });
    defer ok.free(allocator);
    try service_mod.validatePayload(allocator, &fields, &ok);

    var required_nil = try makePairs(allocator, &.{.{ .index = 0, .value = .nil }});
    defer required_nil.free(allocator);
    try testing.expectError(error.SchemaValidationFailed, service_mod.validatePayload(allocator, &fields, &required_nil));

    var bad_item = try makePairs(allocator, &.{
        .{ .index = 0, .value = try msgpack.Payload.strToPayload("cart-1", allocator) },
        .{ .index = 1, .value = .{ .arr = blk: {
            const items = try allocator.alloc(msgpack.Payload, 1);
            items[0] = .{ .uint = 5 };
            break :blk items;
        } } },
    });
    defer bad_item.free(allocator);
    try testing.expectError(error.TypeMismatch, service_mod.validatePayload(allocator, &fields, &bad_item));
}

test "actions service: validatePayload rejects odd-length sparse arrays" {
    const allocator = std.testing.allocator;

    const fields = [_]schema_types.ActionField{
        .{ .name = "cart_id", .declared_type = .text, .required = false },
    };

    const items = try allocator.alloc(msgpack.Payload, 1);
    items[0] = msgpack.Payload.uintToPayload(0);
    var odd = msgpack.Payload{ .arr = items };
    defer odd.free(allocator);

    try testing.expectError(error.SchemaValidationFailed, service_mod.validatePayload(allocator, &fields, &odd));
}

const async_schema_json =
    \\{"version":"1.0.0","store":{},"actions":{
    \\  "fire":{"params":{"n":{"type":"integer"}},"required":["n"],"returns":null}
    \\}}
;

test "actions service: async forwards stage until flush and concatenate in order" {
    const allocator = std.heap.smp_allocator;
    var app: AppTestContext = undefined;
    try app.initWithSchemaJSON(allocator, "actions-async-stage", async_schema_json);
    defer app.deinit();

    const worker = try app.setupMockConnection();
    defer worker.deinit();
    const caller = try app.setupMockConnection();
    defer caller.deinit();

    var capture: [512]u8 = undefined;
    var recorder = helpers.SendRecorder.init(&capture);
    worker.conn.ws.test_send_observer = helpers.sendRecorderObserver;
    worker.conn.ws.test_send_observer_ctx = &recorder;
    recorder.reset();

    try app.actions_service.register(workerContext(worker.conn), &.{0}, null);

    var params = try makePairs(allocator, &.{
        .{ .index = 0, .value = msgpack.Payload.uintToPayload(5) },
    });
    defer params.free(allocator);

    const caller_ctx = connectionContext(caller.conn);
    try testing.expect(!app.actions_service.hasStaged());
    for (0..3) |i| {
        try testing.expectEqual(
            service_mod.CallOutcome.accepted,
            try app.actions_service.call(caller_ctx, @intCast(i + 1), 0, &params, null),
        );
    }

    // Nothing is on the wire until the event-loop flush.
    try testing.expect(app.actions_service.hasStaged());
    try testing.expectEqual(@as(u64, 0), recorder.send_count.load(.monotonic));

    flushAndDrain(&app);
    try testing.expect(!app.actions_service.hasStaged());
    try testing.expectEqual(@as(u64, 1), recorder.send_count.load(.monotonic));

    // One frame carries three complete forwards in exec-id order.
    var reader: std.Io.Reader = .fixed(recorder.bytes());
    for (1..4) |exec_id| {
        const msg = try msgpack.decode(allocator, &reader);
        defer msg.free(allocator);
        try testing.expectEqual(@as(usize, 7), msg.arr.len);
        try testing.expectEqual(@as(u64, 0x31), msg.arr[0].uint);
        try testing.expectEqual(@as(u64, exec_id), msg.arr[1].uint);
        try testing.expectEqual(@as(u64, 0), msg.arr[3].uint);
        // Schema declares no `claims` → empty projected map.
        try testing.expectEqual(@as(usize, 0), msg.arr[5].map.count());
    }

    // Flushing again is a no-op; a later stage flips the guard back on.
    flushAndDrain(&app);
    try testing.expect(!app.actions_service.hasStaged());
    try testing.expectEqual(@as(u64, 1), recorder.send_count.load(.monotonic));

    _ = try app.actions_service.call(caller_ctx, 4, 0, &params, null);
    try testing.expect(app.actions_service.hasStaged());
    flushAndDrain(&app);
    try testing.expect(!app.actions_service.hasStaged());
    try testing.expectEqual(@as(u64, 2), recorder.send_count.load(.monotonic));
}

const mixed_schema_json =
    \\{"version":"1.0.0","store":{},"actions":{
    \\  "fire":{"params":{"n":{"type":"integer"}},"required":["n"],"returns":null},
    \\  "compute":{"params":{"n":{"type":"integer"}},"required":["n"],"returns":{"r":{"type":"integer"}}}
    \\}}
;

test "actions service: sync forward flushes staged async forwards first" {
    const allocator = std.heap.smp_allocator;
    var app: AppTestContext = undefined;
    try app.initWithSchemaJSON(allocator, "actions-sync-flush", mixed_schema_json);
    defer app.deinit();

    const worker = try app.setupMockConnection();
    defer worker.deinit();
    const caller = try app.setupMockConnection();
    defer caller.deinit();

    var capture: [512]u8 = undefined;
    var recorder = helpers.SendRecorder.init(&capture);
    worker.conn.ws.test_send_observer = helpers.sendRecorderObserver;
    worker.conn.ws.test_send_observer_ctx = &recorder;
    recorder.reset();

    try app.actions_service.register(workerContext(worker.conn), &.{ 0, 1 }, null);

    var params = try makePairs(allocator, &.{
        .{ .index = 0, .value = msgpack.Payload.uintToPayload(1) },
    });
    defer params.free(allocator);

    const caller_ctx = connectionContext(caller.conn);
    try testing.expectEqual(service_mod.CallOutcome.accepted, try app.actions_service.call(caller_ctx, 1, 0, &params, null));
    try testing.expectEqual(service_mod.CallOutcome.accepted, try app.actions_service.call(caller_ctx, 2, 0, &params, null));
    try testing.expectEqual(@as(u64, 0), recorder.send_count.load(.monotonic));

    // The sync call flushes the two staged forwards, then queues its own; the
    // drain concatenates both entries for the worker into one frame.
    try testing.expectEqual(service_mod.CallOutcome.pending, try app.actions_service.call(caller_ctx, 3, 1, &params, null));
    drain(&app);
    try testing.expectEqual(@as(u64, 1), recorder.send_count.load(.monotonic));

    var reader: std.Io.Reader = .fixed(recorder.bytes());
    const expected_action_ids = [_]u64{ 0, 0, 1 };
    for (expected_action_ids, 1..) |action_id, exec_id| {
        const msg = try msgpack.decode(allocator, &reader);
        defer msg.free(allocator);
        try testing.expectEqual(@as(usize, 7), msg.arr.len);
        try testing.expectEqual(@as(u64, 0x31), msg.arr[0].uint);
        try testing.expectEqual(@as(u64, exec_id), msg.arr[1].uint);
        try testing.expectEqual(action_id, msg.arr[3].uint);
        try testing.expectEqual(@as(usize, 0), msg.arr[5].map.count());
    }
}

const claims_schema_json =
    \\{"version":"1.0.0","store":{},"actions":{
    \\  "tagged":{"params":{"n":{"type":"integer"}},"required":["n"],"returns":null,"claims":["role","tenant_id"]}
    \\}}
;

test "actions service: projects declared session claims and omits absent ones" {
    const allocator = std.heap.smp_allocator;
    var app: AppTestContext = undefined;
    try app.initWithSchemaJSON(allocator, "actions-claims-projection", claims_schema_json);
    defer app.deinit();

    const worker = try app.setupMockConnection();
    defer worker.deinit();
    const caller = try app.setupMockConnection();
    defer caller.deinit();

    var capture: [512]u8 = undefined;
    var recorder = helpers.SendRecorder.init(&capture);
    worker.conn.ws.test_send_observer = helpers.sendRecorderObserver;
    worker.conn.ws.test_send_observer_ctx = &recorder;
    recorder.reset();

    try app.actions_service.register(workerContext(worker.conn), &.{0}, null);

    // Declared and present (`role`), declared but absent (`tenant_id`), and
    // session-held but undeclared (`corr`).
    var claims = try makeClaims(allocator, "member");
    defer claims.deinit(allocator);
    try claims.put(allocator, "corr", .{ .scalar = .{ .text = "trace-9" } });

    var params = try makePairs(allocator, &.{
        .{ .index = 0, .value = msgpack.Payload.uintToPayload(1) },
    });
    defer params.free(allocator);

    var caller_ctx = connectionContext(caller.conn);
    caller_ctx.session_claims = &claims;
    try testing.expectEqual(service_mod.CallOutcome.accepted, try app.actions_service.call(caller_ctx, 1, 0, &params, null));
    flushAndDrain(&app);
    try testing.expectEqual(@as(u64, 1), recorder.send_count.load(.monotonic));

    var reader: std.Io.Reader = .fixed(recorder.bytes());
    const msg = try msgpack.decode(allocator, &reader);
    defer msg.free(allocator);
    try testing.expectEqual(@as(usize, 7), msg.arr.len);

    const forwarded = msg.arr[5];
    try testing.expectEqual(@as(usize, 1), forwarded.map.count());
    try testing.expectEqualStrings("member", (try forwarded.mapGet("role")).?.str.value());
    try testing.expectEqual(@as(?msgpack.Payload, null), try forwarded.mapGet("tenant_id"));
    try testing.expectEqual(@as(?msgpack.Payload, null), try forwarded.mapGet("corr"));
}

test "actions service: re-reads session claims at forward time" {
    const allocator = std.heap.smp_allocator;
    var app: AppTestContext = undefined;
    try app.initWithSchemaJSON(allocator, "actions-claims-swap", claims_schema_json);
    defer app.deinit();

    const worker = try app.setupMockConnection();
    defer worker.deinit();
    const caller = try app.setupMockConnection();
    defer caller.deinit();

    var capture: [512]u8 = undefined;
    var recorder = helpers.SendRecorder.init(&capture);
    worker.conn.ws.test_send_observer = helpers.sendRecorderObserver;
    worker.conn.ws.test_send_observer_ctx = &recorder;
    recorder.reset();

    try app.actions_service.register(workerContext(worker.conn), &.{0}, null);

    var claims = try makeClaims(allocator, "member");
    defer claims.deinit(allocator);

    var params = try makePairs(allocator, &.{
        .{ .index = 0, .value = msgpack.Payload.uintToPayload(1) },
    });
    defer params.free(allocator);

    var caller_ctx = connectionContext(caller.conn);
    caller_ctx.session_claims = &claims;
    try testing.expectEqual(service_mod.CallOutcome.accepted, try app.actions_service.call(caller_ctx, 1, 0, &params, null));

    // An AuthRefresh-style swap between forwards must be reflected: projection
    // reads the session at forward time, not at registration.
    try claims.put(allocator, "role", .{ .scalar = .{ .text = "admin" } });
    try testing.expectEqual(service_mod.CallOutcome.accepted, try app.actions_service.call(caller_ctx, 2, 0, &params, null));

    flushAndDrain(&app);
    try testing.expectEqual(@as(u64, 1), recorder.send_count.load(.monotonic));

    var reader: std.Io.Reader = .fixed(recorder.bytes());
    for ([_][]const u8{ "member", "admin" }, 1..) |expected_role, exec_id| {
        const msg = try msgpack.decode(allocator, &reader);
        defer msg.free(allocator);
        try testing.expectEqual(@as(usize, 7), msg.arr.len);
        try testing.expectEqual(@as(u64, exec_id), msg.arr[1].uint);
        try testing.expectEqualStrings(expected_role, (try msg.arr[5].mapGet("role")).?.str.value());
    }
}

const big_schema_json =
    \\{"version":"1.0.0","store":{},"actions":{
    \\  "push":{"params":{"data":{"type":"string"}},"required":["data"],"returns":null}
    \\}}
;

test "actions service: oversized staging buffers release capacity after flush" {
    const allocator = std.heap.smp_allocator;
    var app: AppTestContext = undefined;
    try app.initWithSchemaJSON(allocator, "actions-staging-capacity", big_schema_json);
    defer app.deinit();

    const worker = try app.setupMockConnection();
    defer worker.deinit();
    const caller = try app.setupMockConnection();
    defer caller.deinit();

    try app.actions_service.register(workerContext(worker.conn), &.{0}, null);
    const caller_ctx = connectionContext(caller.conn);

    // 96 KiB exceeds the 64 KiB retain threshold, so the buffer is released
    // after the flush instead of pinning capacity for the connection lifetime.
    const big = try allocator.alloc(u8, 96 * 1024);
    defer allocator.free(big);
    @memset(big, 'x');
    var big_params = try makePairs(allocator, &.{
        .{ .index = 0, .value = try msgpack.Payload.strToPayload(big, allocator) },
    });
    defer big_params.free(allocator);

    try testing.expectEqual(service_mod.CallOutcome.accepted, try app.actions_service.call(caller_ctx, 1, 0, &big_params, null));
    const staged = app.actions_service.outbox.getPtr(worker.conn.id).?; // zwanzig-disable-line: optional-unwrap
    try testing.expect(staged.bytes.capacity >= 96 * 1024);
    flushAndDrain(&app);
    try testing.expectEqual(@as(usize, 0), staged.bytes.capacity);

    // Small bursts keep their buffer for the next iteration.
    var small_params = try makePairs(allocator, &.{
        .{ .index = 0, .value = try msgpack.Payload.strToPayload("tiny", allocator) },
    });
    defer small_params.free(allocator);
    try testing.expectEqual(service_mod.CallOutcome.accepted, try app.actions_service.call(caller_ctx, 2, 0, &small_params, null));
    flushAndDrain(&app);
    try testing.expect(staged.bytes.capacity > 0);
}

// === Pattern registrations (dispatchers) ===

const rooms_auth_json =
    \\{"namespaces":[
    \\   {"pattern":"room:{room_id}","storeFilter":true,"presenceRead":true,"presenceWrite":true},
    \\   {"pattern":"public","storeFilter":true,"presenceRead":true,"presenceWrite":true}
    \\ ],
    \\ "store":[],
    \\ "actions":[{"action":"*","invoke":true}]}
;

/// A dispatcher is a service session with no bound scope.
fn dispatcherCtx(conn_id: u64) RequestContext {
    return .{
        .conn_id = conn_id,
        .loop_id = 0,
        .user_doc_id = typed_doc_id.zero,
        .external_user_id = "service:dispatcher",
    };
}

fn roomCaller(conn_id: u64, user_id: typed_doc_id.DocId, namespace: []const u8, namespace_id: i64) RequestContext {
    var ctx = callerCtx(conn_id, user_id);
    ctx.store_namespace = namespace;
    ctx.store_namespace_id = namespace_id;
    return ctx;
}

fn pendingWorker(service: *ActionsService, exec_id: u64) ?u64 {
    const pending = service.tables[0].map.get(exec_id) orelse return null;
    return pending.worker_conn_id;
}

const RoomsFixture = struct {
    schema: schema_types.Schema,
    config: authorization_types.AuthConfig,
    service: ActionsService,

    fn init(self: *RoomsFixture, allocator: std.mem.Allocator) !void {
        self.schema = try schema_parse.initFromJson(allocator, schema_json);
        errdefer self.schema.deinit();
        self.config = try authorization_parse.initFromJson(allocator, rooms_auth_json, &self.schema, .{});
        errdefer self.config.deinit();
        self.service = ActionsService.init(allocator, std.testing.io, &self.schema, &self.config);
    }

    fn deinit(self: *RoomsFixture) void {
        self.service.deinit();
        self.config.deinit();
        self.schema.deinit();
    }
};

test "actions service: exact registrations win and patterns serve the rest" {
    const allocator = std.testing.allocator;
    var fx: RoomsFixture = undefined;
    try fx.init(allocator);
    defer fx.deinit();
    const service = &fx.service;

    const user_id = try typed_doc_id.generateUuidV7(std.testing.io);
    try service.register(dispatcherCtx(30), &.{0}, "room:*");
    var exact = workerCtx(40, user_id, null);
    exact.store_namespace = "room:a";
    exact.store_namespace_id = 11;
    try service.register(exact, &.{0}, null);

    var params = try makePairs(allocator, &.{
        .{ .index = 0, .value = try msgpack.Payload.strToPayload("cart-1", allocator) },
    });
    defer params.free(allocator);

    // room:a has an exact worker; room:b only matches the pattern.
    try testing.expectEqual(service_mod.CallOutcome.pending, try service.call(roomCaller(20, user_id, "room:a", 11), 1, 0, &params, null));
    try testing.expectEqual(@as(?u64, 40), pendingWorker(service, 1));
    try testing.expectEqual(service_mod.CallOutcome.pending, try service.call(roomCaller(20, user_id, "room:b", 12), 2, 0, &params, null));
    try testing.expectEqual(@as(?u64, 30), pendingWorker(service, 2));

    // No exact worker and no matching pattern: the call is not forwarded.
    try testing.expectError(error.NoActionWorker, service.call(roomCaller(20, user_id, "public", 1), 3, 0, &params, null));
    try testing.expectEqual(@as(usize, 2), service.tables[0].map.count());

    // The pattern covers only the registered action.
    var ping_caller = roomCaller(20, user_id, "room:b", 12);
    ping_caller.presence_namespace = "room:b";
    ping_caller.presence_namespace_id = 12;
    var ping_params = try makePairs(allocator, &.{.{ .index = 0, .value = msgpack.Payload.uintToPayload(1) }});
    defer ping_params.free(allocator);
    try testing.expectError(error.NoActionWorker, service.call(ping_caller, 4, 1, &ping_params, null));
}

test "actions service: rendezvous keeps a namespace on one dispatcher and moves only its share" {
    const allocator = std.testing.allocator;
    var fx: RoomsFixture = undefined;
    try fx.init(allocator);
    defer fx.deinit();
    const service = &fx.service;

    for ([_]u64{ 30, 31, 32 }) |conn_id| try service.register(dispatcherCtx(conn_id), &.{0}, "room:*");

    var before: [48]u64 = undefined;
    var used = [_]bool{ false, false, false };
    var name_buf: [16]u8 = undefined;
    for (&before, 0..) |*owner, i| {
        const namespace = try std.fmt.bufPrint(&name_buf, "room:{d}", .{i});
        owner.* = service.pickPatternWorker(0, namespace) orelse return error.TestExpectedValue;
        // Repeated picks are stable.
        try testing.expectEqual(owner.*, service.pickPatternWorker(0, namespace).?);
        used[@intCast(owner.* - 30)] = true;
    }
    try testing.expect(used[0] and used[1] and used[2]);

    service.removeAllForConnection(31);
    for (before, 0..) |owner, i| {
        const namespace = try std.fmt.bufPrint(&name_buf, "room:{d}", .{i});
        const after = service.pickPatternWorker(0, namespace) orelse return error.TestExpectedValue;
        if (owner == 31) {
            try testing.expect(after == 30 or after == 32);
        } else {
            try testing.expectEqual(owner, after);
        }
    }
}

test "actions service: pattern registration validates and caps patterns" {
    const allocator = std.testing.allocator;
    var fx: RoomsFixture = undefined;
    try fx.init(allocator);
    defer fx.deinit();
    const service = &fx.service;

    try testing.expectError(error.InvalidMessageFormat, service.register(dispatcherCtx(30), &.{0}, ""));
    try testing.expectError(error.InvalidMessageFormat, service.register(dispatcherCtx(30), &.{0}, "room::a"));
    try testing.expectError(error.UnknownAction, service.register(dispatcherCtx(30), &.{ 0, 42 }, "room:*"));
    try testing.expectEqual(@as(usize, 0), service.pattern_registry.count());

    // No bound scope is needed, and registering again is idempotent.
    try service.register(dispatcherCtx(30), &.{ 0, 1 }, "room:*");
    try service.register(dispatcherCtx(30), &.{0}, "room:*");
    try testing.expectEqual(@as(usize, 1), service.pattern_registry.get(0).?.items.len);
    try testing.expectEqual(@as(usize, 1), service.pattern_registry.get(1).?.items.len);

    var name_buf: [32]u8 = undefined;
    var i: usize = 1;
    while (i < 64) : (i += 1) {
        const pattern = try std.fmt.bufPrint(&name_buf, "tenant{d}:*", .{i});
        try service.register(dispatcherCtx(30), &.{0}, pattern);
    }
    try testing.expectError(error.TooManyPatterns, service.register(dispatcherCtx(30), &.{0}, "extra:*"));
    // An existing pattern is still accepted at the cap; other connections have their own cap.
    try service.register(dispatcherCtx(30), &.{1}, "tenant1:*");
    try service.register(dispatcherCtx(31), &.{0}, "extra:*");
}

test "actions service: pattern registrations outlive scope changes and end with the connection" {
    const allocator = std.testing.allocator;
    var fx: RoomsFixture = undefined;
    try fx.init(allocator);
    defer fx.deinit();
    const service = &fx.service;

    try service.register(dispatcherCtx(30), &.{ 0, 1 }, "room:*");
    service.invalidateScope(30, .store);
    service.invalidateScope(30, .presence);
    try testing.expectEqual(@as(?u64, 30), service.pickPatternWorker(0, "room:a"));

    // Unregistering one action leaves the other.
    try service.unregisterActions(30, &.{0});
    try testing.expectEqual(@as(?u64, null), service.pickPatternWorker(0, "room:a"));
    try testing.expectEqual(@as(?u64, 30), service.pickPatternWorker(1, "room:a"));
    try testing.expectError(error.UnknownAction, service.unregisterActions(30, &.{42}));

    service.removeAllForConnection(30);
    try testing.expectEqual(@as(?u64, null), service.pickPatternWorker(1, "room:a"));
}

test "actions service: unregistered worker resolves pending replies and gets no new calls" {
    const allocator = std.heap.smp_allocator;
    var app: AppTestContext = undefined;
    try app.initWithSchemaJSON(allocator, "actions-unregister-pending", schema_json);
    defer app.deinit();

    const worker = try app.setupMockConnection();
    defer worker.deinit();
    const caller = try app.setupMockConnection();
    defer caller.deinit();

    var capture: [512]u8 = undefined;
    var recorder = helpers.SendRecorder.init(&capture);
    caller.conn.ws.test_send_observer = helpers.sendRecorderObserver;
    caller.conn.ws.test_send_observer_ctx = &recorder;

    try app.actions_service.register(workerContext(worker.conn), &.{0}, null);
    var params = try makePairs(allocator, &.{
        .{ .index = 0, .value = try msgpack.Payload.strToPayload("cart-1", allocator) },
    });
    defer params.free(allocator);
    try testing.expectEqual(service_mod.CallOutcome.pending, try app.actions_service.call(connectionContext(caller.conn), 7, 0, &params, null));

    try app.actions_service.unregisterActions(worker.conn.id, null);
    try testing.expectError(error.NoActionWorker, app.actions_service.call(connectionContext(caller.conn), 8, 0, &params, null));

    var returns = try makePairs(allocator, &.{
        .{ .index = 0, .value = try msgpack.Payload.strToPayload("order-1", allocator) },
    });
    defer returns.free(allocator);
    drain(&app);
    recorder.reset();
    app.actions_service.onWorkerReply(worker.conn.id, 1, true, &returns, "");
    drain(&app);
    const response = try helpers.parseResponse(allocator, recorder.bytes());
    defer if (response.code) |code| allocator.free(code);
    try testing.expectEqual(MessageType.ok, response.resp_type);
}

test "actions service: forwards carry the caller's namespace" {
    const allocator = std.heap.smp_allocator;
    var app: AppTestContext = undefined;
    try app.initWithSchemaJSON(allocator, "actions-forward-namespace", schema_json);
    defer app.deinit();

    const dispatcher = try app.setupMockConnection();
    defer dispatcher.deinit();
    const caller = try app.setupMockConnection();
    defer caller.deinit();

    var capture: [512]u8 = undefined;
    var recorder = helpers.SendRecorder.init(&capture);
    dispatcher.conn.ws.test_send_observer = helpers.sendRecorderObserver;
    dispatcher.conn.ws.test_send_observer_ctx = &recorder;
    recorder.reset();

    // The permissive test rules admit any single-segment namespace.
    try app.actions_service.register(dispatcherCtx(dispatcher.conn.id), &.{0}, "*");
    var params = try makePairs(allocator, &.{
        .{ .index = 0, .value = try msgpack.Payload.strToPayload("cart-1", allocator) },
    });
    defer params.free(allocator);
    var ctx = connectionContext(caller.conn);
    ctx.store_namespace = "lobby";
    ctx.store_namespace_id = 9001;
    try testing.expectEqual(service_mod.CallOutcome.pending, try app.actions_service.call(ctx, 3, 0, &params, null));
    drain(&app);

    var reader: std.Io.Reader = .fixed(recorder.bytes());
    const forward = try msgpack.decode(allocator, &reader);
    defer forward.free(allocator);
    try testing.expectEqual(@as(usize, 7), forward.arr.len);
    try testing.expectEqualStrings("lobby", forward.arr[6].str.value());
}

test "actions service: worker disconnect after the deadline reports ACTION_TIMEOUT" {
    const allocator = std.heap.smp_allocator;
    var app: AppTestContext = undefined;
    try app.initWithSchemaJSON(allocator, "actions-disconnect-deadline", schema_json);
    defer app.deinit();

    const worker = try app.setupMockConnection();
    defer worker.deinit();
    const caller = try app.setupMockConnection();
    defer caller.deinit();

    var capture: [512]u8 = undefined;
    var recorder = helpers.SendRecorder.init(&capture);
    caller.conn.ws.test_send_observer = helpers.sendRecorderObserver;
    caller.conn.ws.test_send_observer_ctx = &recorder;

    try app.actions_service.register(workerContext(worker.conn), &.{0}, null);
    var params = try makePairs(allocator, &.{
        .{ .index = 0, .value = try msgpack.Payload.strToPayload("cart-1", allocator) },
    });
    defer params.free(allocator);
    try testing.expectEqual(service_mod.CallOutcome.pending, try app.actions_service.call(connectionContext(caller.conn), 7, 0, &params, null));
    drain(&app);
    recorder.reset();

    // The sweep has not run yet when the worker disconnects past the deadline.
    var pending_it = app.actions_service.tables[0].map.valueIterator();
    const pending = pending_it.next() orelse return error.TestExpectedValue;
    pending.deadline_ns = std.math.minInt(i96);
    app.actions_service.removeAllForConnection(worker.conn.id);
    drain(&app);

    const response = try helpers.parseResponse(allocator, recorder.bytes());
    defer if (response.code) |code| allocator.free(code);
    try testing.expectEqualStrings("ACTION_TIMEOUT", response.code.?);
}

test "actions service: default authorization rules let a service register" {
    const allocator = std.testing.allocator;
    var schema = try schema_parse.initFromJson(allocator, schema_json);
    defer schema.deinit();
    var config = try authorization_test_helpers.implicitTestConfig(allocator);
    defer config.deinit();
    var service = ActionsService.init(allocator, std.testing.io, &schema, &config);
    defer service.deinit();

    const user_id = try typed_doc_id.generateUuidV7(std.testing.io);
    try service.register(workerCtx(10, user_id, null), &.{0}, null);
    try service.register(dispatcherCtx(11), &.{0}, "room:*");
}

/// Open a service-worker mock connection owned by `loop_id` (a real reactor
/// is not needed: tests drive each loop's send queue explicitly).
fn openWorkerOnLoop(app: *AppTestContext, loop_id: u8) !struct {
    ws: *WebSocket,
    conn: *Connection,
} {
    const gpa = app.memory_strategy.generalAllocator();
    const ws = try gpa.create(WebSocket);
    errdefer gpa.destroy(ws);
    ws.* = helpers.createMockWebSocketWithExternalId(gpa, "service:worker");
    ws.loop_id = loop_id;
    try app.connection_manager.onOpen(ws);
    errdefer app.connection_manager.onClose(ws, 1000, "");
    const conn = try app.connection_manager.acquireConnection(ws.getConnId());
    errdefer if (conn.release()) app.releaseConnection(conn);
    const scope = try app.resolveStoreScopeForTest("public", "service:worker");
    try helpers.setStoreScopeForNamespace(conn, "public", scope.namespace_id, scope.user_doc_id);
    return .{ .ws = ws, .conn = conn };
}

fn closeWorkerOnLoop(app: *AppTestContext, worker: anytype) void {
    app.connection_manager.onClose(worker.ws, 1000, "");
    if (worker.conn.release()) app.releaseConnection(worker.conn);
    app.memory_strategy.generalAllocator().destroy(worker.ws);
}

/// Wire-format ActionReply frame: `[0x32, 0, execId, ok, payload]`.
fn encodeActionReplyFrame(
    allocator: std.mem.Allocator,
    exec_id: u64,
    ok: bool,
    payload: *const msgpack.Payload,
) ![]const u8 {
    var output: std.Io.Writer.Allocating = .init(allocator);
    errdefer output.deinit();
    const writer = &output.writer;
    try msgpack.encodeArrayHeader(writer, 5);
    try writer.writeByte(0x32);
    try msgpack.encode(msgpack.Payload.uintToPayload(0), writer);
    try msgpack.encode(msgpack.Payload.uintToPayload(exec_id), writer);
    try writer.writeByte(if (ok) 0xc3 else 0xc2);
    try msgpack.encode(payload.*, writer);
    return output.toOwnedSlice();
}

test "actions service: cross-loop reply settles once and foreign worker is ignored" {
    const allocator = std.heap.smp_allocator;
    var app: AppTestContext = undefined;
    try app.initWithSchemaJSON(allocator, "actions-cross-loop-reply", schema_json);
    defer app.deinit();

    const caller = try app.setupMockConnection();
    defer caller.deinit();
    const local_worker = try app.setupMockConnectionAs("service:worker");
    defer local_worker.deinit();
    const remote_worker = try openWorkerOnLoop(&app, 1);
    defer closeWorkerOnLoop(&app, remote_worker);

    var capture: [512]u8 = undefined;
    var recorder = helpers.SendRecorder.init(&capture);
    caller.conn.ws.test_send_observer = helpers.sendRecorderObserver;
    caller.conn.ws.test_send_observer_ctx = &recorder;

    try app.actions_service.register(workerContext(remote_worker.conn), &.{0}, null);
    var params = try makePairs(allocator, &.{
        .{ .index = 0, .value = try msgpack.Payload.strToPayload("cart-1", allocator) },
    });
    defer params.free(allocator);
    try testing.expectEqual(service_mod.CallOutcome.pending, try app.actions_service.call(connectionContext(caller.conn), 7, 0, &params, null));
    drain(&app);
    recorder.reset();

    var pending_it = app.actions_service.tables[0].map.iterator();
    const pending_entry = pending_it.next() orelse return error.TestExpectedValue;
    const exec_id = pending_entry.key_ptr.*;
    try testing.expectEqual(@as(u8, 0), @as(u8, @intCast(exec_id >> 48)));

    // A same-loop reply from a different worker is discarded without removing the call.
    app.actions_service.onWorkerReply(local_worker.conn.id, exec_id, true, &params, "");
    try testing.expectEqual(@as(usize, 1), app.actions_service.tables[0].counts.get(caller.conn.id) orelse 0);

    const frame = try encodeActionReplyFrame(allocator, exec_id, true, &params);
    defer allocator.free(frame);
    app.actions_service.onWorkerReply(remote_worker.conn.id, exec_id, true, &params, frame);
    app.actions_service.onWorkerReply(remote_worker.conn.id, exec_id, true, &params, frame);

    // Cross-loop work waits for the caller loop's drain.
    try testing.expectEqual(@as(usize, 1), app.actions_service.tables[0].counts.get(caller.conn.id) orelse 0);
    try testing.expectEqual(@as(usize, 0), recorder.bytes().len);
    drain(&app);

    try testing.expectEqual(@as(usize, 0), app.actions_service.tables[0].counts.get(caller.conn.id) orelse 0);
    const response = try helpers.parseResponse(allocator, recorder.bytes());
    defer if (response.code) |code| allocator.free(code);
    try testing.expectEqual(MessageType.ok, response.resp_type);
}

test "actions service: cross-loop worker disconnect fails its callers" {
    const allocator = std.heap.smp_allocator;
    var app: AppTestContext = undefined;
    try app.initWithSchemaJSON(allocator, "actions-cross-loop-disconnect", schema_json);
    defer app.deinit();

    const caller = try app.setupMockConnection();
    defer caller.deinit();
    const remote_worker = try openWorkerOnLoop(&app, 1);

    var capture: [512]u8 = undefined;
    var recorder = helpers.SendRecorder.init(&capture);
    caller.conn.ws.test_send_observer = helpers.sendRecorderObserver;
    caller.conn.ws.test_send_observer_ctx = &recorder;

    try app.actions_service.register(workerContext(remote_worker.conn), &.{0}, null);
    var params = try makePairs(allocator, &.{
        .{ .index = 0, .value = try msgpack.Payload.strToPayload("cart-1", allocator) },
    });
    defer params.free(allocator);

    // First call fails with WORKER_DISCONNECTED.
    try testing.expectEqual(service_mod.CallOutcome.pending, try app.actions_service.call(connectionContext(caller.conn), 1, 0, &params, null));
    drain(&app);
    recorder.reset();
    closeWorkerOnLoop(&app, remote_worker);
    try testing.expectEqual(@as(usize, 1), app.actions_service.tables[0].counts.get(caller.conn.id) orelse 0);
    drain(&app);
    try testing.expectEqual(@as(usize, 0), app.actions_service.tables[0].counts.get(caller.conn.id) orelse 0);
    const response = try helpers.parseResponse(allocator, recorder.bytes());
    defer if (response.code) |code| allocator.free(code);
    try testing.expectEqual(MessageType.@"error", response.resp_type);
    try testing.expectEqualStrings("WORKER_DISCONNECTED", response.code.?);

    // Same path past the deadline reports ACTION_TIMEOUT instead.
    const late_worker = try openWorkerOnLoop(&app, 1);
    try app.actions_service.register(workerContext(late_worker.conn), &.{0}, null);
    recorder.reset();
    try testing.expectEqual(service_mod.CallOutcome.pending, try app.actions_service.call(connectionContext(caller.conn), 2, 0, &params, null));
    drain(&app);
    var pending_it = app.actions_service.tables[0].map.valueIterator();
    const pending = pending_it.next() orelse return error.TestExpectedValue;
    pending.deadline_ns = std.math.minInt(i96);
    closeWorkerOnLoop(&app, late_worker);
    drain(&app);
    const timeout = try helpers.parseResponse(allocator, recorder.bytes());
    defer if (timeout.code) |code| allocator.free(code);
    try testing.expectEqual(MessageType.@"error", timeout.resp_type);
    try testing.expectEqualStrings("ACTION_TIMEOUT", timeout.code.?);
}

test "actions service: scope change wins over already-queued cross-loop reply" {
    const allocator = std.heap.smp_allocator;
    var app: AppTestContext = undefined;
    try app.initWithSchemaJSON(allocator, "actions-cross-loop-scope", schema_json);
    defer app.deinit();

    const caller = try app.setupMockConnection();
    defer caller.deinit();
    const remote_worker = try openWorkerOnLoop(&app, 1);
    defer closeWorkerOnLoop(&app, remote_worker);

    var capture: [512]u8 = undefined;
    var recorder = helpers.SendRecorder.init(&capture);
    caller.conn.ws.test_send_observer = helpers.sendRecorderObserver;
    caller.conn.ws.test_send_observer_ctx = &recorder;

    try app.actions_service.register(workerContext(remote_worker.conn), &.{0}, null);
    var params = try makePairs(allocator, &.{
        .{ .index = 0, .value = try msgpack.Payload.strToPayload("cart-1", allocator) },
    });
    defer params.free(allocator);
    try testing.expectEqual(service_mod.CallOutcome.pending, try app.actions_service.call(connectionContext(caller.conn), 7, 0, &params, null));
    drain(&app);
    recorder.reset();

    var pending_it = app.actions_service.tables[0].map.iterator();
    const exec_id = (pending_it.next() orelse return error.TestExpectedValue).key_ptr.*;
    const frame = try encodeActionReplyFrame(allocator, exec_id, true, &params);
    defer allocator.free(frame);
    app.actions_service.onWorkerReply(remote_worker.conn.id, exec_id, true, &params, frame);

    app.actions_service.invalidateScope(caller.conn.id, .store);
    app.actions_service.drainOwningLoop(caller.conn.id);

    try testing.expectEqual(@as(usize, 0), app.actions_service.tables[0].counts.get(caller.conn.id) orelse 0);
    const response = try helpers.parseResponse(allocator, recorder.bytes());
    defer if (response.code) |code| allocator.free(code);
    try testing.expectEqual(MessageType.@"error", response.resp_type);
    try testing.expectEqualStrings("REQUEST_SUPERSEDED", response.code.?);
}

test "actions service: forged exec id loop bits are discarded" {
    const allocator = std.heap.smp_allocator;
    var app: AppTestContext = undefined;
    try app.initWithSchemaJSON(allocator, "actions-forged-exec-id", schema_json);
    defer app.deinit();

    const worker = try app.setupMockConnection();
    defer worker.deinit();
    var params = try makePairs(allocator, &.{
        .{ .index = 0, .value = try msgpack.Payload.strToPayload("cart-1", allocator) },
    });
    defer params.free(allocator);

    // High bits beyond max_event_loop_count must never index a loop table or queue.
    app.actions_service.onWorkerReply(worker.conn.id, 0xffff_0000_0000_0001, true, &params, "");
    try testing.expectEqual(@as(usize, 0), app.actions_service.tables[0].map.count());
}

test "actions service: disconnect broadcast only targets active reactors" {
    const allocator = std.heap.smp_allocator;
    var app: AppTestContext = undefined;
    try app.initWithSchemaJSON(allocator, "actions-active-loop-broadcast", schema_json);
    defer app.deinit();

    const budget = try thread_budget.ThreadBudget.init(2);
    app.actions_service.loop_count = @intCast(budget.event_loops);
    const sq = &(app.test_context.send_queue orelse return error.TestExpectedValue);

    const caller = try app.setupMockConnection();
    defer caller.deinit();
    var capture: [512]u8 = undefined;
    var recorder = helpers.SendRecorder.init(&capture);
    caller.conn.ws.test_send_observer = helpers.sendRecorderObserver;
    caller.conn.ws.test_send_observer_ctx = &recorder;

    var params = try makePairs(allocator, &.{
        .{ .index = 0, .value = try msgpack.Payload.strToPayload("cart-1", allocator) },
    });
    defer params.free(allocator);

    for (0..3) |_| {
        recorder.reset();
        const worker = try openWorkerOnLoop(&app, 1);
        try app.actions_service.register(workerContext(worker.conn), &.{0}, null);
        try testing.expectEqual(service_mod.CallOutcome.pending, try app.actions_service.call(connectionContext(caller.conn), 1, 0, &params, null));
        closeWorkerOnLoop(&app, worker);

        // An inactive loop must never receive a broadcast or forged reply.
        app.actions_service.onWorkerReply(caller.conn.id, (@as(u64, 2) << 48) | 999, true, &params, "");
        try testing.expect(!sq.queues[2].hasItems());
        try testing.expect(!sq.queues[3].hasItems());

        app.connection_manager.drainSendQueue(sq, 0);
        app.connection_manager.drainSendQueue(sq, 1);
        try testing.expect(!sq.queues[2].hasItems());
        try testing.expect(!sq.queues[3].hasItems());

        const response = try helpers.parseResponse(allocator, recorder.bytes());
        defer if (response.code) |code| allocator.free(code);
        try testing.expectEqual(MessageType.@"error", response.resp_type);
        try testing.expectEqualStrings("WORKER_DISCONNECTED", response.code.?);
    }
    try testing.expectEqual(@as(usize, 0), app.actions_service.tables[0].counts.get(caller.conn.id) orelse 0);
}
