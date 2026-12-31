const std = @import("std");

const helpers = @import("../app_test_helpers.zig");
const msgpack = @import("../msgpack_utils.zig");
const wire_encode = @import("../wire/encode.zig");
const wire_errors = @import("../wire/errors.zig");
const send_queue_mod = @import("send_queue.zig");
const test_helpers = @import("test_helpers.zig");
const WebSocket = @import("../uwebsockets_wrapper.zig").WebSocket;
const MessageType = @import("../wire/message_type.zig").MessageType;
const max_pending_group_bytes = @import("manager.zig").max_pending_group_bytes;
const SendQueueType = @import("send_queue.zig").SendQueue;

const testing = std.testing;
const AppTestContext = helpers.AppTestContext;
const createMockWebSocket = helpers.createMockWebSocket;

test "ConnectionManager - init and deinit" {
    const allocator = std.heap.smp_allocator;
    var app: AppTestContext = undefined;
    try app.init(allocator, "conn-mgr-init", &.{});
    defer app.deinit();

    try testing.expectEqual(@as(usize, 0), app.connection_manager.active_connection_count.load(.acquire));
}

test "ConnectionManager - onOpen and onClose" {
    const allocator = std.heap.smp_allocator;
    var app: AppTestContext = undefined;
    try app.init(allocator, "conn-mgr-open", &.{});
    defer app.deinit();

    var dummy_ws = createMockWebSocket(app.memory_strategy.generalAllocator());

    // Test onOpen
    {
        const sc = try app.openScopedConnection(&dummy_ws);
        defer sc.deinit();
        try testing.expectEqual(@as(usize, 1), app.connection_manager.active_connection_count.load(.acquire));
        try testing.expectEqual(dummy_ws.getConnId(), sc.conn.id);
    }

    // Test onClose (after sc.deinit() has run)
    try testing.expectEqual(@as(usize, 0), app.connection_manager.active_connection_count.load(.acquire));
}

test "ConnectionManager - onOpen rejects missing external identity" {
    const allocator = std.heap.smp_allocator;
    var app: AppTestContext = undefined;
    try app.init(allocator, "conn-mgr-missing-identity", &.{});
    defer app.deinit();

    var dummy_ws = WebSocket{
        .ws = null,
        .ssl = false,
        .session = null,
    };
    try testing.expectError(error.MissingSession, app.connection_manager.onOpen(&dummy_ws));
    try testing.expectEqual(@as(usize, 0), app.connection_manager.active_connection_count.load(.acquire));
}

test "ConnectionManager - onClose clears violation state" {
    const allocator = std.heap.smp_allocator;
    var app: AppTestContext = undefined;
    try app.init(allocator, "conn-mgr-violations", &.{});
    defer app.deinit();

    var dummy_ws = createMockWebSocket(app.memory_strategy.generalAllocator());
    var conn_id: u64 = 0;

    {
        const sc = try app.openScopedConnection(&dummy_ws);
        defer sc.deinit();
        conn_id = dummy_ws.getConnId();

        _ = try app.violation_tracker.recordViolation(conn_id);
        try testing.expectEqual(@as(u32, 1), test_helpers.getViolationCount(&app.violation_tracker, conn_id));
    }

    try testing.expectEqual(@as(u32, 0), test_helpers.getViolationCount(&app.violation_tracker, conn_id));
}

test "ConnectionManager: a reused socket never receives a delivery queued for its predecessor" {
    var app: AppTestContext = undefined;
    try app.init(std.heap.smp_allocator, "conn-mgr-id-reuse", &.{});
    defer app.deinit();
    const gpa = app.memory_strategy.generalAllocator();
    const send_queue = if (app.test_context.send_queue) |*sq| sq else return error.TestExpectedValue;

    var ws_a = createMockWebSocket(gpa);
    // A reused socket starts from the same pre-open state; only the session is its own.
    var ws_b = createMockWebSocket(gpa);
    const session_b = ws_b.session;
    ws_b = ws_a;
    ws_b.session = session_b;

    try app.connection_manager.onOpen(&ws_a);
    const id_a = ws_a.getConnId();
    app.connection_manager.sendToConnection(id_a, "for-a");
    app.connection_manager.onClose(&ws_a, 1000, "");

    var sent_buf: [256]u8 = undefined;
    var recorder = helpers.SendRecorder.init(&sent_buf);
    ws_b.test_send_observer = helpers.sendRecorderObserver;
    ws_b.test_send_observer_ctx = &recorder;
    try app.connection_manager.onOpen(&ws_b);
    defer app.connection_manager.onClose(&ws_b, 1000, "");
    recorder.reset(); // schema sync

    app.connection_manager.drainSendQueue(send_queue, ws_a.loop_id);
    try testing.expectEqual(@as(u64, 0), recorder.send_count.load(.monotonic));
    try testing.expect(ws_b.getConnId() != id_a);
}

test "ConnectionManager - max connections" {
    const allocator = std.heap.smp_allocator;
    var app: AppTestContext = undefined;
    try app.init(allocator, "cm-max", &.{});
    defer app.deinit();

    // Set a small limit for testing
    app.connection_manager.max_connections = 2;

    var ws1 = createMockWebSocket(app.memory_strategy.generalAllocator());
    var ws2 = createMockWebSocket(app.memory_strategy.generalAllocator());
    var ws3 = createMockWebSocket(app.memory_strategy.generalAllocator());

    // Open 2 connections (at the limit)
    const sc1 = try app.openScopedConnection(&ws1);
    defer sc1.deinit();
    const sc2 = try app.openScopedConnection(&ws2);
    defer sc2.deinit();

    try testing.expectEqual(@as(usize, 2), app.connection_manager.active_connection_count.load(.acquire));

    // Third connection should be rejected (close called on ws)
    // Note: AppTestContext.openScopedConnection calls manager.onOpen
    // We should check if it's in the map.
    app.connection_manager.onOpen(&ws3) catch unreachable;
    try testing.expectEqual(@as(usize, 2), app.connection_manager.active_connection_count.load(.acquire));
    // The connection should not be in the map
    try testing.expectError(error.ConnectionNotFound, app.connection_manager.acquireConnection(ws3.getConnId()));
}

test "ConnectionManager - max connections per subject" {
    const allocator = std.heap.smp_allocator;
    var app: AppTestContext = undefined;
    try app.init(allocator, "cm-subject-max", &.{});
    defer app.deinit();

    app.connection_manager.max_connections_per_subject = 2;
    const gpa = app.memory_strategy.generalAllocator();

    {
        var ws_a1 = helpers.createMockWebSocketWithExternalId(gpa, "subject-a");
        var ws_a2 = helpers.createMockWebSocketWithExternalId(gpa, "subject-a");
        var ws_a3 = helpers.createMockWebSocketWithExternalId(gpa, "subject-a");
        var ws_a4 = helpers.createMockWebSocketWithExternalId(gpa, "subject-a");
        var ws_b = helpers.createMockWebSocketWithExternalId(gpa, "subject-b");

        var a1: ?AppTestContext.ScopedConnection = try app.openScopedConnection(&ws_a1);
        defer if (a1) |sc| sc.deinit();
        const a2 = try app.openScopedConnection(&ws_a2);
        defer a2.deinit();

        var rejected_buf: [256]u8 = undefined;
        var rejected = helpers.SendRecorder.init(&rejected_buf);
        ws_a3.test_send_observer = helpers.sendRecorderObserver;
        ws_a3.test_send_observer_ctx = &rejected;
        try app.connection_manager.onOpen(&ws_a3);
        try testing.expectEqual(@as(usize, 2), app.connection_manager.active_connection_count.load(.acquire));
        try testing.expectError(error.ConnectionNotFound, app.connection_manager.acquireConnection(ws_a3.getConnId()));
        try testing.expect(std.mem.indexOf(u8, rejected.bytes(), "MAX_CONNECTIONS") != null);
        try testing.expect(std.mem.indexOf(u8, rejected.bytes(), "Too many connections for this subject.") != null);

        const b = try app.openScopedConnection(&ws_b);
        defer b.deinit();
        try testing.expectEqual(@as(usize, 3), app.connection_manager.active_connection_count.load(.acquire));

        if (a1) |sc| sc.deinit();
        a1 = null;
        const a4 = try app.openScopedConnection(&ws_a4);
        defer a4.deinit();

        var anon1 = helpers.createMockWebSocketWithExternalId(gpa, "anon:shared");
        var anon2 = helpers.createMockWebSocketWithExternalId(gpa, "anon:shared");
        var anon3 = helpers.createMockWebSocketWithExternalId(gpa, "anon:shared");
        if (anon1.session) |*session| session.is_anonymous = true;
        if (anon2.session) |*session| session.is_anonymous = true;
        if (anon3.session) |*session| session.is_anonymous = true;
        const anon1_sc = try app.openScopedConnection(&anon1);
        defer anon1_sc.deinit();
        const anon2_sc = try app.openScopedConnection(&anon2);
        defer anon2_sc.deinit();
        const anon3_sc = try app.openScopedConnection(&anon3);
        defer anon3_sc.deinit();
        try testing.expect(app.connection_manager.subject_connection_counts.get("anon:shared") == null);

        var svc1 = helpers.createMockWebSocketWithExternalId(gpa, "service:worker");
        var svc2 = helpers.createMockWebSocketWithExternalId(gpa, "service:worker");
        var svc3 = helpers.createMockWebSocketWithExternalId(gpa, "service:worker");
        const svc1_sc = try app.openScopedConnection(&svc1);
        defer svc1_sc.deinit();
        const svc2_sc = try app.openScopedConnection(&svc2);
        defer svc2_sc.deinit();
        const svc3_sc = try app.openScopedConnection(&svc3);
        defer svc3_sc.deinit();
        try testing.expect(app.connection_manager.subject_connection_counts.get("service:worker") == null);
    }

    try testing.expectEqual(@as(usize, 0), app.connection_manager.subject_connection_counts.count());
}

test "ConnectionManager - acquire and release" {
    const allocator = std.heap.smp_allocator;
    var app: AppTestContext = undefined;
    try app.init(allocator, "conn-mgr-id-reuse", &.{});
    defer app.deinit();

    var ws = createMockWebSocket(app.memory_strategy.generalAllocator());
    const sc = try app.openScopedConnection(&ws);
    defer sc.deinit();

    // Manual acquire incrementing refcount
    const conn = try app.connection_manager.acquireConnection(ws.getConnId());

    // We now have 3 references:
    // 1. Owned by the ConnectionManager (onOpen)
    // 2. Owned by the ScopedConnection (sc)
    // 3. Owned by this 'conn' pointer (manual acquire)
    // All 3 must be released for the memory to return to the pool.

    // sc.deinit() will drop its reference (sc.conn.release()) and call onClose.
    // onClose will drop manager's reference.
    // The connection will still exist until we drop our manual reference.

    // Drop our manual reference
    if (conn.release()) app.memory_strategy.releaseConnection(conn);
}

fn connectionCount(app: *AppTestContext) usize {
    return app.connection_manager.active_connection_count.load(.acquire);
}

test "ConnectionManager: concurrent lifecycle drains to empty" {
    const allocator = std.heap.smp_allocator;
    var app: AppTestContext = undefined;
    try app.init(allocator, "conn-property-lifecycle", &.{});
    defer app.deinit();

    const gpa = app.memory_strategy.generalAllocator();

    const ThreadContext = struct {
        app: *AppTestContext,
        allocator: std.mem.Allocator,
        iterations: usize,
        loop_id: u8,
        failure: ?anyerror = null,

        fn run(ctx: *@This()) void {
            runInternal(ctx) catch |err| {
                std.log.err("connection lifecycle property failed: {}", .{err});
                ctx.failure = err;
            };
        }

        fn runInternal(ctx: *@This()) !void {
            var i: usize = 0;
            while (i < ctx.iterations) : (i += 1) {
                var ws = helpers.createMockWebSocket(ctx.allocator);
                ws.loop_id = ctx.loop_id;
                try ctx.app.connection_manager.onOpen(&ws);

                const conn = try ctx.app.connection_manager.acquireConnection(ws.getConnId());
                try testing.expectEqual(ws.getConnId(), conn.id);

                ctx.app.connection_manager.onClose(&ws, 1000, "");
                if (conn.release()) {
                    ctx.app.releaseConnection(conn);
                }
            }
        }
    };

    var contexts: [6]ThreadContext = undefined;
    var threads: [6]std.Thread = undefined;

    for (&contexts, 0..) |*ctx, idx| {
        ctx.* = .{ .app = &app, .allocator = gpa, .iterations = 24, .loop_id = @intCast(idx % 4) };
        threads[idx] = try std.Thread.spawn(.{}, ThreadContext.run, .{ctx});
    }

    for (threads) |thread| {
        thread.join();
    }

    for (contexts) |ctx| {
        if (ctx.failure) |err| return err;
    }

    try testing.expectEqual(@as(usize, 0), connectionCount(&app));
}

test "ConnectionManager: concurrent reads preserve live set" {
    const allocator = std.heap.smp_allocator;
    var app: AppTestContext = undefined;
    try app.init(allocator, "conn-property-reads", &.{});
    defer app.deinit();

    const gpa = app.memory_strategy.generalAllocator();
    const connection_count = 32;
    var websockets: [connection_count]WebSocket = undefined;
    var ids: [connection_count]u64 = undefined;

    for (&websockets, 0..) |*ws, idx| {
        ws.* = helpers.createMockWebSocket(gpa);
        ws.loop_id = @intCast(idx % 4);
        try app.connection_manager.onOpen(ws);
        ids[idx] = ws.getConnId();
    }

    const ThreadContext = struct {
        app: *AppTestContext,
        ids: []const u64,
        iterations: usize,
        failure: ?anyerror = null,

        fn run(ctx: *@This()) void {
            runInternal(ctx) catch |err| {
                std.log.err("connection read property failed: {}", .{err});
                ctx.failure = err;
            };
        }

        fn runInternal(ctx: *@This()) !void {
            var iteration: usize = 0;
            while (iteration < ctx.iterations) : (iteration += 1) {
                for (ctx.ids) |id| {
                    const conn = try ctx.app.connection_manager.acquireConnection(id);
                    if (conn.release()) {
                        ctx.app.releaseConnection(conn);
                    }
                }
            }
        }
    };

    var contexts: [4]ThreadContext = undefined;
    var threads: [4]std.Thread = undefined;
    for (&contexts, 0..) |*ctx, idx| {
        ctx.* = .{ .app = &app, .ids = ids[0..], .iterations = 12 };
        threads[idx] = try std.Thread.spawn(.{}, ThreadContext.run, .{ctx});
    }

    for (threads) |thread| {
        thread.join();
    }

    for (contexts) |ctx| {
        if (ctx.failure) |err| return err;
    }

    try testing.expectEqual(@as(usize, connection_count), connectionCount(&app));

    for (&websockets) |*ws| {
        app.connection_manager.onClose(ws, 1000, "");
    }
    try testing.expectEqual(@as(usize, 0), connectionCount(&app));
}

test "ConnectionManager: drain sends one concatenated frame per connection" {
    const allocator = std.heap.smp_allocator;
    var app: AppTestContext = undefined;
    try app.init(allocator, "conn-mgr-drain-frames", &.{});
    defer app.deinit();

    var sent_buf: [256]u8 = undefined;
    var recorder = helpers.SendRecorder.init(&sent_buf);
    var dummy_ws = createMockWebSocket(app.memory_strategy.generalAllocator());
    dummy_ws.test_send_observer = helpers.sendRecorderObserver;
    dummy_ws.test_send_observer_ctx = &recorder;
    try app.connection_manager.onOpen(&dummy_ws);
    defer app.connection_manager.onClose(&dummy_ws, 1000, "");
    // onOpen sends schema sync: ignore it.
    recorder.reset();

    const conn_id = dummy_ws.getConnId();

    // Local queue: the queue is a pointer-linked structure, so copies
    // would share nodes with the source: build one of our own.
    var queue = try SendQueueType.init(app.memory_strategy.generalAllocator());
    defer queue.deinit();

    // Two entries for one connection: concatenated into a single frame:
    // the client decodes multiple messages per frame (decodeMulti).
    const handle = try app.memory_strategy.acquireArenaDeferred();
    const arena_alloc = handle.allocator();
    const msg1 = try arena_alloc.dupe(u8, "first-message");
    const msg2 = try arena_alloc.dupe(u8, "second-message");
    handle.retain();
    try queue.push(0, .{ .conn_id = conn_id, .data = msg1, .arena = handle });
    handle.retain();
    try queue.push(0, .{ .conn_id = conn_id, .data = msg2, .arena = handle });
    handle.release();

    app.connection_manager.drainSendQueue(&queue, 0);

    // One ws.send for the whole group: entries are concatenated into a
    // single frame in queue order per connection per drain pass.
    try testing.expectEqual(@as(u64, 1), recorder.send_count.load(.monotonic));
    try testing.expectEqualSlices(u8, "first-messagesecond-message", recorder.bytes());
}

test "ConnectionManager: drain mixes raw, batch, resolution, and action entries" {
    const allocator = std.heap.smp_allocator;
    var app: AppTestContext = undefined;
    try app.init(allocator, "conn-mgr-drain-mixed", &.{});
    defer app.deinit();

    var sent_a_buf: [512]u8 = undefined;
    var recorder_a = helpers.SendRecorder.init(&sent_a_buf);
    var ws_a = createMockWebSocket(app.memory_strategy.generalAllocator());
    ws_a.test_send_observer = helpers.sendRecorderObserver;
    ws_a.test_send_observer_ctx = &recorder_a;
    try app.connection_manager.onOpen(&ws_a);
    defer app.connection_manager.onClose(&ws_a, 1000, "");
    recorder_a.reset();

    var sent_b_buf: [64]u8 = undefined;
    var recorder_b = helpers.SendRecorder.init(&sent_b_buf);
    var ws_b = createMockWebSocket(app.memory_strategy.generalAllocator());
    ws_b.test_send_observer = helpers.sendRecorderObserver;
    ws_b.test_send_observer_ctx = &recorder_b;
    try app.connection_manager.onOpen(&ws_b);
    defer app.connection_manager.onClose(&ws_b, 1000, "");
    recorder_b.reset();

    var queue = try SendQueueType.init(app.memory_strategy.generalAllocator());
    defer queue.deinit();

    const handle = try app.memory_strategy.acquireArenaDeferred();
    const arena = handle.allocator();

    const raw_a1 = try arena.dupe(u8, "raw-a1");
    const raw_a2 = try arena.dupe(u8, "raw-a2");
    const deliveries = try arena.alloc(send_queue_mod.Delivery, 2);
    deliveries[0] = .{
        .conn_id = ws_a.getConnId(),
        .data = try arena.dupe(u8, "batch-a"),
        .loop_id = 0,
    };
    deliveries[1] = .{
        .conn_id = ws_b.getConnId(),
        .data = try arena.dupe(u8, "batch-b"),
        .loop_id = 0,
    };

    const apply = try arena.create(send_queue_mod.ResolutionApply);
    apply.* = .{
        .msg_id = 42,
        .scope_seq = 0,
        .namespace_id = 0,
        .user_doc_id = 0,
        .is_presence = false,
        .err = error.RequestSuperseded,
    };
    const action = try arena.create(send_queue_mod.ActionEvent);
    action.* = .{ .kind = .worker_disconnected, .worker_conn_id = 9999 };

    handle.retain();
    try queue.push(0, .{ .conn_id = ws_a.getConnId(), .data = raw_a1, .arena = handle });
    handle.retain();
    try queue.push(0, .{ .conn_id = ws_a.getConnId(), .data = &.{}, .items = deliveries, .arena = handle });
    handle.retain();
    try queue.push(0, .{ .conn_id = ws_a.getConnId(), .data = &.{}, .arena = handle, .resolution = apply });
    handle.retain();
    try queue.push(0, .{ .conn_id = ws_a.getConnId(), .data = &.{}, .arena = handle, .action_event = action });
    handle.retain();
    try queue.push(0, .{ .conn_id = ws_a.getConnId(), .data = raw_a2, .arena = handle });
    handle.release();

    app.connection_manager.drainSendQueue(&queue, 0);
    try testing.expect(!queue.hasItems());

    const expected_err = try wire_encode.encodeError(allocator, 42, wire_errors.getWireError(error.RequestSuperseded));
    defer allocator.free(expected_err);
    const expected_a = try std.mem.concat(allocator, u8, &.{ "raw-a1", "batch-a", expected_err, "raw-a2" });
    defer allocator.free(expected_a);

    try testing.expectEqual(@as(u64, 1), recorder_a.send_count.load(.monotonic));
    try testing.expectEqualSlices(u8, expected_a, recorder_a.bytes());
    try testing.expectEqual(@as(u64, 1), recorder_b.send_count.load(.monotonic));
    try testing.expectEqualSlices(u8, "batch-b", recorder_b.bytes());
}

test "ConnectionManager: drain preserves per-connection order for interleaved batches" {
    const allocator = std.heap.smp_allocator;
    var app: AppTestContext = undefined;
    try app.init(allocator, "conn-mgr-drain-interleaved", &.{});
    defer app.deinit();

    const payload_a1 = try allocator.alloc(u8, 4096);
    defer allocator.free(payload_a1);
    @memset(payload_a1, 0xA1);
    const payload_a2 = try allocator.alloc(u8, 256);
    defer allocator.free(payload_a2);
    @memset(payload_a2, 0xA2);
    const payload_b1 = try allocator.alloc(u8, 4096);
    defer allocator.free(payload_b1);
    @memset(payload_b1, 0xB1);
    const payload_b2 = try allocator.alloc(u8, 256);
    defer allocator.free(payload_b2);
    @memset(payload_b2, 0xB2);

    var sent_a_buf: [4096 + 256]u8 = undefined;
    var recorder_a = helpers.SendRecorder.init(&sent_a_buf);
    var ws_a = createMockWebSocket(app.memory_strategy.generalAllocator());
    ws_a.test_send_observer = helpers.sendRecorderObserver;
    ws_a.test_send_observer_ctx = &recorder_a;
    try app.connection_manager.onOpen(&ws_a);
    defer app.connection_manager.onClose(&ws_a, 1000, "");
    recorder_a.reset();

    var sent_b_buf: [4096 + 256]u8 = undefined;
    var recorder_b = helpers.SendRecorder.init(&sent_b_buf);
    var ws_b = createMockWebSocket(app.memory_strategy.generalAllocator());
    ws_b.test_send_observer = helpers.sendRecorderObserver;
    ws_b.test_send_observer_ctx = &recorder_b;
    try app.connection_manager.onOpen(&ws_b);
    defer app.connection_manager.onClose(&ws_b, 1000, "");
    recorder_b.reset();

    var queue = try SendQueueType.init(app.memory_strategy.generalAllocator());
    defer queue.deinit();

    const handle = try app.memory_strategy.acquireArenaDeferred();
    const arena = handle.allocator();
    const deliveries = try arena.alloc(send_queue_mod.Delivery, 4);
    deliveries[0] = .{ .conn_id = ws_a.getConnId(), .data = try arena.dupe(u8, payload_a1), .loop_id = 0 };
    deliveries[1] = .{ .conn_id = ws_b.getConnId(), .data = try arena.dupe(u8, payload_b1), .loop_id = 0 };
    deliveries[2] = .{ .conn_id = ws_a.getConnId(), .data = try arena.dupe(u8, payload_a2), .loop_id = 0 };
    deliveries[3] = .{ .conn_id = ws_b.getConnId(), .data = try arena.dupe(u8, payload_b2), .loop_id = 0 };

    handle.retain();
    try queue.push(0, .{ .conn_id = ws_a.getConnId(), .data = &.{}, .items = deliveries, .arena = handle });
    handle.release();

    app.connection_manager.drainSendQueue(&queue, 0);
    try testing.expect(!queue.hasItems());

    const expected_a = try std.mem.concat(allocator, u8, &.{ payload_a1, payload_a2 });
    defer allocator.free(expected_a);
    const expected_b = try std.mem.concat(allocator, u8, &.{ payload_b1, payload_b2 });
    defer allocator.free(expected_b);

    try testing.expectEqual(@as(u64, 1), recorder_a.send_count.load(.monotonic));
    try testing.expectEqualSlices(u8, expected_a, recorder_a.bytes());
    try testing.expectEqual(@as(u64, 1), recorder_b.send_count.load(.monotonic));
    try testing.expectEqualSlices(u8, expected_b, recorder_b.bytes());
}

test "ConnectionManager: drain drops and closes a connection that exceeds the pending byte cap" {
    const allocator = std.heap.smp_allocator;
    var app: AppTestContext = undefined;
    try app.init(allocator, "conn-mgr-drain-cap", &.{});
    defer app.deinit();

    var sent_buf: [256]u8 = undefined;
    var recorder_a = helpers.SendRecorder.init(&sent_buf);
    var ws_a = createMockWebSocket(app.memory_strategy.generalAllocator());
    ws_a.test_send_observer = helpers.sendRecorderObserver;
    ws_a.test_send_observer_ctx = &recorder_a;
    try app.connection_manager.onOpen(&ws_a);
    defer app.connection_manager.onClose(&ws_a, 1000, "");
    recorder_a.reset(); // drop the schema_sync frame from onOpen

    var sent_buf_b: [256]u8 = undefined;
    var recorder_b = helpers.SendRecorder.init(&sent_buf_b);
    var ws_b = createMockWebSocket(app.memory_strategy.generalAllocator());
    ws_b.test_send_observer = helpers.sendRecorderObserver;
    ws_b.test_send_observer_ctx = &recorder_b;
    try app.connection_manager.onOpen(&ws_b);
    defer app.connection_manager.onClose(&ws_b, 1000, "");
    recorder_b.reset();

    var queue = try SendQueueType.init(app.memory_strategy.generalAllocator());
    defer queue.deinit();

    // Entry payloads for the over-cap connection. Only .len is ever read on the
    // drop path, so every entry can share one buffer: no 4 MiB of test heap.
    const chunk = try allocator.alloc(u8, max_pending_group_bytes / 2);
    defer allocator.free(chunk);
    @memset(chunk, 0xAB);

    // 2 MiB each: the third entry crosses the 4 MiB cap and the fourth is
    // dropped because the cap was already crossed when it was popped.
    const entry_count = 4;
    const handle_a = try app.memory_strategy.acquireArenaDeferred();
    for (0..entry_count) |_| {
        handle_a.retain();
        try queue.push(0, .{ .conn_id = ws_a.getConnId(), .data = chunk, .arena = handle_a });
    }
    handle_a.release(); // producer hold; the entries hold the rest

    // A second connection stays under the cap and must still be served: the
    // cap is per connection, not global.
    const handle_b = try app.memory_strategy.acquireArenaDeferred();
    const alloc_b = handle_b.allocator();
    const msg1 = try alloc_b.dupe(u8, "first");
    const msg2 = try alloc_b.dupe(u8, "second");
    handle_b.retain();
    try queue.push(0, .{ .conn_id = ws_b.getConnId(), .data = msg1, .arena = handle_b });
    handle_b.retain();
    try queue.push(0, .{ .conn_id = ws_b.getConnId(), .data = msg2, .arena = handle_b });
    handle_b.release();

    app.connection_manager.drainSendQueue(&queue, 0);

    try testing.expect(!queue.hasItems());

    // Over-cap connection: no data frame went out, only the disconnect that
    // precedes the close.
    try testing.expectEqual(@as(u64, 1), recorder_a.send_count.load(.monotonic));
    const a_bytes = recorder_a.bytes();
    try testing.expect(std.mem.indexOf(u8, a_bytes, "BACKPRESSURE_LIMIT") != null);
    try testing.expect(std.mem.indexOf(u8, a_bytes, "first") == null);

    // Healthy connection in the same pass is unaffected.
    try testing.expectEqual(@as(u64, 1), recorder_b.send_count.load(.monotonic));
    try testing.expectEqualSlices(u8, "firstsecond", recorder_b.bytes());
}

test "ConnectionManager: drain delivers a lone entry larger than the pending byte cap" {
    const allocator = std.heap.smp_allocator;
    var app: AppTestContext = undefined;
    try app.init(allocator, "conn-mgr-drain-lone-oversized", &.{});
    defer app.deinit();

    // The payload is delivered verbatim, so the recorder must be able to hold
    // it to assert on what the client received. Heap-allocated: test stacks are
    // far smaller than the payload.
    const payload_len = max_pending_group_bytes + 1;
    const sent_buf = try allocator.alloc(u8, payload_len);
    defer allocator.free(sent_buf);
    var recorder = helpers.SendRecorder.init(sent_buf);
    var ws = createMockWebSocket(app.memory_strategy.generalAllocator());
    ws.test_send_observer = helpers.sendRecorderObserver;
    ws.test_send_observer_ctx = &recorder;
    try app.connection_manager.onOpen(&ws);
    defer app.connection_manager.onClose(&ws, 1000, "");
    recorder.reset();

    var queue = try SendQueueType.init(app.memory_strategy.generalAllocator());
    defer queue.deinit();

    // A single message larger than the cap is a large snapshot, not a
    // backlog: it must reach the client instead of closing the connection.
    const payload = try allocator.alloc(u8, payload_len);
    defer allocator.free(payload);
    @memset(payload, 0xAB);

    const handle = try app.memory_strategy.acquireArenaDeferred();
    handle.retain();
    try queue.push(0, .{ .conn_id = ws.getConnId(), .data = payload, .arena = handle });
    handle.release();

    app.connection_manager.drainSendQueue(&queue, 0);

    try testing.expect(!queue.hasItems());
    try testing.expectEqual(@as(u64, 1), recorder.send_count.load(.monotonic));
    try testing.expectEqualSlices(u8, payload, recorder.bytes());
}

test "ConnectionManager: drain closes a connection whose group mixes an oversized entry with another" {
    const allocator = std.heap.smp_allocator;
    var app: AppTestContext = undefined;
    try app.init(allocator, "conn-mgr-drain-oversized-after-small", &.{});
    defer app.deinit();

    var sent_buf: [256]u8 = undefined;
    var recorder = helpers.SendRecorder.init(&sent_buf);
    var ws = createMockWebSocket(app.memory_strategy.generalAllocator());
    ws.test_send_observer = helpers.sendRecorderObserver;
    ws.test_send_observer_ctx = &recorder;
    try app.connection_manager.onOpen(&ws);
    defer app.connection_manager.onClose(&ws, 1000, "");
    recorder.reset();

    var queue = try SendQueueType.init(app.memory_strategy.generalAllocator());
    defer queue.deinit();

    // A subscription delta can land before its snapshot in the same pass, but an
    // oversized entry plus anything else is a backlog: the group is dropped and
    // the connection closed instead of concatenating a multi-MiB frame.
    const payload = try allocator.alloc(u8, max_pending_group_bytes + 1);
    defer allocator.free(payload);
    @memset(payload, 0xAB);

    const handle = try app.memory_strategy.acquireArenaDeferred();
    const small = try handle.allocator().dupe(u8, "sm");
    handle.retain();
    try queue.push(0, .{ .conn_id = ws.getConnId(), .data = small, .arena = handle });
    handle.retain();
    try queue.push(0, .{ .conn_id = ws.getConnId(), .data = payload, .arena = handle });
    handle.release();

    app.connection_manager.drainSendQueue(&queue, 0);

    try testing.expect(!queue.hasItems());
    try testing.expectEqual(@as(u64, 1), recorder.send_count.load(.monotonic));
    const sent = recorder.bytes();
    try testing.expect(std.mem.indexOf(u8, sent, "BACKPRESSURE_LIMIT") != null);
    try testing.expect(std.mem.indexOf(u8, sent, "sm") == null);
}

test "ConnectionManager: drain closes a connection with repeated oversized entries" {
    const allocator = std.heap.smp_allocator;
    var app: AppTestContext = undefined;
    try app.init(allocator, "conn-mgr-drain-repeated-oversized", &.{});
    defer app.deinit();

    var sent_buf: [256]u8 = undefined;
    var recorder = helpers.SendRecorder.init(&sent_buf);
    var ws = createMockWebSocket(app.memory_strategy.generalAllocator());
    ws.test_send_observer = helpers.sendRecorderObserver;
    ws.test_send_observer_ctx = &recorder;
    try app.connection_manager.onOpen(&ws);
    defer app.connection_manager.onClose(&ws, 1000, "");
    recorder.reset();

    var queue = try SendQueueType.init(app.memory_strategy.generalAllocator());
    defer queue.deinit();

    // Two oversized entries must not slip through the cap as a single-message
    // exemption: the second one makes the group a backlog.
    const payload = try allocator.alloc(u8, max_pending_group_bytes + 1);
    defer allocator.free(payload);
    @memset(payload, 0xAB);

    const handle = try app.memory_strategy.acquireArenaDeferred();
    for (0..2) |_| {
        handle.retain();
        try queue.push(0, .{ .conn_id = ws.getConnId(), .data = payload, .arena = handle });
    }
    handle.release();

    app.connection_manager.drainSendQueue(&queue, 0);

    try testing.expect(!queue.hasItems());
    try testing.expectEqual(@as(u64, 1), recorder.send_count.load(.monotonic));
    try testing.expect(std.mem.indexOf(u8, recorder.bytes(), "BACKPRESSURE_LIMIT") != null);
}

test "ConnectionManager: token sweep expires JWT sessions but preserves anonymous sessions" {
    var app: AppTestContext = undefined;
    try app.init(std.heap.smp_allocator, "conn-mgr-token-expiry", &.{});
    defer app.deinit();

    var sent_buf: [256]u8 = undefined;
    var recorder = helpers.SendRecorder.init(&sent_buf);
    var ws = createMockWebSocket(app.memory_strategy.generalAllocator());
    ws.test_send_observer = helpers.sendRecorderObserver;
    ws.test_send_observer_ctx = &recorder;
    try app.connection_manager.onOpen(&ws);
    defer app.connection_manager.onClose(&ws, 1000, "");
    const conn = try app.connection_manager.acquireConnection(ws.getConnId());
    defer app.releaseConnection(conn);
    const session = if (conn.session) |*session| session else return error.MissingSession;

    recorder.reset();
    app.connection_manager.token_grace_period_seconds = 30;
    session.token_expires_at = std.Io.Clock.real.now(std.testing.io).toSeconds();
    session.is_anonymous = true;
    app.connection_manager.sweepExpiredTokens(0);
    try testing.expectEqual(@as(u64, 0), recorder.send_count.load(.monotonic));

    session.is_anonymous = false;
    app.connection_manager.sweepExpiredTokens(0);
    try testing.expectEqual(@as(u64, 1), recorder.send_count.load(.monotonic));
    const notification = try helpers.parseResponse(std.heap.smp_allocator, recorder.bytes());
    defer if (notification.code) |code| std.heap.smp_allocator.free(code);
    try testing.expectEqual(@as(u8, 1), @backingInt(notification.resp_type));
    var notification_reader: std.Io.Reader = .fixed(recorder.bytes());
    const notification_map = try msgpack.decode(std.heap.smp_allocator, &notification_reader);
    defer notification_map.free(std.heap.smp_allocator);
    try testing.expect((try notification_map.mapGet("id")) == null);

    app.connection_manager.sweepExpiredTokens(0);
    try testing.expectEqual(@as(u64, 1), recorder.send_count.load(.monotonic));

    app.connection_manager.token_grace_period_seconds = 0;
    recorder.reset();
    app.connection_manager.sweepExpiredTokens(0);
    try testing.expectEqual(@as(u64, 1), recorder.send_count.load(.monotonic));
    const terminal = try helpers.parseResponse(std.heap.smp_allocator, recorder.bytes());
    defer if (terminal.code) |code| std.heap.smp_allocator.free(code);
    try testing.expectEqual(MessageType.server_disconnect, terminal.resp_type);
    try testing.expectEqualStrings("TOKEN_EXPIRED", terminal.code.?);
}

test "ConnectionManager: generated IDs are unique under concurrent opens" {
    const allocator = std.heap.smp_allocator;
    var app: AppTestContext = undefined;
    try app.init(allocator, "conn-property-unique-ids", &.{});
    defer app.deinit();

    const gpa = app.memory_strategy.generalAllocator();
    const num_threads = 6;
    const opens_per_thread = 20;
    const expected_count = num_threads * opens_per_thread;
    var ids: [expected_count]u64 = undefined;

    const ThreadContext = struct {
        app: *AppTestContext,
        allocator: std.mem.Allocator,
        ids: []u64,
        offset: usize,
        count: usize,
        failure: ?anyerror = null,

        fn run(ctx: *@This()) void {
            runInternal(ctx) catch |err| {
                std.log.err("connection id property failed: {}", .{err});
                ctx.failure = err;
            };
        }

        fn runInternal(ctx: *@This()) !void {
            var i: usize = 0;
            while (i < ctx.count) : (i += 1) {
                var ws = helpers.createMockWebSocket(ctx.allocator);
                ws.loop_id = @intCast((ctx.offset + i) % 4);
                try ctx.app.connection_manager.onOpen(&ws);
                ctx.ids[ctx.offset + i] = ws.getConnId();
                ctx.app.connection_manager.onClose(&ws, 1000, "");
            }
        }
    };

    var contexts: [num_threads]ThreadContext = undefined;
    var threads: [num_threads]std.Thread = undefined;

    for (&contexts, 0..) |*ctx, idx| {
        ctx.* = .{
            .app = &app,
            .allocator = gpa,
            .ids = ids[0..],
            .offset = idx * opens_per_thread,
            .count = opens_per_thread,
        };
        threads[idx] = try std.Thread.spawn(.{}, ThreadContext.run, .{ctx});
    }

    for (threads) |thread| {
        thread.join();
    }

    for (contexts) |ctx| {
        if (ctx.failure) |err| return err;
    }

    var seen = std.AutoHashMap(u64, void).init(allocator);
    defer seen.deinit();

    for (ids) |id| {
        try testing.expect(!seen.contains(id));
        try seen.put(id, {});
    }

    try testing.expectEqual(@as(usize, expected_count), seen.count());
    try testing.expectEqual(@as(usize, 0), connectionCount(&app));
}

test "ConnectionManager: sendToConnection queues on the owning loop" {
    var app: AppTestContext = undefined;
    try app.init(std.heap.smp_allocator, "conn-mgr-send-route", &.{});
    defer app.deinit();

    var sent_buf: [64]u8 = undefined;
    var recorder = helpers.SendRecorder.init(&sent_buf);
    var ws = createMockWebSocket(app.memory_strategy.generalAllocator());
    ws.loop_id = 1;
    ws.test_send_observer = helpers.sendRecorderObserver;
    ws.test_send_observer_ctx = &recorder;
    try app.connection_manager.onOpen(&ws);
    defer app.connection_manager.onClose(&ws, 1000, "");
    recorder.reset();

    app.connection_manager.sendToConnection(ws.getConnId(), "hello");

    // Nothing is sent inline, and the other loop's queue stays empty.
    try testing.expectEqual(@as(u64, 0), recorder.send_count.load(.monotonic));
    const send_queue = &(app.test_context.send_queue orelse return error.TestExpectedValue);
    try testing.expect(send_queue.popFrom(0) == null);

    // No wake registry is wired in tests: a missing reactor must not crash a send.
    const entry = send_queue.popFrom(1) orelse return error.TestExpectedValue;
    defer entry.deinit();
    try testing.expectEqual(ws.getConnId(), entry.conn_id);
    try testing.expectEqualStrings("hello", entry.data);
}

test "ConnectionManager: token sweep only touches its own loop" {
    var app: AppTestContext = undefined;
    try app.init(std.heap.smp_allocator, "conn-mgr-sweep-shard", &.{});
    defer app.deinit();

    var buf0: [256]u8 = undefined;
    var buf1: [256]u8 = undefined;
    var recorder0 = helpers.SendRecorder.init(&buf0);
    var recorder1 = helpers.SendRecorder.init(&buf1);
    var ws0 = createMockWebSocket(app.memory_strategy.generalAllocator());
    var ws1 = createMockWebSocket(app.memory_strategy.generalAllocator());
    ws0.test_send_observer = helpers.sendRecorderObserver;
    ws0.test_send_observer_ctx = &recorder0;
    ws1.loop_id = 1;
    ws1.test_send_observer = helpers.sendRecorderObserver;
    ws1.test_send_observer_ctx = &recorder1;
    try app.connection_manager.onOpen(&ws0);
    defer app.connection_manager.onClose(&ws0, 1000, "");
    try app.connection_manager.onOpen(&ws1);
    defer app.connection_manager.onClose(&ws1, 1000, "");

    const now = std.Io.Clock.real.now(std.testing.io).toSeconds();
    const conn0 = try app.connection_manager.acquireConnection(ws0.getConnId());
    defer app.releaseConnection(conn0);
    (conn0.session orelse return error.MissingSession).token_expires_at = now;
    const conn1 = try app.connection_manager.acquireConnection(ws1.getConnId());
    defer app.releaseConnection(conn1);
    (conn1.session orelse return error.MissingSession).token_expires_at = now;

    recorder0.reset();
    recorder1.reset();
    app.connection_manager.token_grace_period_seconds = 0;
    app.connection_manager.sweepExpiredTokens(1);

    // Zero grace sends the expiry notification and the disconnect, both to the
    // loop that owns the connection and never to the other one.
    try testing.expectEqual(@as(u64, 0), recorder0.send_count.load(.monotonic));
    try testing.expectEqual(@as(u64, 2), recorder1.send_count.load(.monotonic));

    // The untouched shard expires on its own sweep.
    app.connection_manager.sweepExpiredTokens(0);
    try testing.expectEqual(@as(u64, 2), recorder0.send_count.load(.monotonic));
}

test "ConnectionManager: global connection cap holds under concurrent cross-loop opens" {
    const allocator = std.heap.smp_allocator;
    var app: AppTestContext = undefined;
    try app.init(allocator, "conn-mgr-global-cap-shards", &.{});
    defer app.deinit();

    const gpa = app.memory_strategy.generalAllocator();
    app.connection_manager.max_connections = 4;
    const attempt_count = 4;
    const ThreadCtx = struct {
        app: *AppTestContext,
        allocator: std.mem.Allocator,
        barrier: *std.atomic.Value(u32),
        loop_id: u8,
        sockets: [attempt_count]WebSocket = @splat(.{ .ws = null, .ssl = false }),
        accepted: [attempt_count]bool = @splat(false),
        failure: ?anyerror = null,

        fn run(ctx: *@This()) void {
            ctx.runInternal() catch |err| {
                std.log.err("global cap property failed: {}", .{err});
                ctx.failure = err;
            };
        }

        fn runInternal(ctx: *@This()) !void {
            _ = ctx.barrier.fetchAdd(1, .acq_rel);
            while (ctx.barrier.load(.acquire) < 4) std.atomic.spinLoopHint();

            for (0..attempt_count) |i| {
                var subject_buf: [32]u8 = undefined;
                const subject = try std.fmt.bufPrint(&subject_buf, "cap-subject-{d}-{d}", .{ ctx.loop_id, i });
                ctx.sockets[i] = helpers.createMockWebSocketWithExternalId(ctx.allocator, subject);
                ctx.sockets[i].loop_id = ctx.loop_id;
                try ctx.app.connection_manager.onOpen(&ctx.sockets[i]);
                if (ctx.app.connection_manager.acquireConnection(ctx.sockets[i].getConnId())) |conn| {
                    if (conn.release()) ctx.app.releaseConnection(conn);
                    ctx.accepted[i] = true;
                } else |_| {}
            }
        }

        fn cleanup(ctx: *@This()) void {
            for (0..attempt_count) |i| {
                if (ctx.accepted[i]) ctx.app.connection_manager.onClose(&ctx.sockets[i], 1000, "");
            }
        }
    };

    var barrier = std.atomic.Value(u32).init(0);
    var contexts: [4]ThreadCtx = undefined;
    var threads: [4]std.Thread = undefined;
    for (&contexts, 0..) |*ctx, loop| {
        ctx.* = .{ .app = &app, .allocator = gpa, .barrier = &barrier, .loop_id = @intCast(loop) };
        threads[loop] = try std.Thread.spawn(.{}, ThreadCtx.run, .{ctx});
    }
    for (threads) |t| t.join();
    defer for (&contexts) |*ctx| ctx.cleanup();
    for (contexts) |ctx| if (ctx.failure) |err| return err;

    try testing.expectEqual(@as(usize, 4), connectionCount(&app));
    var per_loop_total: usize = 0;
    for (0..4) |loop| {
        per_loop_total += app.connection_manager.countForLoop(@intCast(loop));
    }
    try testing.expectEqual(@as(usize, 4), per_loop_total);
}

test "ConnectionManager: per-subject cap holds under concurrent cross-loop opens" {
    const allocator = std.heap.smp_allocator;
    var app: AppTestContext = undefined;
    try app.init(allocator, "conn-mgr-subject-cap-shards", &.{});
    defer app.deinit();

    const gpa = app.memory_strategy.generalAllocator();
    app.connection_manager.max_connections_per_subject = 2;
    const attempt_count = 2;
    const ThreadCtx = struct {
        app: *AppTestContext,
        allocator: std.mem.Allocator,
        barrier: *std.atomic.Value(u32),
        loop_id: u8,
        sockets: [attempt_count]WebSocket = @splat(.{ .ws = null, .ssl = false }),
        accepted: [attempt_count]bool = @splat(false),
        failure: ?anyerror = null,

        fn run(ctx: *@This()) void {
            ctx.runInternal() catch |err| {
                std.log.err("subject cap property failed: {}", .{err});
                ctx.failure = err;
            };
        }

        fn runInternal(ctx: *@This()) !void {
            _ = ctx.barrier.fetchAdd(1, .acq_rel);
            while (ctx.barrier.load(.acquire) < 4) std.atomic.spinLoopHint();

            for (0..attempt_count) |i| {
                ctx.sockets[i] = helpers.createMockWebSocketWithExternalId(ctx.allocator, "cap-shared-subject");
                ctx.sockets[i].loop_id = ctx.loop_id;
                try ctx.app.connection_manager.onOpen(&ctx.sockets[i]);
                if (ctx.app.connection_manager.acquireConnection(ctx.sockets[i].getConnId())) |conn| {
                    if (conn.release()) ctx.app.releaseConnection(conn);
                    ctx.accepted[i] = true;
                } else |_| {}
            }
        }

        fn cleanup(ctx: *@This()) void {
            for (0..attempt_count) |i| {
                if (ctx.accepted[i]) ctx.app.connection_manager.onClose(&ctx.sockets[i], 1000, "");
            }
        }
    };

    var barrier = std.atomic.Value(u32).init(0);
    var contexts: [4]ThreadCtx = undefined;
    var threads: [4]std.Thread = undefined;
    for (&contexts, 0..) |*ctx, loop| {
        ctx.* = .{ .app = &app, .allocator = gpa, .barrier = &barrier, .loop_id = @intCast(loop) };
        threads[loop] = try std.Thread.spawn(.{}, ThreadCtx.run, .{ctx});
    }
    for (threads) |t| t.join();
    defer for (&contexts) |*ctx| ctx.cleanup();
    for (contexts) |ctx| if (ctx.failure) |err| return err;

    try testing.expectEqual(@as(usize, 2), connectionCount(&app));
    try testing.expectEqual(@as(?usize, 2), app.connection_manager.subject_connection_counts.get("cap-shared-subject"));
}

test "ConnectionManager: drain arena and concat buffer stay bounded" {
    var app: AppTestContext = undefined;
    try app.init(std.heap.smp_allocator, "conn-mgr-drain-limit", &.{});
    defer app.deinit();
    const manager = &app.connection_manager;
    const queue = &(app.test_context.send_queue orelse return error.TestExpectedValue);
    const limit = max_pending_group_bytes;

    var ws = createMockWebSocket(app.memory_strategy.generalAllocator());
    try manager.onOpen(&ws);
    defer manager.onClose(&ws, 1000, "");

    // Pre-grow both scratch buffers so the assertions would fail without their
    // respective cleanup safeguards.
    const arena_scratch = try manager.drain_arenas[0].allocator().alloc(u8, limit * 2);
    arena_scratch[0] = 1;
    try testing.expect(manager.drain_arenas[0].queryCapacity() > limit);
    try manager.drain_concat_buffers[0].ensureTotalCapacity(manager.allocator, limit * 2);
    try testing.expect(manager.drain_concat_buffers[0].capacity > limit);

    var capture: [64]u8 = undefined;
    var recorder = helpers.SendRecorder.init(&capture);
    const conn = try manager.acquireConnection(ws.getConnId());
    defer if (conn.release()) app.memory_strategy.releaseConnection(conn);
    conn.ws.test_send_observer = helpers.sendRecorderObserver;
    conn.ws.test_send_observer_ctx = &recorder;

    const handle = try app.memory_strategy.acquireArenaDeferred();
    const first = try handle.allocator().dupe(u8, &.{0xc0});
    const second = try handle.allocator().dupe(u8, &.{0xc0});
    handle.retain();
    try queue.push(0, .{ .conn_id = ws.getConnId(), .data = first, .arena = handle });
    handle.retain();
    try queue.push(0, .{ .conn_id = ws.getConnId(), .data = second, .arena = handle });
    handle.release();

    manager.drainSendQueue(queue, 0);
    try testing.expectEqual(@as(u64, 1), recorder.send_count.load(.monotonic));
    try testing.expectEqual(@as(usize, 2), recorder.bytes().len);
    try testing.expect(manager.drain_arenas[0].queryCapacity() <= limit);
    try testing.expect(manager.drain_concat_buffers[0].capacity <= limit);
}

test "ConnectionManager: drain groups reuse retained capacity" {
    var app: AppTestContext = undefined;
    try app.init(std.heap.smp_allocator, "conn-mgr-drain-scratch-retain", &.{});
    defer app.deinit();
    const manager = &app.connection_manager;
    const queue = &(app.test_context.send_queue orelse return error.TestExpectedValue);
    const gpa = app.memory_strategy.generalAllocator();

    var sockets: [4]WebSocket = undefined;
    for (&sockets) |*ws| {
        ws.* = createMockWebSocket(gpa);
        try manager.onOpen(ws);
    }
    defer for (&sockets) |*ws| manager.onClose(ws, 1000, "");

    const handle = try app.memory_strategy.acquireArenaDeferred();
    defer handle.release();
    const payload = try handle.allocator().dupe(u8, &.{0xc0});

    var capacity: usize = 0;
    for (0..2) |pass| {
        for (&sockets) |*ws| {
            handle.retain();
            try queue.push(0, .{ .conn_id = ws.getConnId(), .data = payload, .arena = handle });
        }
        manager.drainSendQueue(queue, 0);
        try testing.expect(!queue.hasItems());

        if (pass == 0) {
            capacity = manager.drain_scratches[0].groups.capacity();
            try testing.expect(capacity >= sockets.len);
        } else {
            try testing.expectEqual(capacity, manager.drain_scratches[0].groups.capacity());
        }
    }
}

test "ConnectionManager: drain scratch frees groups after a burst" {
    var app: AppTestContext = undefined;
    try app.init(std.heap.smp_allocator, "conn-mgr-drain-scratch-burst", &.{});
    defer app.deinit();
    const manager = &app.connection_manager;
    const queue = &(app.test_context.send_queue orelse return error.TestExpectedValue);
    const scratch = &manager.drain_scratches[0];

    manager.max_connections = 8;
    for (0..16) |i| {
        try scratch.groups.put(manager.allocator, i, .{});
    }
    try testing.expect(scratch.groups.capacity() >= 16);

    // An idle pass must drop capacity retained for the burst.
    manager.drainSendQueue(queue, 0);
    try testing.expectEqual(@as(usize, 0), scratch.groups.count());
    try testing.expectEqual(@as(usize, 0), scratch.groups.capacity());
}

test "ConnectionManager: synchronous close during send observer stays lifetime-safe" {
    var app: AppTestContext = undefined;
    try app.init(std.heap.smp_allocator, "conn-mgr-reentrant-close", &.{});
    defer app.deinit();
    const gpa = app.memory_strategy.generalAllocator();
    const queue = &(app.test_context.send_queue orelse return error.TestExpectedValue);

    const ReentrantClose = struct {
        app: *AppTestContext,
        ws: *WebSocket,
        fired: bool = false,

        fn observer(ctx: ?*anyopaque, _: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx orelse return));
            if (self.fired) return;
            self.fired = true;
            var copy = self.ws.*;
            self.ws.setConnection(null);
            self.app.connection_manager.onClose(&copy, 1000, "");
        }
    };

    // Ping path: onMessage holds its own ref while the observer closes the map entry.
    var ping_ws = createMockWebSocket(gpa);
    try app.connection_manager.onOpen(&ping_ws);
    defer app.connection_manager.onClose(&ping_ws, 1000, "");
    var ping_close: ReentrantClose = .{ .app = &app, .ws = &ping_ws };
    ping_ws.test_send_observer = ReentrantClose.observer;
    ping_ws.test_send_observer_ctx = &ping_close;
    const ping_conn = try app.connection_manager.acquireConnection(ping_ws.getConnId());
    defer if (ping_conn.release()) app.memory_strategy.releaseConnection(ping_conn);
    ping_conn.ws.test_send_observer = ReentrantClose.observer;
    ping_conn.ws.test_send_observer_ctx = &ping_close;

    const ping = [_]u8{ 0x92, @backingInt(MessageType.ping), 7 };
    app.connection_manager.onMessage(&ping_ws, &ping, .binary);
    try testing.expect(ping_close.fired);
    try testing.expectEqual(@as(usize, 0), connectionCount(&app));
    try testing.expectError(error.ConnectionNotFound, app.connection_manager.acquireConnection(ping_ws.getConnId()));

    // Drain path: drainSendQueue holds its own ref while the observer closes.
    var drain_ws = createMockWebSocket(gpa);
    try app.connection_manager.onOpen(&drain_ws);
    defer app.connection_manager.onClose(&drain_ws, 1000, "");
    var drain_close: ReentrantClose = .{ .app = &app, .ws = &drain_ws };
    drain_ws.test_send_observer = ReentrantClose.observer;
    drain_ws.test_send_observer_ctx = &drain_close;
    const drain_conn = try app.connection_manager.acquireConnection(drain_ws.getConnId());
    defer if (drain_conn.release()) app.memory_strategy.releaseConnection(drain_conn);
    drain_conn.ws.test_send_observer = ReentrantClose.observer;
    drain_conn.ws.test_send_observer_ctx = &drain_close;

    const handle = try app.memory_strategy.acquireArenaDeferred();
    const payload = try handle.allocator().dupe(u8, &.{0xc0});
    handle.retain();
    try queue.push(0, .{ .conn_id = drain_ws.getConnId(), .data = payload, .arena = handle });
    handle.release();
    app.connection_manager.drainSendQueue(queue, 0);
    try testing.expect(drain_close.fired);
    try testing.expectEqual(@as(usize, 0), connectionCount(&app));
    try testing.expectError(error.ConnectionNotFound, app.connection_manager.acquireConnection(drain_ws.getConnId()));
}
