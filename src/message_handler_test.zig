const std = @import("std");

const sqlite = @import("sqlite");

const helpers = @import("app_test_helpers.zig");
const jwt_test_helpers = @import("authentication/jwt_test_helpers.zig");
const auth_test_helpers = @import("authorization/test_helpers.zig");
const connection_state = @import("connection/state.zig");
const message_handler = @import("message_handler.zig");
const msgpack_helpers = @import("msgpack_test_helpers.zig");
const msgpack = @import("msgpack_utils.zig");
const schema_system = @import("schema/system.zig");
const schema_types = @import("schema/types.zig");
const storage_sql = @import("storage_engine/sql.zig");
const sth = @import("storage_engine_test_helpers.zig");
const store_helpers = @import("store_test_helpers.zig");
const thread_budget = @import("thread_budget.zig");
const typed_doc_id = @import("typed/doc_id.zig");
const typed = @import("typed/types.zig");
const JwtValidator = @import("authentication/jwt_validator.zig").JwtValidator;
const ServerMetrics = @import("observability/metrics.zig").ServerMetrics;
const WebSocket = @import("uwebsockets_wrapper.zig").WebSocket;
const MessageType = @import("wire/message_type.zig").MessageType;

const testing = std.testing;
const AppTestContext = helpers.AppTestContext;
const parseResponse = helpers.parseResponse;
const routeWithArena = helpers.routeWithArena;
const routeWithArenaOptional = helpers.routeWithArenaOptional;

test "Connection - init and deinit" {
    const allocator = std.testing.allocator;
    var app: AppTestContext = undefined;
    try app.init(allocator, "conn-init", &.{});
    defer app.deinit();

    const sc = try app.setupMockConnection();
    defer sc.deinit();
    const state = sc.conn;

    try testing.expectEqual(sc.ws.getConnId(), state.id);
    try testing.expectEqualStrings(helpers.test_external_user_id, state.getExternalUserId() orelse return error.TestExpectedValue);
    try testing.expectEqual(@as(i64, 1), state.namespace_id);
    try testing.expect(state.store_ready);
    try testing.expect(app.subscription_engine.subs_by_conn.get(state.id) == null);
}

test "MessageHandler: oversized rate limit does not divide by zero" {
    const allocator = std.heap.smp_allocator;
    var app: AppTestContext = undefined;
    try app.init(allocator, "mh-rate-limit-large", &.{});
    defer app.deinit();

    const sc = try app.setupMockConnection();
    defer sc.deinit();

    app.handler.init(
        std.testing.io,
        allocator,
        &app.memory_strategy,
        &app.violation_tracker,
        &app.store_service,
        &app.presence_service,
        &app.actions_service,
        &app.subscription_engine,
        .{ .max_messages_per_second = 1_000_001 },
        &app.auth_config,
        &app.schema,
        null,
        &app.empty_claims,
    );

    sc.conn.request_tokens = 1;
    sc.conn.last_request_time = std.Io.Clock.real.now(std.testing.io).toMicroseconds() - 1_000_000;

    var message = [_]u8{0x81};
    try app.handler.handleMessage(sc.conn, &message);
}

test "MessageHandler: Ping bypasses ordinary limit and uses its dedicated limit" {
    const allocator = std.heap.smp_allocator;
    var app: AppTestContext = undefined;
    try app.init(allocator, "mh-ping-limit", &.{});
    defer app.deinit();

    const sc = try app.setupMockConnection();
    defer sc.deinit();

    app.handler.security_config.max_messages_per_second = 1;
    sc.conn.request_tokens = 0;
    sc.conn.last_request_time = std.Io.Clock.real.now(std.testing.io).toMicroseconds();
    sc.conn.store_ready = false;
    sc.conn.presence_ready = false;

    var captured: [256]u8 = undefined;
    var recorder = helpers.SendRecorder.init(&captured);
    sc.conn.ws.test_send_observer = helpers.sendRecorderObserver;
    sc.conn.ws.test_send_observer_ctx = &recorder;

    const ping = try encodeTuple(allocator, &.{
        msgpack.Payload.uintToPayload(@backingInt(MessageType.ping)),
        msgpack.Payload.uintToPayload(10),
    });
    defer allocator.free(ping);

    try app.handler.handleMessage(sc.conn, ping);
    const ok = try parseResponse(allocator, recorder.bytes());
    defer if (ok.code) |code| allocator.free(code);
    try testing.expectEqual(MessageType.ok, ok.resp_type);
    try testing.expectEqual(@as(u64, 0), sc.conn.request_tokens);

    try app.handler.handleMessage(sc.conn, ping);
    recorder.reset();
    try app.handler.handleMessage(sc.conn, ping);
    const limited = try parseResponse(allocator, recorder.bytes());
    defer if (limited.code) |code| allocator.free(code);
    try testing.expectEqual(MessageType.@"error", limited.resp_type);
    try testing.expectEqualStrings("RATE_LIMITED", limited.code.?);
}

test "MessageHandler: rate-limited request is answered with its id" {
    const allocator = std.heap.smp_allocator;
    var app: AppTestContext = undefined;
    try app.init(allocator, "mh-rate-limit-id", &.{});
    defer app.deinit();

    const sc = try app.setupMockConnection();
    defer sc.deinit();

    app.handler.security_config.max_messages_per_second = 1;
    sc.conn.request_tokens = 0;
    sc.conn.last_request_time = std.Io.Clock.real.now(std.testing.io).toMicroseconds();

    var captured: [256]u8 = undefined;
    var recorder = helpers.SendRecorder.init(&captured);
    sc.conn.ws.test_send_observer = helpers.sendRecorderObserver;
    sc.conn.ws.test_send_observer_ctx = &recorder;

    const bytes = try encodeTuple(allocator, &.{
        msgpack.Payload.uintToPayload(@backingInt(MessageType.store_query)),
        msgpack.Payload.uintToPayload(42),
    });
    defer allocator.free(bytes);

    try app.handler.handleMessage(sc.conn, bytes);
    try expectErrorCode(allocator, recorder.bytes(), "RATE_LIMITED");
    const limited = try decodeResponse(allocator, recorder.bytes());
    defer limited.free(allocator);
    const id = (try msgpack_helpers.getMapValue(limited, "id")) orelse return error.TestExpectedError;
    try testing.expectEqual(@as(u64, 42), id.uint);

    // An envelope that does not parse has no id to echo.
    recorder.reset();
    var malformed = [_]u8{0x81};
    try app.handler.handleMessage(sc.conn, &malformed);
    try expectErrorCode(allocator, recorder.bytes(), "RATE_LIMITED");
    const uncorrelated = try decodeResponse(allocator, recorder.bytes());
    defer uncorrelated.free(allocator);
    try testing.expect((try msgpack_helpers.getMapValue(uncorrelated, "id")) == null);
}

test "MessageHandler: store operations require ready scope" {
    const allocator = std.heap.smp_allocator;
    var app: AppTestContext = undefined;
    try app.init(allocator, "mh-store-not-ready", &.{
        .{ .name = "items", .fields = &.{"value"} },
    });
    defer app.deinit();

    const gpa = app.memory_strategy.generalAllocator();
    const ws = try gpa.create(WebSocket);
    defer gpa.destroy(ws);
    ws.* = helpers.createMockWebSocket(gpa);
    try app.connection_manager.onOpen(ws);
    const conn = try app.connection_manager.acquireConnection(ws.getConnId());
    defer {
        app.connection_manager.onClose(ws, 1000, "");
        if (conn.release()) app.memory_strategy.releaseConnection(conn);
    }

    const table = try app.tableMetadata("items");
    const field_index = table.fieldIndex("value") orelse return error.UnknownField;
    const val = try store_helpers.createDocumentMapPayload(allocator, table, .{
        .{ field_index, "blocked" },
    });
    defer val.free(allocator);
    const message = try store_helpers.createStoreSetMessageWithPayload(allocator, 1, 1, table.index, 1, val);
    defer allocator.free(message);

    const response = try routeWithArena(&app.handler, allocator, conn, message);
    defer allocator.free(response);
    const result = try parseResponse(allocator, response);

    defer if (result.code) |code| allocator.free(code);

    try testing.expectEqual(MessageType.@"error", result.resp_type);
    try testing.expectEqualStrings("SESSION_NOT_READY", result.code.?);
}

test "MessageHandler: invalid constrained presence value fails before acknowledgement" {
    const allocator = std.testing.allocator;
    var app: AppTestContext = undefined;
    try app.initWithSchemaJSON(allocator, "mh-presence-validation",
        \\{
        \\  "version":"1.0.0",
        \\  "store":{},
        \\  "presence":{"user":{"status":{"type":"string","enum":["active","idle"]}}}
        \\}
    );
    defer app.deinit();

    const sc = try app.setupMockConnection();
    defer sc.deinit();

    sc.conn.pending_presence_namespace = try sc.conn.allocator.dupe(u8, "public");
    try testing.expect(sc.conn.setScopeIfSeq(sc.conn.presence_scope_seq, sc.conn.namespace_id, sc.conn.user_doc_id, true));

    const data = try allocator.alloc(msgpack.Payload, 2);
    defer allocator.free(data);
    data[0] = msgpack.Payload.uintToPayload(0); // status field index
    const status_value = try msgpack.Payload.strToPayload("banned", allocator);
    defer status_value.free(allocator);
    data[1] = status_value;
    const message = try encodeTuple(allocator, &.{
        msgpack.Payload.uintToPayload(@backingInt(MessageType.presence_set)),
        msgpack.Payload.uintToPayload(1),
        .{ .arr = data },
    });
    defer allocator.free(message);
    const response = try routeWithArena(&app.handler, allocator, sc.conn, message);
    defer allocator.free(response);
    const result = try parseResponse(allocator, response);
    defer if (result.code) |code| allocator.free(code);

    try testing.expectEqual(MessageType.@"error", result.resp_type);
    try testing.expectEqualStrings("SCHEMA_VALIDATION_FAILED", result.code.?);
}

test "MessageHandler: StoreSet document with auth predicate persists and is readable" {
    const allocator = std.heap.smp_allocator;
    var app: AppTestContext = undefined;
    const schema_json =
        \\{
        \\  "version": "1.0.0",
        \\  "store": {
        \\    "tasks": { "fields": { "title": { "type": "string" }, "must_be_complete": { "type": "object", "fields": { "before": { "type": "integer" }, "after": { "type": "integer" } } } } }
        \\  }
        \\}
    ;
    try app.initWithSchemaJSON(allocator, "mh-storeset-doc-auth", schema_json);
    defer app.deinit();

    const sc = try app.setupMockConnection();
    defer sc.deinit();
    const conn = sc.conn;
    const table = try app.tableMetadata("tasks");

    // Build a document map payload { title: "hello", must_be_complete__before: 100, must_be_complete__after: 200 }
    const doc_value = try store_helpers.createDocumentMapPayload(allocator, table, .{
        .{ "title", "hello" },
        .{ "must_be_complete__before", @as(i64, 100) },
        .{ "must_be_complete__after", @as(i64, 200) },
    });
    defer doc_value.free(allocator);

    const message = try store_helpers.createStoreSetMessageWithPayload(allocator, 1, 1, table.index, 1, doc_value);
    defer allocator.free(message);

    try expectNoImmediateResponse(&app, conn, allocator, message);
    try expectWriteCommitted(&app, conn.id, &.{1});

    // Read back via storage engine
    const record = try sth.readDoc(allocator, &app.storage_engine, table.index, 1, conn.namespace_id);
    defer if (record) |r| r.deinit(allocator);
    try testing.expect(record != null);
    try testing.expectEqualStrings("hello", record.?.values[table.fieldIndex("title").?].scalar.text);
    try testing.expectEqual(@as(i64, 100), record.?.values[table.fieldIndex("must_be_complete__before").?].scalar.integer);
    try testing.expectEqual(@as(i64, 200), record.?.values[table.fieldIndex("must_be_complete__after").?].scalar.integer);
}

test "MessageHandler: StoreSet routes and maps StoreService errors" {
    const allocator = std.heap.smp_allocator;
    var app: AppTestContext = undefined;
    const schema_json =
        \\{
        \\  "version": "1.0.0",
        \\  "store": {
        \\    "items": { "fields": { "tags": { "type": "array", "items": "integer" } } }
        \\  }
        \\}
    ;
    try app.initWithSchemaJSON(allocator, "mh-storeset-route", schema_json);
    defer app.deinit();

    const sc = try app.setupMockConnection();
    defer sc.deinit();
    const conn = sc.conn;
    const table = try app.tableMetadata("items");

    {
        const tags = try allocator.alloc(msgpack.Payload, 2);
        tags[0] = msgpack.Payload.uintToPayload(1);
        tags[1] = msgpack.Payload.uintToPayload(2);
        const tags_val = msgpack.Payload{ .arr = tags };
        defer tags_val.free(allocator);

        const doc_val = try store_helpers.createDocumentMapPayload(allocator, table, .{
            .{ "tags", tags_val },
        });
        defer doc_val.free(allocator);

        const message = try store_helpers.createStoreSetMessageWithPayload(allocator, 1, 1, table.index, 1, doc_val);
        defer allocator.free(message);

        try expectNoImmediateResponse(&app, conn, allocator, message);
        try expectWriteCommitted(&app, conn.id, &.{1});
    }

    {
        var inner_map = msgpack.Payload.mapPayload(allocator);
        const items = try allocator.alloc(msgpack.Payload, 1);
        items[0] = inner_map;
        inner_map = .nil;
        const tags_val = msgpack.Payload{ .arr = items };
        defer tags_val.free(allocator);

        const doc_val = try store_helpers.createDocumentMapPayload(allocator, table, .{
            .{ "tags", tags_val },
        });
        defer doc_val.free(allocator);

        const message = try store_helpers.createStoreSetMessageWithPayload(allocator, 2, 1, table.index, 1, doc_val);
        defer allocator.free(message);

        const response = try routeWithArena(&app.handler, allocator, conn, message);
        defer allocator.free(response);
        const result = try parseResponse(allocator, response);

        defer if (result.code) |code| allocator.free(code);

        try testing.expectEqual(MessageType.@"error", result.resp_type);
        try testing.expectEqualStrings("INVALID_ARRAY_ELEMENT", result.code.?);
    }
}

test "MessageHandler: empty StoreBatch commits synchronously" {
    const allocator = std.heap.smp_allocator;
    var app: AppTestContext = undefined;
    try app.init(allocator, "mh-empty-batch", &.{
        .{ .name = "items", .fields = &.{"val"} },
    });
    defer app.deinit();

    const sc = try app.setupMockConnection();
    defer sc.deinit();

    const empty = try allocator.alloc(msgpack.Payload, 0);
    defer allocator.free(empty);
    const message = try encodeTuple(allocator, &.{
        msgpack.Payload.uintToPayload(@backingInt(MessageType.store_batch)),
        msgpack.Payload.uintToPayload(9),
        .{ .arr = empty },
    });
    defer allocator.free(message);

    const response = try routeBytes(&app, sc.conn, allocator, message);
    defer allocator.free(response);
    try expectResponseType(allocator, response, MessageType.write_committed);
    try expectResponseId(allocator, response, 9);
    try expectWriteCommitted(&app, sc.conn.id, &.{});
}

// Namespace switching enforcement tests

fn createStoreSetNamespaceMessageBytes(allocator: std.mem.Allocator, id: u64, namespace: []const u8) ![]u8 {
    const namespace_payload = try msgpack.Payload.strToPayload(namespace, allocator);
    defer namespace_payload.free(allocator);
    return try encodeTuple(allocator, &.{
        msgpack.Payload.uintToPayload(@backingInt(MessageType.store_set_namespace)),
        msgpack.Payload.uintToPayload(id),
        namespace_payload,
    });
}

fn createPresenceSetNamespaceMessageBytes(allocator: std.mem.Allocator, id: u64, namespace: []const u8) ![]u8 {
    const namespace_payload = try msgpack.Payload.strToPayload(namespace, allocator);
    defer namespace_payload.free(allocator);
    return try encodeTuple(allocator, &.{
        msgpack.Payload.uintToPayload(@backingInt(MessageType.presence_set_namespace)),
        msgpack.Payload.uintToPayload(id),
        namespace_payload,
    });
}

fn expectScopeSuccess(response: []const u8, msg_id: u64, user_doc_id: typed_doc_id.DocId) !void {
    const allocator = std.testing.allocator;
    var reader: std.Io.Reader = .fixed(response);
    const parsed = try msgpack.decode(allocator, &reader);
    defer parsed.free(allocator);

    const msg_type = (try parsed.mapGet("type")) orelse return error.MissingType;
    try testing.expectEqual(@as(u64, @backingInt(MessageType.ok)), msg_type.uint);
    const id = (try parsed.mapGet("id")) orelse return error.MissingId;
    try testing.expectEqual(msg_id, id.uint);
    const user_id = (try parsed.mapGet("userId")) orelse return error.MissingUserId;
    try testing.expect(user_id == .bin);
    const expected = typed_doc_id.toBytes(user_doc_id);
    try testing.expectEqualSlices(u8, &expected, user_id.bin.value());
}

test "Namespace success: cached and asynchronous scope responses return the internal user id" {
    const allocator = std.testing.allocator;
    var app: AppTestContext = undefined;
    try app.initWithSchemaJSON(allocator, "ns-presence-identity",
        \\{
        \\  "version": "1.0.0",
        \\  "store": { "users": { "fields": {} } },
        \\  "presence": { "user": { "status": { "type": "string" } } }
        \\}
    );
    defer app.deinit();

    const cached_scope = try app.resolveStoreScopeForTest("public", helpers.test_external_user_id);
    const sc = try app.setupMockConnection();
    defer sc.deinit();

    {
        const msg = try createPresenceSetNamespaceMessageBytes(allocator, 1, "public");
        defer allocator.free(msg);
        const response = try routeWithArena(&app.handler, allocator, sc.conn, msg);
        defer allocator.free(response);
        try expectScopeSuccess(response, 1, cached_scope.user_doc_id);
    }

    {
        const msg = try createPresenceSetNamespaceMessageBytes(allocator, 2, "uncached");
        defer allocator.free(msg);
        try testing.expect((try routeWithArenaOptional(&app.handler, allocator, sc.conn, msg)) == null);
        try app.storage_engine.flushPendingWrites();

        const send_queue = &(app.test_context.send_queue orelse return error.MissingAsyncResponse);
        const entry = send_queue.popFrom(0) orelse return error.MissingAsyncResponse;
        defer entry.deinit();
        try testing.expectEqual(sc.conn.id, entry.conn_id);
        const apply = entry.resolution orelse return error.MissingAsyncResponse;
        const response = app.handler.applyResolutionOutcome(sc.conn, apply, allocator) orelse return error.MissingAsyncResponse;
        defer allocator.free(response);
        try expectScopeSuccess(response, 2, sc.conn.user_doc_id);
    }

    {
        const msg = try createStoreSetNamespaceMessageBytes(allocator, 3, "store-uncached");
        defer allocator.free(msg);
        try testing.expect((try routeWithArenaOptional(&app.handler, allocator, sc.conn, msg)) == null);
        try app.storage_engine.flushPendingWrites();

        const send_queue = &(app.test_context.send_queue orelse return error.MissingAsyncResponse);
        const entry = send_queue.popFrom(0) orelse return error.MissingAsyncResponse;
        defer entry.deinit();
        try testing.expectEqual(sc.conn.id, entry.conn_id);
        const apply = entry.resolution orelse return error.MissingAsyncResponse;
        const response = app.handler.applyResolutionOutcome(sc.conn, apply, allocator) orelse return error.MissingAsyncResponse;
        defer allocator.free(response);
        try expectScopeSuccess(response, 3, sc.conn.user_doc_id);
    }

    {
        const msg = try createStoreSetNamespaceMessageBytes(allocator, 4, "public");
        defer allocator.free(msg);
        const response = try routeWithArena(&app.handler, allocator, sc.conn, msg);
        defer allocator.free(response);
        try expectScopeSuccess(response, 4, cached_scope.user_doc_id);
    }
}

fn countRowsByText(db: *sqlite.Db, sql_text: []const u8, value: []const u8) !i64 {
    var dynamic = try db.prepareDynamic(sql_text);
    defer dynamic.deinit();
    const stmt = dynamic.stmt;
    if (storage_sql.bindTextTransient(stmt, 1, value) != sqlite.c.SQLITE_OK) return error.TestExpectedValue;
    if (sqlite.c.sqlite3_step(stmt) != sqlite.c.SQLITE_ROW) return error.TestExpectedValue;
    return sqlite.c.sqlite3_column_int64(stmt, 0);
}

fn expectNamespaceAndUserCounts(app: *AppTestContext, namespace: []const u8, namespace_count: i64, user_count: i64) !void {
    const db = &app.storage_engine.write_worker.conn;
    try testing.expectEqual(namespace_count, try countRowsByText(db, "SELECT COUNT(*) FROM _zync_namespaces WHERE name = ?", namespace));
    try testing.expectEqual(user_count, try countRowsByText(db, "SELECT COUNT(*) FROM users WHERE external_id = ?", helpers.test_external_user_id));
}

test "NamespaceAuth: denied async resolution leaves no rows or cache entries" {
    const allocator = std.testing.allocator;
    var app: AppTestContext = undefined;
    try app.initWithSchemaJSON(allocator, "ns-auth-denied-rows",
        \\{
        \\  "version": "1.0.0",
        \\  "store": {
        \\    "users": { "namespaced": true, "fields": {} },
        \\    "tasks": { "fields": { "title": { "type": "string" } } }
        \\  }
        \\}
    );
    defer app.deinit();

    const gpa = app.memory_strategy.generalAllocator();
    app.auth_config.deinit();
    app.auth_config = try auth_test_helpers.initTestConfig(gpa,
        \\{"namespaces":[{"pattern":"tenant:{tenant_id}","storeFilter":{"$namespace.tenant_id":{"eq":"acme"}},"presenceRead":true,"presenceWrite":true}],"store":[]}
    );

    const ws = try gpa.create(WebSocket);
    defer gpa.destroy(ws);
    ws.* = helpers.createMockWebSocket(gpa);
    try app.connection_manager.onOpen(ws);
    const conn = try app.connection_manager.acquireConnection(ws.getConnId());
    defer {
        app.connection_manager.onClose(ws, 1000, "");
        if (conn.release()) app.memory_strategy.releaseConnection(conn);
    }

    try expectNamespaceAndUserCounts(&app, "tenant:globex", 0, 0);

    {
        const msg = try createStoreSetNamespaceMessageBytes(allocator, 1, "tenant:globex");
        defer allocator.free(msg);
        try testing.expect((try routeWithArenaOptional(&app.handler, allocator, conn, msg)) == null);
        try app.storage_engine.flushPendingWrites();

        const send_queue = &(app.test_context.send_queue orelse return error.MissingAsyncResponse);
        const entry = send_queue.popFrom(0) orelse return error.MissingAsyncResponse;
        defer entry.deinit();
        try testing.expectEqual(conn.id, entry.conn_id);
        const apply = entry.resolution orelse return error.MissingAsyncResponse;
        const response = app.handler.applyResolutionOutcome(conn, apply, allocator) orelse return error.MissingAsyncResponse;
        defer allocator.free(response);
        const result = try parseResponse(allocator, response);
        defer if (result.code) |code| allocator.free(code);
        try testing.expectEqual(MessageType.@"error", result.resp_type);
        try testing.expectEqualStrings("NAMESPACE_UNAUTHORIZED", result.code orelse return error.TestExpectedValue);
        try testing.expect(!conn.store_ready);
        try testing.expect(conn.pending_store_namespace == null);
    }

    try expectNamespaceAndUserCounts(&app, "tenant:globex", 0, 0);
    try testing.expect(app.storage_engine.cachedNamespaceId("tenant:globex") == null);

    // Allowed control: the same connection can still resolve an authorized namespace.
    {
        const msg = try createStoreSetNamespaceMessageBytes(allocator, 2, "tenant:acme");
        defer allocator.free(msg);
        try testing.expect((try routeWithArenaOptional(&app.handler, allocator, conn, msg)) == null);
        try app.storage_engine.flushPendingWrites();

        const send_queue = &(app.test_context.send_queue orelse return error.MissingAsyncResponse);
        const entry = send_queue.popFrom(0) orelse return error.MissingAsyncResponse;
        defer entry.deinit();
        const apply = entry.resolution orelse return error.MissingAsyncResponse;
        const response = app.handler.applyResolutionOutcome(conn, apply, allocator) orelse return error.MissingAsyncResponse;
        defer allocator.free(response);
        try expectScopeSuccess(response, 2, conn.user_doc_id);
    }

    try expectNamespaceAndUserCounts(&app, "tenant:acme", 1, 1);
    const acme_id = app.storage_engine.cachedNamespaceId("tenant:acme") orelse return error.TestExpectedValue;
    try testing.expect(app.storage_engine.cachedUserId(acme_id, helpers.test_external_user_id) != null);
}

test "NamespaceAuth: denied presence resolution leaves no rows or cache entries" {
    const allocator = std.testing.allocator;
    var app: AppTestContext = undefined;
    try app.initWithSchemaJSON(allocator, "ns-auth-denied-presence",
        \\{
        \\  "version": "1.0.0",
        \\  "store": { "users": { "namespaced": true, "fields": {} } },
        \\  "presence": { "user": { "status": { "type": "string" } } }
        \\}
    );
    defer app.deinit();

    const gpa = app.memory_strategy.generalAllocator();
    app.auth_config.deinit();
    app.auth_config = try auth_test_helpers.initTestConfig(gpa,
        \\{"namespaces":[{"pattern":"tenant:{tenant_id}","storeFilter":{"$namespace.tenant_id":{"eq":"acme"}},"presenceRead":true,"presenceWrite":true}],"store":[]}
    );

    const ws = try gpa.create(WebSocket);
    defer gpa.destroy(ws);
    ws.* = helpers.createMockWebSocket(gpa);
    try app.connection_manager.onOpen(ws);
    const conn = try app.connection_manager.acquireConnection(ws.getConnId());
    defer {
        app.connection_manager.onClose(ws, 1000, "");
        if (conn.release()) app.memory_strategy.releaseConnection(conn);
    }

    const msg = try createPresenceSetNamespaceMessageBytes(allocator, 1, "nowhere:x");
    defer allocator.free(msg);
    try testing.expect((try routeWithArenaOptional(&app.handler, allocator, conn, msg)) == null);
    try app.storage_engine.flushPendingWrites();

    const send_queue = &(app.test_context.send_queue orelse return error.MissingAsyncResponse);
    const entry = send_queue.popFrom(0) orelse return error.MissingAsyncResponse;
    defer entry.deinit();
    const apply = entry.resolution orelse return error.MissingAsyncResponse;
    const response = app.handler.applyResolutionOutcome(conn, apply, allocator) orelse return error.MissingAsyncResponse;
    defer allocator.free(response);
    const result = try parseResponse(allocator, response);
    defer if (result.code) |code| allocator.free(code);
    try testing.expectEqual(MessageType.@"error", result.resp_type);
    try testing.expectEqualStrings("NAMESPACE_UNAUTHORIZED", result.code orelse return error.TestExpectedValue);
    try testing.expect(!conn.presence_ready);
    try testing.expect(conn.pending_presence_namespace == null);

    try expectNamespaceAndUserCounts(&app, "nowhere:x", 0, 0);
    try testing.expect(app.storage_engine.cachedNamespaceId("nowhere:x") == null);
}

test "NamespaceAuth: resolution for a missing connection leaves no rows or cache entries" {
    const allocator = std.testing.allocator;
    var app: AppTestContext = undefined;
    try app.initWithSchemaJSON(allocator, "ns-auth-ghost-conn",
        \\{
        \\  "version": "1.0.0",
        \\  "store": { "users": { "fields": {} } }
        \\}
    );
    defer app.deinit();

    try app.store_service.enqueueResolveScope(999_999, 1, 0, 1, "ghost-ns", helpers.test_external_user_id, false);
    try app.storage_engine.flushPendingWrites();

    // Nothing persists for the unknown connection.
    const send_queue = &(app.test_context.send_queue orelse return error.TestExpectedValue);
    while (send_queue.popFrom(0)) |entry| entry.deinit();
    try expectNamespaceAndUserCounts(&app, "ghost-ns", 0, 0);
    try testing.expect(app.storage_engine.cachedNamespaceId("ghost-ns") == null);
}

test "ResolutionOutcome: explicit auth failure flag clears pending scope for any auth error" {
    const allocator = std.testing.allocator;
    var app: AppTestContext = undefined;
    try app.initWithSchemaJSON(allocator, "ns-auth-flag",
        \\{
        \\  "version": "1.0.0",
        \\  "store": { "users": { "fields": {} } }
        \\}
    );
    defer app.deinit();

    // Non-NamespaceUnauthorized authorization failures (e.g. OutOfMemory
    // inside rule evaluation) must still clear the pending scope.
    const auth_fail = app.session_resolver.processResolution(999_999, 7, 0, 3, 0, typed_doc_id.zero, error.OutOfMemory, true, false) orelse return error.MissingAsyncResponse;
    defer auth_fail.arena.release();
    try testing.expect(auth_fail.apply.reset_on_error);
    try testing.expectEqual(error.OutOfMemory, auth_fail.apply.err.?);

    const db_fail = app.session_resolver.processResolution(999_999, 8, 0, 3, 0, typed_doc_id.zero, error.OutOfMemory, false, false) orelse return error.MissingAsyncResponse;
    defer db_fail.arena.release();
    try testing.expect(!db_fail.apply.reset_on_error);
}

test "NamespaceAuth: mixed bulk batch commits allowed, denies one, drops dead connection" {
    const allocator = std.testing.allocator;
    var app: AppTestContext = undefined;
    try app.initWithSchemaJSON(allocator, "ns-auth-mixed-batch",
        \\{
        \\  "version": "1.0.0",
        \\  "store": {
        \\    "users": { "namespaced": true, "fields": {} },
        \\    "tasks": { "fields": { "title": { "type": "string" } } }
        \\  },
        \\  "presence": { "user": { "status": { "type": "string" } } }
        \\}
    );
    defer app.deinit();

    const gpa = app.memory_strategy.generalAllocator();
    app.auth_config.deinit();
    app.auth_config = try auth_test_helpers.initTestConfig(gpa,
        \\{"namespaces":[{"pattern":"tenant:{tenant_id}","storeFilter":{"$namespace.tenant_id":{"eq":"acme"}},"presenceRead":true,"presenceWrite":true}],"store":[]}
    );

    const allowed_count = 16;
    var conns: [allowed_count + 1]*connection_state.Connection = undefined;
    var sockets: [allowed_count + 1]*WebSocket = undefined;
    var created: usize = 0;
    defer {
        for (0..created) |i| {
            app.connection_manager.onClose(sockets[i], 1000, "");
            if (conns[i].release()) app.memory_strategy.releaseConnection(conns[i]);
            gpa.destroy(sockets[i]);
        }
    }
    for (0..allowed_count + 1) |i| {
        const ws = try gpa.create(WebSocket);
        errdefer gpa.destroy(ws);
        ws.* = helpers.createMockWebSocket(gpa);
        try app.connection_manager.onOpen(ws);
        conns[i] = try app.connection_manager.acquireConnection(ws.getConnId());
        sockets[i] = ws;
        created = i + 1;
    }
    const denied_conn = conns[allowed_count];
    const dead_conn_id: u64 = 999_999;

    const bulk_before = app.storage_engine.write_worker.bulk_resolution_batches;
    const individual_before = app.storage_engine.write_worker.individual_resolution_batches;

    // Stop the writer so every resolution lands in one batch.
    app.storage_engine.write_worker.stop();
    for (conns[0..allowed_count], 0..) |conn, i| {
        try app.store_service.enqueueResolveScope(conn.id, @intCast(i + 1), 0, 0, "tenant:acme", helpers.test_external_user_id, false);
    }
    try app.store_service.enqueueResolveScope(denied_conn.id, 100, 0, 0, "tenant:globex", helpers.test_external_user_id, false);
    try app.store_service.enqueueResolveScope(dead_conn_id, 101, 0, 0, "tenant:dead", helpers.test_external_user_id, false);
    try app.storage_engine.write_worker.spawn();
    app.storage_engine.write_worker.stop();
    try app.storage_engine.flushPendingWrites();

    // One bulk attempt and one fallback pass.
    try testing.expectEqual(bulk_before + 1, app.storage_engine.write_worker.bulk_resolution_batches);
    try testing.expectEqual(individual_before + 1, app.storage_engine.write_worker.individual_resolution_batches);

    var allowed_ok: usize = 0;
    var denied_seen = false;
    var dead_seen = false;
    const send_queue = &(app.test_context.send_queue orelse return error.MissingAsyncResponse);
    while (send_queue.popFrom(0)) |entry| {
        defer entry.deinit();
        const apply = entry.resolution orelse continue;
        if (entry.conn_id == denied_conn.id) {
            denied_seen = true;
            try testing.expectEqual(error.NamespaceUnauthorized, apply.err.?);
            try testing.expect(apply.reset_on_error);
        } else if (entry.conn_id == dead_conn_id) {
            dead_seen = true;
            try testing.expectEqual(error.NamespaceUnauthorized, apply.err.?);
            try testing.expect(apply.reset_on_error);
        } else {
            try testing.expect(apply.err == null);
            allowed_ok += 1;
        }
    }
    try testing.expectEqual(@as(usize, allowed_count), allowed_ok);
    try testing.expect(denied_seen);
    try testing.expect(dead_seen);

    // Only the authorized namespace/user were committed and cached.
    try expectNamespaceAndUserCounts(&app, "tenant:acme", 1, 1);
    try expectNamespaceAndUserCounts(&app, "tenant:globex", 0, 1);
    try expectNamespaceAndUserCounts(&app, "tenant:dead", 0, 1);
    const acme_id = app.storage_engine.cachedNamespaceId("tenant:acme") orelse return error.TestExpectedValue;
    try testing.expect(app.storage_engine.cachedUserId(acme_id, helpers.test_external_user_id) != null);
    try testing.expect(app.storage_engine.cachedNamespaceId("tenant:globex") == null);
    try testing.expect(app.storage_engine.cachedNamespaceId("tenant:dead") == null);
}

test "NamespaceAuth: full write budget refuses resolution with RATE_LIMITED and counts rejection" {
    const allocator = std.testing.allocator;
    var app: AppTestContext = undefined;
    try app.initWithSchemaJSON(allocator, "ns-auth-queue-full",
        \\{
        \\  "version": "1.0.0",
        \\  "store": { "users": { "fields": {} } }
        \\}
    );
    defer app.deinit();

    var metrics = ServerMetrics.init(0);
    app.handler.setMetrics(&metrics);

    const gpa = app.memory_strategy.generalAllocator();
    const ws = try gpa.create(WebSocket);
    defer gpa.destroy(ws);
    ws.* = helpers.createMockWebSocket(gpa);
    try app.connection_manager.onOpen(ws);
    const conn = try app.connection_manager.acquireConnection(ws.getConnId());
    defer {
        app.connection_manager.onClose(ws, 1000, "");
        if (conn.release()) app.memory_strategy.releaseConnection(conn);
    }

    const max_pending = @TypeOf(app.storage_engine).max_pending_writes;
    const worker = &app.storage_engine.write_worker;
    for (0..max_pending) |_| worker.beginOp();
    defer worker.endOp(max_pending);

    var captured: [512]u8 = undefined;
    var recorder = helpers.SendRecorder.init(&captured);
    conn.ws.test_send_observer = helpers.sendRecorderObserver;
    conn.ws.test_send_observer_ctx = &recorder;

    const msg = try createStoreSetNamespaceMessageBytes(allocator, 1, "public");
    defer allocator.free(msg);
    // handleMessage records the rejection metric on routing errors.
    try app.handler.handleMessage(conn, msg);
    const result = try parseResponse(allocator, recorder.bytes());
    defer if (result.code) |code| allocator.free(code);
    try testing.expectEqual(MessageType.@"error", result.resp_type);
    try testing.expectEqualStrings("RATE_LIMITED", result.code orelse return error.TestExpectedValue);
    try testing.expect(conn.pending_store_namespace == null);
    try testing.expectEqual(@as(u64, 1), metrics.snapshot().write_rejections_total);
}

test "NamespaceSwitch: a store switch keeps the connection's user id for the ready presence scope" {
    const allocator = std.testing.allocator;
    var app: AppTestContext = undefined;
    try app.initWithSchemaJSON(allocator, "ns-switch-identity",
        \\{
        \\  "version": "1.0.0",
        \\  "store": { "users": { "fields": {} } },
        \\  "presence": { "user": { "status": { "type": "string" } } }
        \\}
    );
    defer app.deinit();

    const sc = try app.setupMockConnection();
    defer sc.deinit();
    const user_doc_id = sc.conn.user_doc_id;
    try testing.expect(user_doc_id != typed_doc_id.zero);

    {
        const msg = try createPresenceSetNamespaceMessageBytes(allocator, 1, "public");
        defer allocator.free(msg);
        const response = try routeWithArena(&app.handler, allocator, sc.conn, msg);
        defer allocator.free(response);
        try expectScopeSuccess(response, 1, user_doc_id);
    }

    // While the new store scope resolves, presence keeps operating as the same user.
    const msg = try createStoreSetNamespaceMessageBytes(allocator, 2, "store-uncached");
    defer allocator.free(msg);
    try testing.expect((try routeWithArenaOptional(&app.handler, allocator, sc.conn, msg)) == null);
    try testing.expect(!sc.conn.store_ready);
    try testing.expect(sc.conn.presence_ready);
    try testing.expectEqual(user_doc_id, sc.conn.user_doc_id);

    try app.storage_engine.flushPendingWrites();
    const send_queue = &(app.test_context.send_queue orelse return error.MissingAsyncResponse);
    const entry = send_queue.popFrom(0) orelse return error.MissingAsyncResponse;
    defer entry.deinit();
    const apply = entry.resolution orelse return error.MissingAsyncResponse;
    const response = app.handler.applyResolutionOutcome(sc.conn, apply, allocator) orelse return error.MissingAsyncResponse;
    defer allocator.free(response);
    try expectScopeSuccess(response, 2, user_doc_id);
}

test "ResolutionOutcome: authorization failure reports the auth error and clears the pending scope" {
    const allocator = std.testing.allocator;
    var app: AppTestContext = undefined;
    try app.initWithSchemaJSON(allocator, "ns-auth-outcome",
        \\{
        \\  "version": "1.0.0",
        \\  "store": { "users": { "fields": {} } }
        \\}
    );
    defer app.deinit();

    const sc = try app.setupMockConnection();
    defer sc.deinit();

    // Current sequence: the auth error must reach the client as-is (not be
    // masked as superseded by the reset's sequence increment), and the
    // pending scope must be cleared.
    const pending_dupe = try sc.conn.allocator.dupe(u8, "denied-room");
    sc.conn.beginStoreScopeResolutionLocked(pending_dupe);
    const pending_seq = sc.conn.scope_seq;

    const bytes = app.handler.applyResolutionOutcome(sc.conn, &.{
        .msg_id = 99,
        .scope_seq = pending_seq,
        .namespace_id = 0,
        .user_doc_id = typed_doc_id.zero,
        .is_presence = false,
        .err = error.NamespaceUnauthorized,
        .reset_on_error = true,
    }, allocator) orelse return error.TestExpectedValue;
    defer allocator.free(bytes);

    const result = try parseResponse(allocator, bytes);
    defer if (result.code) |code| allocator.free(code);
    try testing.expectEqualStrings("NAMESPACE_UNAUTHORIZED", result.code orelse return error.TestExpectedValue);
    try testing.expect(!sc.conn.store_ready);
    try testing.expect(sc.conn.pending_store_namespace == null);
    try testing.expectEqual(pending_seq + 1, sc.conn.scope_seq);

    // Stale sequence: superseded wins and the newer pending scope survives.
    const newer_dupe = try sc.conn.allocator.dupe(u8, "new-room");
    sc.conn.beginStoreScopeResolutionLocked(newer_dupe);
    const newer_seq = sc.conn.scope_seq;

    const stale_bytes = app.handler.applyResolutionOutcome(sc.conn, &.{
        .msg_id = 100,
        .scope_seq = pending_seq,
        .namespace_id = 0,
        .user_doc_id = typed_doc_id.zero,
        .is_presence = false,
        .err = error.NamespaceUnauthorized,
        .reset_on_error = true,
    }, allocator) orelse return error.TestExpectedValue;
    defer allocator.free(stale_bytes);

    const stale_result = try parseResponse(allocator, stale_bytes);
    defer if (stale_result.code) |code| allocator.free(code);
    try testing.expectEqualStrings("REQUEST_SUPERSEDED", stale_result.code orelse return error.TestExpectedValue);
    try testing.expectEqual(newer_seq, sc.conn.scope_seq);
    try testing.expectEqualStrings("new-room", sc.conn.pending_store_namespace orelse return error.TestExpectedValue);
}

test "NamespaceSwitch: initial store namespace setup succeeds with users.namespaced=true" {
    const allocator = std.heap.smp_allocator;
    const schema_json =
        \\{
        \\  "version": "1.0.0",
        \\  "store": {
        \\    "users": { "namespaced": true, "fields": {} },
        \\    "tasks": { "fields": { "title": { "type": "string" } } }
        \\  }
        \\}
    ;
    var app: AppTestContext = undefined;
    try app.initWithSchemaJSON(allocator, "ns-switch-init", schema_json);
    defer app.deinit();

    const gpa = app.memory_strategy.generalAllocator();
    const ws = try gpa.create(WebSocket);
    defer gpa.destroy(ws);
    ws.* = helpers.createMockWebSocket(gpa);
    try app.connection_manager.onOpen(ws);
    const conn = try app.connection_manager.acquireConnection(ws.getConnId());
    defer {
        app.connection_manager.onClose(ws, 1000, "");
        if (conn.release()) app.memory_strategy.releaseConnection(conn);
    }

    // Pre-warm "public" in cache (implicit auth allows "public" namespace)
    _ = try app.resolveStoreScopeForTest("public", helpers.test_external_user_id);

    // Route the StoreSetNamespace message: initial setup always allowed
    const msg = try createStoreSetNamespaceMessageBytes(allocator, 1, "public");
    defer allocator.free(msg);

    const response = try routeWithArena(&app.handler, allocator, conn, msg);
    defer allocator.free(response);
    const result = try parseResponse(allocator, response);

    defer if (result.code) |code| allocator.free(code);

    try testing.expectEqual(MessageType.ok, result.resp_type);
}

test "NamespaceSwitch: namespaced=true enforces lock across both scopes" {
    const allocator = std.heap.smp_allocator;
    const schema_json =
        \\{
        \\  "version": "1.0.0",
        \\  "store": {
        \\    "users": { "namespaced": true, "fields": {} },
        \\    "tasks": { "fields": { "title": { "type": "string" } } }
        \\  },
        \\  "presence": {
        \\    "user": { "cursor": { "type": "object", "fields": { "x": { "type": "number" }, "y": { "type": "number" } } } }
        \\  }
        \\}
    ;
    var app: AppTestContext = undefined;
    try app.initWithSchemaJSON(allocator, "ns-scope-lock", schema_json);
    defer app.deinit();

    const gpa = app.memory_strategy.generalAllocator();
    const ws = try gpa.create(WebSocket);
    defer gpa.destroy(ws);
    ws.* = helpers.createMockWebSocket(gpa);
    try app.connection_manager.onOpen(ws);
    const conn = try app.connection_manager.acquireConnection(ws.getConnId());
    defer {
        app.connection_manager.onClose(ws, 1000, "");
        if (conn.release()) app.memory_strategy.releaseConnection(conn);
    }

    _ = try app.resolveStoreScopeForTest("public", helpers.test_external_user_id);

    {
        const msg = try createStoreSetNamespaceMessageBytes(allocator, 1, "public");
        defer allocator.free(msg);
        const resp = try routeWithArena(&app.handler, allocator, conn, msg);
        defer allocator.free(resp);
        const r = try parseResponse(allocator, resp);

        defer if (r.code) |c| allocator.free(c);
        try testing.expectEqual(MessageType.ok, r.resp_type);
    }

    // Same-scope store switch rejected
    {
        const msg = try createStoreSetNamespaceMessageBytes(allocator, 2, "beta");
        defer allocator.free(msg);
        const resp = try routeWithArena(&app.handler, allocator, conn, msg);
        defer allocator.free(resp);
        const r = try parseResponse(allocator, resp);

        defer if (r.code) |c| allocator.free(c);
        try testing.expectEqual(MessageType.@"error", r.resp_type);
        try testing.expectEqualStrings("NAMESPACE_SWITCH_REJECTED", r.code.?);
    }

    // Cross-scope: presence with different ns rejected
    {
        const msg = try createPresenceSetNamespaceMessageBytes(allocator, 3, "beta");
        defer allocator.free(msg);
        const resp = try routeWithArena(&app.handler, allocator, conn, msg);
        defer allocator.free(resp);
        const r = try parseResponse(allocator, resp);

        defer if (r.code) |c| allocator.free(c);
        try testing.expectEqual(MessageType.@"error", r.resp_type);
        try testing.expectEqualStrings("NAMESPACE_SWITCH_REJECTED", r.code.?);
    }

    // Cross-scope: presence with same ns accepted
    {
        const msg = try createPresenceSetNamespaceMessageBytes(allocator, 4, "public");
        defer allocator.free(msg);
        const resp = try routeWithArena(&app.handler, allocator, conn, msg);
        defer allocator.free(resp);
        const r = try parseResponse(allocator, resp);

        defer if (r.code) |c| allocator.free(c);
        try testing.expectEqual(MessageType.ok, r.resp_type);
    }
}

test "NamespaceSwitch: namespaced=false allows any switch" {
    const allocator = std.heap.smp_allocator;
    var app: AppTestContext = undefined;
    try app.init(allocator, "ns-switch-allowed", &.{
        .{ .name = "items", .fields = &.{"value"} },
    });
    defer app.deinit();

    const gpa = app.memory_strategy.generalAllocator();
    const ws = try gpa.create(WebSocket);
    defer gpa.destroy(ws);
    ws.* = helpers.createMockWebSocket(gpa);
    try app.connection_manager.onOpen(ws);
    const conn = try app.connection_manager.acquireConnection(ws.getConnId());
    defer {
        app.connection_manager.onClose(ws, 1000, "");
        if (conn.release()) app.memory_strategy.releaseConnection(conn);
    }

    _ = try app.resolveStoreScopeForTest("public", helpers.test_external_user_id);

    const msg1 = try createStoreSetNamespaceMessageBytes(allocator, 1, "public");
    defer allocator.free(msg1);
    const resp1 = try routeWithArena(&app.handler, allocator, conn, msg1);
    defer allocator.free(resp1);
    const result1 = try parseResponse(allocator, resp1);

    defer if (result1.code) |code| allocator.free(code);
    try testing.expectEqual(MessageType.ok, result1.resp_type);

    const msg2 = try createStoreSetNamespaceMessageBytes(allocator, 2, "public");
    defer allocator.free(msg2);
    const resp2 = try routeWithArena(&app.handler, allocator, conn, msg2);
    defer allocator.free(resp2);
    const result2 = try parseResponse(allocator, resp2);

    defer if (result2.code) |code| allocator.free(code);
    try testing.expectEqual(MessageType.ok, result2.resp_type);
}

const table_defs = [_]helpers.TableDef{
    .{ .name = "items", .fields = &.{ "value", "tags" } },
};

fn routeBytes(app: *AppTestContext, conn: anytype, allocator: std.mem.Allocator, message: []const u8) ![]u8 {
    return try routeWithArena(&app.handler, allocator, conn, message);
}

fn routeBytesOptional(app: *AppTestContext, conn: anytype, allocator: std.mem.Allocator, message: []const u8) !?[]u8 {
    return try routeWithArenaOptional(&app.handler, allocator, conn, message);
}

fn decodeResponse(allocator: std.mem.Allocator, response: []const u8) !msgpack_helpers.Payload {
    var reader: std.Io.Reader = .fixed(response);
    return try msgpack_helpers.decode(allocator, &reader);
}

fn encodeTuple(allocator: std.mem.Allocator, items: []const msgpack.Payload) ![]u8 {
    const tuple = try allocator.alloc(msgpack.Payload, items.len);
    defer allocator.free(tuple);
    @memcpy(tuple, items);
    return @constCast(try helpers.encodePayloadToBytes(allocator, .{ .arr = tuple }));
}

fn responseField(parsed: msgpack_helpers.Payload, key: []const u8, index: usize) ?msgpack_helpers.Payload {
    if (parsed == .arr) {
        if (index < parsed.arr.len) return parsed.arr[index];
        return null;
    }
    return if (msgpack_helpers.getMapValue(parsed, key)) |value| value else |_| null;
}

fn expectResponseType(allocator: std.mem.Allocator, response: []const u8, expected: MessageType) !void {
    const parsed = try decodeResponse(allocator, response);
    defer parsed.free(allocator);

    const value = responseField(parsed, "type", 0) orelse return error.TestExpectedError;
    try testing.expect(value == .uint);
    try testing.expectEqual(expected, std.enums.fromInt(MessageType, value.uint) orelse return error.TestExpectedError);
}

fn expectResponseId(allocator: std.mem.Allocator, response: []const u8, expected: u64) !void {
    const parsed = try decodeResponse(allocator, response);
    defer parsed.free(allocator);

    const value = responseField(parsed, "id", 1) orelse return error.TestExpectedError;
    try testing.expect(value == .uint);
    try testing.expectEqual(expected, value.uint);
}

/// Store writes have no synchronous response; the writer answers later.
fn expectNoImmediateResponse(app: *AppTestContext, conn: anytype, allocator: std.mem.Allocator, message: []const u8) !void {
    const response = try routeBytesOptional(app, conn, allocator, message);
    defer if (response) |bytes| allocator.free(bytes);
    try testing.expect(response == null);
}

/// Flush the writer and assert the connection's WriteCommitted request ids in send order.
fn expectWriteCommitted(app: *AppTestContext, conn_id: u64, expected_ids: []const u64) !void {
    const allocator = std.heap.smp_allocator;
    try app.storage_engine.flushPendingWrites();

    var ids = std.ArrayList(u64).empty;
    defer ids.deinit(allocator);
    const send_queue = &(app.test_context.send_queue orelse return error.TestExpectedValue);
    while (send_queue.popFrom(0)) |entry| {
        defer entry.deinit();
        if (entry.conn_id != conn_id) continue;
        try expectResponseType(allocator, entry.data, MessageType.write_committed);
        const parsed = try decodeResponse(allocator, entry.data);
        defer parsed.free(allocator);
        const id_value = responseField(parsed, "id", 1) orelse return error.TestExpectedError;
        try ids.append(allocator, id_value.uint);
    }
    try testing.expectEqualSlices(u64, expected_ids, ids.items);
}

fn expectErrorCode(allocator: std.mem.Allocator, response: []const u8, expected: []const u8) !void {
    const parsed = try decodeResponse(allocator, response);
    defer parsed.free(allocator);

    const resp_type = (try msgpack_helpers.getMapValue(parsed, "type")) orelse return error.TestExpectedError;
    try testing.expect(resp_type == .uint);
    try testing.expectEqual(MessageType.@"error", std.enums.fromInt(MessageType, resp_type.uint) orelse return error.TestExpectedError);

    const code = (try msgpack_helpers.getMapValue(parsed, "code")) orelse return error.TestExpectedError;
    try testing.expect(code == .str);
    try testing.expectEqualStrings(expected, code.str.value());
}

test "message: representative frames route at protocol boundary" {
    const allocator = std.heap.smp_allocator;
    var app: AppTestContext = undefined;
    try app.init(allocator, "handler-property-route", &table_defs);
    defer app.deinit();

    const sc = try app.setupMockConnection();
    defer sc.deinit();
    const table = try app.tableMetadata("items");

    {
        const val = try store_helpers.createDocumentMapPayload(allocator, table, .{
            .{ "value", "value-a" },
        });
        defer val.free(allocator);
        const message = try store_helpers.createStoreSetMessageWithPayload(allocator, 11, 1, table.index, 1, val);
        defer allocator.free(message);

        try expectNoImmediateResponse(&app, sc.conn, allocator, message);
        try expectWriteCommitted(&app, sc.conn.id, &.{11});
    }

    {
        const message = try store_helpers.createStoreQueryMessageWithEmptyFilter(allocator, 12, 1, table.index);
        defer allocator.free(message);

        // StoreQuery is not yet implemented: no response is produced.
        const response = try routeBytesOptional(&app, sc.conn, allocator, message);
        try testing.expect(response == null);
    }

    {
        const message = try store_helpers.createCustomMessage(allocator, 13, 0x7e, 1, table.index, &.{});
        defer allocator.free(message);

        const response = try routeBytes(&app, sc.conn, allocator, message);
        defer allocator.free(response);

        try expectErrorCode(allocator, response, "INVALID_MESSAGE_TYPE");
        try expectResponseId(allocator, response, 13);
    }
}

test "message: response id is preserved across routed requests" {
    const allocator = std.heap.smp_allocator;
    var app: AppTestContext = undefined;
    try app.init(allocator, "handler-property-correlation", &table_defs);
    defer app.deinit();

    const sc = try app.setupMockConnection();
    defer sc.deinit();
    const table = try app.tableMetadata("items");

    {
        const val = try store_helpers.createDocumentMapPayload(allocator, table, .{
            .{ "value", "value-b" },
        });
        defer val.free(allocator);
        const message = try store_helpers.createStoreSetMessageWithPayload(allocator, 101, 1, table.index, 1, val);
        defer allocator.free(message);

        try expectNoImmediateResponse(&app, sc.conn, allocator, message);
        try expectWriteCommitted(&app, sc.conn.id, &.{101});
    }

    {
        const message = try store_helpers.createStoreQueryMessageWithEmptyFilter(allocator, 202, 1, table.index);
        defer allocator.free(message);

        // StoreQuery is not yet implemented: no response is produced.
        const response = try routeBytesOptional(&app, sc.conn, allocator, message);
        try testing.expect(response == null);
    }

    {
        const message = try store_helpers.createCustomMessage(allocator, 303, 0x7f, 1, table.index, &.{});
        defer allocator.free(message);

        const response = try routeBytes(&app, sc.conn, allocator, message);
        defer allocator.free(response);
        try expectErrorCode(allocator, response, "INVALID_MESSAGE_TYPE");
        try expectResponseId(allocator, response, 303);
    }
}

test "message: invalid envelopes fail before store dispatch" {
    const allocator = std.heap.smp_allocator;
    var app: AppTestContext = undefined;
    try app.init(allocator, "handler-property-invalid-envelope", &table_defs);
    defer app.deinit();

    const sc = try app.setupMockConnection();
    defer sc.deinit();

    const missing_id = try store_helpers.createInvalidStoreSetMessageMissingId(allocator, 1);
    defer allocator.free(missing_id);

    try testing.expectError(error.MissingRequiredFields, routeWithArena(&app.handler, allocator, sc.conn, missing_id));
}

test "message: repeated routed requests release per-message allocations" {
    const allocator = std.heap.smp_allocator;
    var app: AppTestContext = undefined;
    try app.init(allocator, "handler-property-lifetime", &table_defs);
    defer app.deinit();

    const sc = try app.setupMockConnection();
    defer sc.deinit();
    const table = try app.tableMetadata("items");

    var expected_ids: [32]u64 = undefined;
    for (&expected_ids, 0..) |*expected_id, i| {
        const msg_id: u64 = @intCast(i + 1);
        const doc_id: typed_doc_id.DocId = @intCast(i + 1);
        const val = try store_helpers.createDocumentMapPayload(allocator, table, .{
            .{ "value", "value-c" },
        });
        defer val.free(allocator);
        const message = try store_helpers.createStoreSetMessageWithPayload(allocator, msg_id, 1, table.index, doc_id, val);
        defer allocator.free(message);

        try expectNoImmediateResponse(&app, sc.conn, allocator, message);
        expected_id.* = msg_id;
    }
    try expectWriteCommitted(&app, sc.conn.id, &expected_ids);
}

test "message: concurrent routed requests release response allocations" {
    const allocator = std.heap.smp_allocator;
    var app: AppTestContext = undefined;
    try app.init(allocator, "handler-property-concurrent-lifetime", &table_defs);
    defer app.deinit();

    const table = try app.tableMetadata("items");

    const ThreadContext = struct {
        app: *AppTestContext,
        table_index: usize,
        table: *const schema_types.Table,
        thread_index: usize,
        iterations: usize,
        failure: ?anyerror = null,
        conn_id: u64 = 0,

        fn run(ctx: *@This()) void {
            runInternal(ctx) catch |err| {
                std.log.err("message routing property failed: {}", .{err});
                ctx.failure = err;
            };
        }

        fn runInternal(ctx: *@This()) !void {
            const thread_allocator = ctx.app.allocator;
            const sc = try ctx.app.setupMockConnection();
            defer sc.deinit();
            ctx.conn_id = sc.conn.id;

            var i: usize = 0;
            while (i < ctx.iterations) : (i += 1) {
                const raw_id = ctx.thread_index * 1000 + i + 1;
                const msg_id: u64 = @intCast(raw_id);
                const doc_id: typed_doc_id.DocId = @intCast(raw_id);

                const val = try store_helpers.createDocumentMapPayload(thread_allocator, ctx.table, .{
                    .{ "value", "value-d" },
                });
                defer val.free(thread_allocator);
                const message = try store_helpers.createStoreSetMessageWithPayload(
                    thread_allocator,
                    msg_id,
                    1,
                    ctx.table_index,
                    doc_id,
                    val,
                );
                defer thread_allocator.free(message);

                try expectNoImmediateResponse(ctx.app, sc.conn, thread_allocator, message);
            }
        }
    };

    var contexts: [4]ThreadContext = undefined;
    var threads: [4]std.Thread = undefined;

    for (&contexts, 0..) |*ctx, idx| {
        ctx.* = .{
            .app = &app,
            .table_index = table.index,
            .table = table,
            .thread_index = idx,
            .iterations = 8,
        };
        threads[idx] = try std.Thread.spawn(.{}, ThreadContext.run, .{ctx});
    }

    for (threads) |thread| {
        thread.join();
    }

    for (contexts) |ctx| {
        if (ctx.failure) |err| return err;
    }

    const Outcome = struct {
        conn_id: u64,
        id: u64,
    };

    // Each thread writes from its own connection, so per-thread outcome order is
    // preserved but threads interleave; compare (conn_id, id) as a sorted set.
    try app.storage_engine.flushPendingWrites();
    var outcomes = std.ArrayList(Outcome).empty;
    defer outcomes.deinit(allocator);
    const send_queue = &(app.test_context.send_queue orelse return error.TestExpectedValue);
    while (send_queue.popFrom(0)) |entry| {
        defer entry.deinit();
        try expectResponseType(allocator, entry.data, MessageType.write_committed);
        const parsed = try decodeResponse(allocator, entry.data);
        defer parsed.free(allocator);
        const id_value = responseField(parsed, "id", 1) orelse return error.TestExpectedError;
        try outcomes.append(allocator, .{ .conn_id = entry.conn_id, .id = id_value.uint });
    }
    std.mem.sort(Outcome, outcomes.items, {}, struct {
        fn lessThan(_: void, a: Outcome, b: Outcome) bool {
            return a.id < b.id;
        }
    }.lessThan);
    var expected_outcomes: [32]Outcome = undefined;
    for (&expected_outcomes, 0..) |*expected_outcome, i| {
        const thread_index = i / 8;
        expected_outcome.* = .{
            .conn_id = contexts[thread_index].conn_id,
            .id = @intCast(thread_index * 1000 + (i % 8) + 1),
        };
    }
    try testing.expectEqual(@as(usize, expected_outcomes.len), outcomes.items.len);
    for (expected_outcomes, outcomes.items) |expected_outcome, actual_outcome| {
        try testing.expectEqual(expected_outcome.conn_id, actual_outcome.conn_id);
        try testing.expectEqual(expected_outcome.id, actual_outcome.id);
    }
}

fn expectRouteError(allocator: std.mem.Allocator, app: *AppTestContext, conn: anytype, bytes: []const u8, code: []const u8) !void {
    const response = try routeWithArena(&app.handler, allocator, conn, bytes);
    defer allocator.free(response);
    const parsed = try parseResponse(allocator, response);
    defer if (parsed.code) |value| allocator.free(value);
    try testing.expectEqual(MessageType.@"error", parsed.resp_type);
    try testing.expectEqualStrings(code, parsed.code.?);
}

test "MessageHandler: action register, call, and reply route through the service" {
    const allocator = std.heap.smp_allocator;
    var app: AppTestContext = undefined;
    try app.initWithSchemaJSON(allocator, "mh-actions",
        \\{"version":"1.0.0","store":{},"actions":{
        \\  "checkout":{
        \\    "params":{"cart_id":{"type":"string"}},
        \\    "required":["cart_id"],
        \\    "returns":{"order_id":{"type":"string"}}
        \\  }
        \\}}
    );
    defer app.deinit();

    const worker = try app.setupMockConnectionAs("service:worker");
    defer worker.deinit();
    const user_worker = try app.setupMockConnection();
    defer user_worker.deinit();
    const caller = try app.setupMockConnection();
    defer caller.deinit();

    // ActionRegister: [0x33, id, action_ids, patternOrNil]
    const ids = try allocator.alloc(msgpack.Payload, 1);
    ids[0] = msgpack.Payload.uintToPayload(0);
    const register_bytes = try encodeTuple(allocator, &.{
        msgpack.Payload.uintToPayload(@backingInt(MessageType.action_register)),
        msgpack.Payload.uintToPayload(5),
        .{ .arr = ids },
        msgpack.Payload{ .nil = {} },
    });
    defer allocator.free(register_bytes);

    // Only service sessions can register.
    try expectRouteError(allocator, &app, user_worker.conn, register_bytes, "PERMISSION_DENIED");

    const register_response = try routeWithArena(&app.handler, allocator, worker.conn, register_bytes);
    defer allocator.free(register_response);
    const parsed_register = try parseResponse(allocator, register_response);
    defer if (parsed_register.code) |code| allocator.free(code);
    try testing.expectEqual(MessageType.ok, parsed_register.resp_type);

    // Sync ActionCall is deferred until the worker replies.
    const params = try allocator.alloc(msgpack.Payload, 2);
    defer allocator.free(params);
    params[0] = msgpack.Payload.uintToPayload(0);
    const cart_param = try msgpack.Payload.strToPayload("cart-1", allocator);
    defer cart_param.free(allocator);
    params[1] = cart_param;
    const call_bytes = try encodeTuple(allocator, &.{
        msgpack.Payload.uintToPayload(@backingInt(MessageType.action_call)),
        msgpack.Payload.uintToPayload(6),
        msgpack.Payload.uintToPayload(0),
        msgpack.Payload{ .nil = {} },
        .{ .arr = params },
    });
    defer allocator.free(call_bytes);

    try testing.expect((try routeWithArenaOptional(&app.handler, allocator, caller.conn, call_bytes)) == null);
    try testing.expectEqual(@as(usize, 1), app.actions_service.tables[0].counts.get(caller.conn.id) orelse 0);

    // ActionReply settles the pending call.
    const returns = try allocator.alloc(msgpack.Payload, 2);
    defer allocator.free(returns);
    returns[0] = msgpack.Payload.uintToPayload(0);
    const order_return = try msgpack.Payload.strToPayload("order-1", allocator);
    defer order_return.free(allocator);
    returns[1] = order_return;
    const reply_bytes = try encodeTuple(allocator, &.{
        msgpack.Payload.uintToPayload(@backingInt(MessageType.action_reply)),
        msgpack.Payload.uintToPayload(7),
        msgpack.Payload.uintToPayload(1),
        msgpack.Payload{ .bool = true },
        .{ .arr = returns },
    });
    defer allocator.free(reply_bytes);

    try testing.expect((try routeWithArenaOptional(&app.handler, allocator, worker.conn, reply_bytes)) == null);
    try testing.expectEqual(@as(usize, 0), app.actions_service.tables[0].counts.get(caller.conn.id) orelse 0);

    // Server-only ActionForward is rejected from clients.
    const forward_bytes = try encodeTuple(allocator, &.{
        msgpack.Payload.uintToPayload(@backingInt(MessageType.action_forward)),
        msgpack.Payload.uintToPayload(8),
    });
    defer allocator.free(forward_bytes);

    const forward_response = try routeWithArena(&app.handler, allocator, caller.conn, forward_bytes);
    defer allocator.free(forward_response);
    const parsed_forward = try parseResponse(allocator, forward_response);
    defer if (parsed_forward.code) |code| allocator.free(code);
    try testing.expectEqual(MessageType.@"error", parsed_forward.resp_type);
    try testing.expectEqualStrings("INVALID_MESSAGE_TYPE", parsed_forward.code.?);
}

test "MessageHandler: ActionUnregister delivers staged forwards before ok" {
    const allocator = std.heap.smp_allocator;
    var app: AppTestContext = undefined;
    try app.initWithSchemaJSON(allocator, "mh-action-unregister",
        \\{"version":"1.0.0","store":{},"actions":{
        \\  "fire":{"params":{"n":{"type":"integer"}},"required":["n"],"returns":null}
        \\}}
    );
    defer app.deinit();

    const worker = try app.setupMockConnectionAs("service:worker");
    defer worker.deinit();
    const caller = try app.setupMockConnection();
    defer caller.deinit();

    var capture: [512]u8 = undefined;
    var recorder = helpers.SendRecorder.init(&capture);
    worker.conn.ws.test_send_observer = helpers.sendRecorderObserver;
    worker.conn.ws.test_send_observer_ctx = &recorder;

    const ids = try allocator.alloc(msgpack.Payload, 1);
    ids[0] = msgpack.Payload.uintToPayload(0);
    const register_bytes = try encodeTuple(allocator, &.{
        msgpack.Payload.uintToPayload(@backingInt(MessageType.action_register)),
        msgpack.Payload.uintToPayload(1),
        .{ .arr = ids },
        msgpack.Payload{ .nil = {} },
    });
    defer allocator.free(register_bytes);
    const register_response = try routeWithArena(&app.handler, allocator, worker.conn, register_bytes);
    allocator.free(register_response);

    // An async call is staged for the worker until the loop flushes.
    const params = try allocator.alloc(msgpack.Payload, 2);
    defer allocator.free(params);
    params[0] = msgpack.Payload.uintToPayload(0);
    params[1] = msgpack.Payload.uintToPayload(7);
    const call_bytes = try encodeTuple(allocator, &.{
        msgpack.Payload.uintToPayload(@backingInt(MessageType.action_call)),
        msgpack.Payload.uintToPayload(2),
        msgpack.Payload.uintToPayload(0),
        msgpack.Payload{ .nil = {} },
        .{ .arr = params },
    });
    defer allocator.free(call_bytes);
    const call_response = try routeWithArena(&app.handler, allocator, caller.conn, call_bytes);
    allocator.free(call_response);
    recorder.reset();

    const unregister_bytes = try encodeTuple(allocator, &.{
        msgpack.Payload.uintToPayload(@backingInt(MessageType.action_unregister)),
        msgpack.Payload.uintToPayload(3),
        msgpack.Payload{ .nil = {} },
    });
    defer allocator.free(unregister_bytes);
    const unregister_response = try routeWithArena(&app.handler, allocator, worker.conn, unregister_bytes);
    defer allocator.free(unregister_response);
    const parsed_unregister = try parseResponse(allocator, unregister_response);
    defer if (parsed_unregister.code) |code| allocator.free(code);
    try testing.expectEqual(MessageType.ok, parsed_unregister.resp_type);

    // The staged forward reached the worker before the handler returned its `ok`.
    try testing.expectEqual(@as(u64, 1), recorder.send_count.load(.monotonic));
    var reader: std.Io.Reader = .fixed(recorder.bytes());
    const forward = try msgpack_helpers.decode(allocator, &reader);
    defer forward.free(allocator);
    try testing.expectEqual(@as(u64, @backingInt(MessageType.action_forward)), forward.arr[0].uint);

    // Nothing routes to the worker any more.
    try expectRouteError(allocator, &app, caller.conn, call_bytes, "NO_ACTION_WORKER");

    // Non-service and session-less connections cannot unregister.
    try expectRouteError(allocator, &app, caller.conn, unregister_bytes, "PERMISSION_DENIED");
    caller.conn.resetSessionLocked();
    try expectRouteError(allocator, &app, caller.conn, unregister_bytes, "SESSION_NOT_READY");
}

test "StoreSubscribe: per-connection and server caps answer RESOURCE_EXHAUSTED" {
    const allocator = std.heap.smp_allocator;
    var app: AppTestContext = undefined;
    try app.init(allocator, "subscribe-caps", &.{.{ .name = "tasks", .fields = &.{"title"} }});
    defer app.deinit();

    const sc = try app.setupMockConnection();
    defer sc.deinit();

    var metrics = ServerMetrics.init(0);
    app.handler.setMetrics(&metrics);
    defer app.handler.setMetrics(null);

    var captured: [256]u8 = undefined;
    var recorder = helpers.SendRecorder.init(&captured);
    sc.conn.ws.test_send_observer = helpers.sendRecorderObserver;
    sc.conn.ws.test_send_observer_ctx = &recorder;

    var filter = msgpack.Payload.mapPayload(allocator);
    defer filter.free(allocator);
    const tasks = try app.tableMetadata("tasks");
    const first = try store_helpers.createStoreSubscribeMessage(allocator, 1, 0, tasks.index, filter, 0);
    defer allocator.free(first);
    const second = try store_helpers.createStoreSubscribeMessage(allocator, 2, 0, tasks.index, filter, 0);
    defer allocator.free(second);

    // Server cap: the second subscription anywhere is one too many.
    app.handler.security_config.max_subscriptions = 1;
    try app.handler.handleMessage(sc.conn, first);
    try testing.expectEqual(@as(usize, 1), app.subscription_engine.subs_by_conn.get(sc.conn.id).?.items.len);
    try app.handler.handleMessage(sc.conn, second);
    try expectErrorCode(allocator, recorder.bytes(), "RESOURCE_EXHAUSTED");
    try testing.expectEqual(@as(usize, 1), app.subscription_engine.subs_by_conn.get(sc.conn.id).?.items.len);

    // Connection cap: one real subscription is already active, so a cap of 1 rejects the next.
    app.handler.security_config.max_subscriptions = 1_000_000;
    app.subscription_engine.max_subscriptions_per_connection = 1;
    defer app.subscription_engine.max_subscriptions_per_connection = message_handler.max_subscriptions_per_connection;
    recorder.reset();
    try app.handler.handleMessage(sc.conn, second);
    try expectErrorCode(allocator, recorder.bytes(), "RESOURCE_EXHAUSTED");
    try testing.expectEqual(@as(usize, 1), app.subscription_engine.active_count.load(.acquire));
    try testing.expectEqual(@as(u64, 2), metrics.snapshot().subscription_rejections_total);
}

/// Waits for the read worker's next response and checks its error code.
fn expectQueuedErrorCode(allocator: std.mem.Allocator, app: *AppTestContext, expected: []const u8) !void {
    const send_queue = &(app.test_context.send_queue orelse return error.TestExpectedValue);
    for (0..2000) |_| {
        if (send_queue.popFrom(0)) |entry| {
            defer entry.deinit();
            return expectErrorCode(allocator, entry.data, expected);
        }
        try testing.io.sleep(.fromNanoseconds(std.time.ns_per_ms), .awake);
    }
    return error.TestExpectedValue;
}

test "StoreSubscribe: a failed snapshot unregisters the subscription" {
    const allocator = std.heap.smp_allocator;
    var app: AppTestContext = undefined;
    // 16 bytes: an empty snapshot fits the reader's byte budget but not the encoded limit.
    try app.initWithOptions(allocator, "subscribe-failed-snapshot", &.{
        .{ .name = "tasks", .fields = &.{"title"} },
    }, .{ .in_memory = true, .reader_pool_size = 1, .max_query_response_size = 16 });
    defer app.deinit();

    const sc = try app.setupMockConnection();
    defer sc.deinit();

    var filter = msgpack.Payload.mapPayload(allocator);
    defer filter.free(allocator);
    const tasks = try app.tableMetadata("tasks");

    // Empty table: rejected after encoding.
    const first = try store_helpers.createStoreSubscribeMessage(allocator, 1, 0, tasks.index, filter, 0);
    defer allocator.free(first);
    try app.handler.handleMessage(sc.conn, first);
    try expectQueuedErrorCode(allocator, &app, "RESPONSE_TOO_LARGE");
    try testing.expectEqual(@as(usize, 0), app.subscription_engine.active_count.load(.acquire));

    // A row whose text alone exceeds the budget: rejected while reading.
    const ns = app.storage_engine.cachedNamespaceId("public") orelse return error.TestExpectedValue;
    const title_idx = tasks.fieldIndex("title") orelse return error.TestExpectedValue;
    const columns = [_]sth.ColumnValue{.{ .index = title_idx, .value = .{ .scalar = .{ .text = "longer than sixteen bytes" } } }};
    try sth.flushUpsertsNow(&app.storage_engine, ns, &.{.{ .table_index = tasks.index, .id = 1, .columns = &columns }});
    const change_queue = &(app.test_context.change_queue orelse return error.TestExpectedValue);
    while (change_queue.shards[0].popTimed(0)) |job| {
        var owned = job;
        owned.deinit(app.storage_engine.allocator);
    }

    const second = try store_helpers.createStoreSubscribeMessage(allocator, 2, 0, tasks.index, filter, 0);
    defer allocator.free(second);
    try app.handler.handleMessage(sc.conn, second);
    try expectQueuedErrorCode(allocator, &app, "RESPONSE_TOO_LARGE");
    try testing.expectEqual(@as(usize, 0), app.subscription_engine.active_count.load(.acquire));
}

test "StoreSubscribe: failed snapshots do not leak per-connection cap slots" {
    const allocator = std.heap.smp_allocator;
    var app: AppTestContext = undefined;
    // 16 bytes: an empty snapshot fits the reader's byte budget but not the encoded limit.
    try app.initWithOptions(allocator, "subscribe-cap-leak", &.{
        .{ .name = "tasks", .fields = &.{"title"} },
    }, .{ .in_memory = true, .reader_pool_size = 1, .max_query_response_size = 16 });
    defer app.deinit();

    const sc = try app.setupMockConnection();
    defer sc.deinit();

    var captured: [256]u8 = undefined;
    var recorder = helpers.SendRecorder.init(&captured);
    sc.conn.ws.test_send_observer = helpers.sendRecorderObserver;
    sc.conn.ws.test_send_observer_ctx = &recorder;

    var filter = msgpack.Payload.mapPayload(allocator);
    defer filter.free(allocator);
    const tasks = try app.tableMetadata("tasks");
    const message = try store_helpers.createStoreSubscribeMessage(allocator, 1, 0, tasks.index, filter, 0);
    defer allocator.free(message);

    // Fill the per-connection cap with subscriptions whose snapshots all fail.
    app.handler.security_config.max_messages_per_second = 0;
    const cap = message_handler.max_subscriptions_per_connection;
    for (0..cap) |_| {
        try app.handler.handleMessage(sc.conn, message);
    }
    try testing.expectEqual(@as(usize, 0), recorder.bytes().len);

    const sq = &(app.test_context.send_queue orelse return error.TestExpectedValue);
    var drained: usize = 0;
    var attempts: usize = 0;
    while (drained < cap and attempts < 60_000) : (attempts += 1) {
        if (sq.popFrom(0)) |entry| {
            defer entry.deinit();
            try expectErrorCode(allocator, entry.data, "RESPONSE_TOO_LARGE");
            drained += 1;
        } else {
            try testing.io.sleep(.fromNanoseconds(100 * std.time.ns_per_us), .awake);
        }
    }
    try testing.expectEqual(cap, drained);
    try testing.expectEqual(@as(usize, 0), app.subscription_engine.active_count.load(.acquire));

    // A fresh subscribe must still be accepted; the cap slot must not be stale.
    recorder.reset();
    try app.handler.handleMessage(sc.conn, message);
    try testing.expectEqual(@as(usize, 0), recorder.bytes().len);

    var got_snapshot_error = false;
    attempts = 0;
    while (!got_snapshot_error and attempts < 60_000) : (attempts += 1) {
        if (sq.popFrom(0)) |entry| {
            defer entry.deinit();
            try expectErrorCode(allocator, entry.data, "RESPONSE_TOO_LARGE");
            got_snapshot_error = true;
        } else {
            try testing.io.sleep(.fromNanoseconds(100 * std.time.ns_per_us), .awake);
        }
    }
    try testing.expect(got_snapshot_error);
    try testing.expectEqual(@as(usize, 0), app.subscription_engine.active_count.load(.acquire));
}

test "StoreSubscribe: non-namespaced collection registers under the global namespace" {
    const allocator = std.heap.smp_allocator;
    const schema_json =
        \\{
        \\  "version": "1.0.0",
        \\  "store": {
        \\    "globals": { "namespaced": false, "fields": { "title": { "type": "string" } } },
        \\    "tasks": { "fields": { "title": { "type": "string" } } }
        \\  }
        \\}
    ;
    var app: AppTestContext = undefined;
    try app.initWithSchemaJSON(allocator, "subscribe-global-ns", schema_json);
    defer app.deinit();

    const sc = try app.setupMockConnection();
    defer sc.deinit();

    const session_namespace_id = app.storage_engine.cachedNamespaceId("public") orelse return error.TestExpectedValue;
    try testing.expect(session_namespace_id != schema_system.global_namespace_id);

    var globals_filter = msgpack.Payload.mapPayload(allocator);
    defer globals_filter.free(allocator);
    const globals = try app.tableMetadata("globals");
    const globals_message = try store_helpers.createStoreSubscribeMessage(allocator, 91, 0, globals.index, globals_filter, 0);
    defer allocator.free(globals_message);
    if (try routeWithArenaOptional(&app.handler, allocator, sc.conn, globals_message)) |response| allocator.free(response);

    try testing.expectEqual(@as(usize, 1), app.subscription_engine.subs_by_conn.get(sc.conn.id).?.items.len);
    var globals_query = (try app.subscription_engine.getSubscriptionQuery(allocator, .{
        .connection_id = sc.conn.id,
        .id = (app.subscription_engine.subs_by_conn.get(sc.conn.id) orelse return error.TestExpectedValue).items[0],
    })) orelse return error.TestExpectedValue;
    defer globals_query.deinit(allocator);
    try testing.expectEqual(schema_system.global_namespace_id, globals_query.namespace_id);

    // A namespaced collection keeps the session namespace.
    var tasks_filter = msgpack.Payload.mapPayload(allocator);
    defer tasks_filter.free(allocator);
    const tasks = try app.tableMetadata("tasks");
    const tasks_message = try store_helpers.createStoreSubscribeMessage(allocator, 92, 0, tasks.index, tasks_filter, 0);
    defer allocator.free(tasks_message);
    if (try routeWithArenaOptional(&app.handler, allocator, sc.conn, tasks_message)) |response| allocator.free(response);

    try testing.expectEqual(@as(usize, 2), app.subscription_engine.subs_by_conn.get(sc.conn.id).?.items.len);
    var tasks_query = (try app.subscription_engine.getSubscriptionQuery(allocator, .{
        .connection_id = sc.conn.id,
        .id = (app.subscription_engine.subs_by_conn.get(sc.conn.id) orelse return error.TestExpectedValue).items[1],
    })) orelse return error.TestExpectedValue;
    defer tasks_query.deinit(allocator);
    try testing.expectEqual(session_namespace_id, tasks_query.namespace_id);
}

fn authRefreshMessage(allocator: std.mem.Allocator, msg_id: u64, token: []const u8) ![]const u8 {
    const token_payload = try msgpack.Payload.strToPayload(token, allocator);
    defer token_payload.free(allocator);
    return encodeTuple(allocator, &.{
        msgpack.Payload.uintToPayload(@backingInt(MessageType.auth_refresh)),
        msgpack.Payload.uintToPayload(msg_id),
        token_payload,
    });
}

fn singleClaimMap(allocator: std.mem.Allocator, name: []const u8, value: []const u8) !std.StringHashMapUnmanaged(typed.Value) {
    const key = try allocator.dupe(u8, name);
    errdefer allocator.free(key);
    const text = try allocator.dupe(u8, value);
    errdefer allocator.free(text);
    var claims: std.StringHashMapUnmanaged(typed.Value) = .{};
    errdefer claims.deinit(allocator);
    try claims.put(allocator, key, .{ .scalar = .{ .text = text } });
    return claims;
}

test "AuthRefresh: equal claims update in place and changed claims reconnect" {
    const allocator = std.heap.smp_allocator;
    const secret = "auth-refresh-secret-32-bytes-long!";
    const now = std.Io.Clock.real.now(std.testing.io).toSeconds();

    var app: AppTestContext = undefined;
    try app.init(allocator, "auth-refresh-claims", &.{});
    defer app.deinit();

    const sc = try app.setupMockConnection();
    defer sc.deinit();

    var mapping: std.StringHashMapUnmanaged([]const u8) = .{};
    defer {
        var it = mapping.iterator();
        while (it.next()) |entry| {
            allocator.free(entry.key_ptr.*);
            allocator.free(entry.value_ptr.*);
        }
        mapping.deinit(allocator);
    }
    const mapping_key = try allocator.dupe(u8, "role");
    const mapping_value = try allocator.dupe(u8, "role");
    try mapping.put(allocator, mapping_key, mapping_value);

    var validator = JwtValidator.init(std.testing.io, .{ .secret = secret, .algorithm = "HS256" });
    app.handler.jwt_validator = &validator;
    app.handler.session_claims_mapping = &mapping;

    sc.conn.updateSessionClaims(try singleClaimMap(allocator, "role", "player"), now + 3600);

    var captured: [2048]u8 = undefined;
    var recorder = helpers.SendRecorder.init(&captured);
    sc.conn.ws.test_send_observer = helpers.sendRecorderObserver;
    sc.conn.ws.test_send_observer_ctx = &recorder;

    // Equal claims: in-place update, the connection stays open.
    {
        const token = try jwt_test_helpers.createHmacJwt(allocator, secret, helpers.test_external_user_id, now + 7200, null, null, &.{
            .{ .name = "role", .value = "player" },
        });
        defer allocator.free(token);
        const message = try authRefreshMessage(allocator, 31, token);
        defer allocator.free(message);

        recorder.reset();
        try app.handler.handleMessage(sc.conn, message);

        const parsed = try parseResponse(allocator, recorder.bytes());
        defer if (parsed.code) |code| allocator.free(code);
        try testing.expectEqual(MessageType.ok, parsed.resp_type);
        try testing.expectEqual(now + 7200, sc.conn.session.?.token_expires_at);
    }

    // Changed claims: ok first, then SESSION_CLAIMS_CHANGED.
    {
        const token = try jwt_test_helpers.createHmacJwt(allocator, secret, helpers.test_external_user_id, now + 10800, null, null, &.{
            .{ .name = "role", .value = "admin" },
        });
        defer allocator.free(token);
        const message = try authRefreshMessage(allocator, 32, token);
        defer allocator.free(message);

        recorder.reset();
        try app.handler.handleMessage(sc.conn, message);

        var reader: std.Io.Reader = .fixed(recorder.bytes());
        const first = try msgpack.decode(allocator, &reader);
        defer first.free(allocator);
        const second = try msgpack.decode(allocator, &reader);
        defer second.free(allocator);

        const first_type = (try msgpack_helpers.getMapValue(first, "type")) orelse return error.TestExpectedValue;
        try testing.expectEqual(@as(u64, @backingInt(MessageType.ok)), first_type.uint);

        const second_type = (try msgpack_helpers.getMapValue(second, "type")) orelse return error.TestExpectedValue;
        try testing.expectEqual(@as(u64, @backingInt(MessageType.server_disconnect)), second_type.uint);
        const code = (try msgpack_helpers.getMapValue(second, "code")) orelse return error.TestExpectedValue;
        try testing.expectEqualStrings("SESSION_CLAIMS_CHANGED", code.str.value());

        const session = sc.conn.session orelse return error.TestExpectedValue;
        const role = session.claims.get("role") orelse return error.TestExpectedValue;
        try testing.expectEqualStrings("admin", role.scalar.text);
    }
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
    try app.init(allocator, "wire-limit-violations", &.{});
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

test "MessageHandler: borrowed store payload survives frame disposal" {
    const allocator = std.heap.smp_allocator;
    var app: AppTestContext = undefined;
    const schema_json =
        \\{
        \\  "version": "1.0.0",
        \\  "store": {
        \\    "tasks": { "fields": { "title": { "type": "string" } } }
        \\  }
        \\}
    ;
    try app.initWithSchemaJSON(allocator, "mh-borrowed-store-payload", schema_json);
    defer app.deinit();

    const sc = try app.setupMockConnection();
    defer sc.deinit();
    const conn = sc.conn;
    const table = try app.tableMetadata("tasks");

    const doc_value = try store_helpers.createDocumentMapPayload(allocator, table, .{
        .{ "title", "borrowed-frame-title" },
    });
    defer doc_value.free(allocator);

    const message = try store_helpers.createStoreSetMessageWithPayload(allocator, 1, 1, table.index, 1, doc_value);
    app.storage_engine.write_worker.stop();
    try app.handler.handleMessage(conn, message);
    // Poison and release the inbound frame before the restarted writer runs the queued op.
    @memset(message, 0xAA);
    allocator.free(message);
    try app.storage_engine.write_worker.spawn();

    try expectWriteCommitted(&app, conn.id, &.{1});

    const record = try sth.readDoc(allocator, &app.storage_engine, table.index, 1, conn.namespace_id);
    defer if (record) |r| r.deinit(allocator);
    try testing.expect(record != null);
    try testing.expectEqualStrings("borrowed-frame-title", record.?.values[table.fieldIndex("title").?].scalar.text);
}

test "MessageHandler: out-of-range loop id is rejected before arena indexing" {
    const allocator = std.testing.allocator;
    var app: AppTestContext = undefined;
    try app.init(allocator, "mh-invalid-loop", &.{});
    defer app.deinit();
    app.handler.security_config.max_messages_per_second = 0;

    const sc = try app.setupMockConnection();
    defer sc.deinit();

    const original_loop_id = sc.conn.loop_id;
    sc.conn.loop_id = @intCast(thread_budget.max_event_loop_count);
    defer sc.conn.loop_id = original_loop_id;

    const message = try createStoreSetNamespaceMessageBytes(allocator, 1, "public");
    defer allocator.free(message);

    try testing.expectError(error.InvalidEventLoop, app.handler.handleMessage(sc.conn, message));
}
