const std = @import("std");

const ath = @import("../app_test_helpers.zig");
const mpth = @import("../msgpack_test_helpers.zig");
const msgpack = @import("../msgpack_utils.zig");
const schema_parse = @import("../schema/parse.zig");
const typed_doc_id = @import("../typed/doc_id.zig");
const RequestContext = @import("../connection/request_context.zig").RequestContext;
const SendQueueType = @import("../connection/send_queue.zig").SendQueue;
const WebSocket = @import("../uwebsockets_wrapper.zig").WebSocket;
const MessageType = @import("../wire/message_type.zig").MessageType;

const Allocator = std.mem.Allocator;
const testing = std.testing;

const loop_count = 4;
const worker_count = 4;
const callers_per_loop = 4;
const target_calls = 100;

const schema_json =
    \\{"version":"1.0.0","store":{},"actions":{
    \\  "checkout":{
    \\    "params":{"cart_id":{"type":"string"}},
    \\    "required":["cart_id"],
    \\    "returns":{"order_id":{"type":"string"}}
    \\  }}
    \\}
;

fn nowNs() u64 {
    return @intCast(std.Io.Clock.awake.now(testing.io).toNanoseconds());
}

fn msToNs(ms: u64) u64 {
    return ms * std.time.ns_per_ms;
}

fn integer(payload: msgpack.Payload) !u64 {
    return switch (payload) {
        .uint => |v| v,
        .int => |v| @intCast(v),
        else => error.TestUnexpectedResult,
    };
}

fn decodeStream(
    allocator: Allocator,
    data: []const u8,
    errors: *usize,
    context: anytype,
    comptime on_payload: fn (@TypeOf(context), msgpack.Payload) anyerror!void,
) void {
    var reader: std.Io.Reader = .fixed(data);
    while (reader.seek < data.len) {
        const decoded = msgpack.decodeConsumed(allocator, &reader) catch {
            errors.* += 1;
            return;
        };
        on_payload(context, decoded.payload) catch {
            decoded.payload.free(allocator);
            errors.* += 1;
            return;
        };
        decoded.payload.free(allocator);
    }
}

fn openOnLoop(
    app: *ath.AppTestContext,
    loop_id: u8,
    external_id: []const u8,
    gpa: Allocator,
) !*WebSocket {
    const ws = try gpa.create(WebSocket);
    errdefer gpa.destroy(ws);
    ws.* = ath.createMockWebSocketWithExternalId(gpa, external_id);
    ws.loop_id = loop_id;
    app.connection_manager.onOpen(ws) catch |err| {
        if (ws.session) |*s| s.deinit(gpa);
        gpa.destroy(ws);
        return err;
    };
    return ws;
}

fn closeOnLoop(app: *ath.AppTestContext, ws: *WebSocket, gpa: Allocator) void {
    app.connection_manager.onClose(ws, 1000, "");
    if (ws.session) |*s| s.deinit(gpa);
    gpa.destroy(ws);
}

fn attachObserver(
    app: *ath.AppTestContext,
    conn_id: u64,
    observer: ?*const fn (?*anyopaque, []const u8) void,
    ctx: ?*anyopaque,
) !void {
    const conn = try app.connection_manager.acquireConnection(conn_id);
    defer if (conn.release()) app.releaseConnection(conn);
    conn.ws.test_send_observer = observer orelse null;
    conn.ws.test_send_observer_ctx = ctx orelse null;
}

fn requestCtx(conn: anytype, loop_id: u8, external_user_id: ?[]const u8) RequestContext {
    return .{
        .conn_id = conn.id,
        .loop_id = loop_id,
        .user_doc_id = conn.user_doc_id,
        .external_user_id = external_user_id,
        .session_claims = conn.getSessionClaimsPtr(),
        .store_namespace = conn.getStoreNamespace(),
        .store_namespace_id = conn.namespace_id,
        .presence_namespace = conn.getPresenceNamespace(),
        .presence_namespace_id = conn.presence_namespace_id,
    };
}

/// Wire-format ActionReply frame: `[0x32, 0, execId, ok, payload]`.
fn encodeActionReplyFrame(
    allocator: Allocator,
    exec_id: u64,
    ok: bool,
    payload: *const msgpack.Payload,
) ![]const u8 {
    var output: std.Io.Writer.Allocating = .init(allocator);
    errdefer output.deinit();
    const writer = &output.writer;
    try msgpack.encodeArrayHeader(writer, 5);
    try writer.writeByte(@backingInt(MessageType.action_reply));
    try msgpack.encode(msgpack.Payload.uintToPayload(0), writer);
    try msgpack.encode(msgpack.Payload.uintToPayload(exec_id), writer);
    try writer.writeByte(if (ok) 0xc3 else 0xc2);
    try msgpack.encode(payload.*, writer);
    return output.toOwnedSlice();
}

fn makeParams(allocator: Allocator) !msgpack.Payload {
    return .{ .arr = try allocator.dupe(msgpack.Payload, &.{
        msgpack.Payload.uintToPayload(0),
        try msgpack.Payload.strToPayload("cart-1", allocator),
    }) };
}

fn freeParams(allocator: Allocator, params: *const msgpack.Payload) void {
    allocator.free(params.arr);
}

const WorkerObs = struct {
    app: *ath.AppTestContext,
    gpa: Allocator,
    conn_id: u64,
    exec_ids: std.ArrayList(u64) = .empty,
    decode_errors: usize = 0,
    forwarded: usize = 0,
};

fn observeWorkerPayload(ctx: *WorkerObs, payload: msgpack.Payload) !void {
    if (payload == .arr and payload.arr.len >= 2 and
        payload.arr[0].uint == @backingInt(MessageType.action_forward))
    {
        try ctx.exec_ids.append(ctx.gpa, try integer(payload.arr[1]));
    }
}

fn workerObserver(raw: ?*anyopaque, data: []const u8) void {
    const ctx: *WorkerObs = @ptrCast(@alignCast(raw orelse return));
    decodeStream(ctx.gpa, data, &ctx.decode_errors, ctx, observeWorkerPayload);
}

const WorkerSlot = struct {
    ws: *WebSocket,
    obs: *WorkerObs,
    churn: bool,
};

const CallerObs = struct {
    gpa: Allocator,
    responses: usize = 0,
    decode_errors: usize = 0,
};

fn observeCallerPayload(ctx: *CallerObs, payload: msgpack.Payload) !void {
    switch (payload) {
        .arr => |items| {
            if (items.len > 0 and
                (items[0].uint == @backingInt(MessageType.action_reply) or
                    items[0].uint == @backingInt(MessageType.@"error")))
            {
                ctx.responses += 1;
            }
        },
        .map => {
            const tag_val = (try mpth.getMapValue(payload, "type")) orelse return;
            const tag = try integer(tag_val);
            if (tag == @backingInt(MessageType.ok) or tag == @backingInt(MessageType.@"error")) {
                ctx.responses += 1;
            }
        },
        else => {},
    }
}

fn callerObserver(raw: ?*anyopaque, data: []const u8) void {
    const ctx: *CallerObs = @ptrCast(@alignCast(raw orelse return));
    decodeStream(ctx.gpa, data, &ctx.decode_errors, ctx, observeCallerPayload);
}

const LoopCtx = struct {
    app: *ath.AppTestContext,
    sq: *SendQueueType,
    loop_id: u8,
    stop: *const std.atomic.Value(bool),
    deadline_ns: u64,
    workers_ready: *std.atomic.Value(u32),
    scope_namespace_id: i64,
    scope_user_doc_id: typed_doc_id.DocId,
    calls_started: usize = 0,
    call_errors: usize = 0,
    responses: usize = 0,
    decode_errors: usize = 0,
};

fn workerLoopFn(ctx: *LoopCtx) void {
    const app = ctx.app;
    const gpa = app.memory_strategy.generalAllocator();
    var slots: [worker_count]WorkerSlot = undefined;
    var obs: [worker_count]*WorkerObs = undefined;
    for (0..worker_count) |i| {
        const ws = openOnLoop(app, 0, "service:worker", gpa) catch return;
        const conn_id = ws.getConnId();
        const conn = app.connection_manager.acquireConnection(conn_id) catch {
            closeOnLoop(app, ws, gpa);
            return;
        };
        ath.setStoreScopeForNamespace(conn, "public", ctx.scope_namespace_id, ctx.scope_user_doc_id) catch {
            if (conn.release()) app.releaseConnection(conn);
            closeOnLoop(app, ws, gpa);
            return;
        };
        const o = tryCreateObs(gpa, app, conn_id) catch {
            if (conn.release()) app.releaseConnection(conn);
            closeOnLoop(app, ws, gpa);
            return;
        };
        obs[i] = o;
        attachObserver(app, conn_id, workerObserver, o) catch {
            if (conn.release()) app.releaseConnection(conn);
            closeOnLoop(app, ws, gpa);
            app.memory_strategy.generalAllocator().destroy(o);
            return;
        };
        app.actions_service.register(requestCtx(conn, 0, "service:worker"), &.{0}, null) catch {
            if (conn.release()) app.releaseConnection(conn);
            closeOnLoop(app, ws, gpa);
            app.memory_strategy.generalAllocator().destroy(o);
            return;
        };
        slots[i] = .{ .ws = ws, .obs = o, .churn = i >= 2 };
        if (conn.release()) app.releaseConnection(conn);
    }
    ctx.workers_ready.store(worker_count, .release);

    var iter: usize = 0;
    while (!ctx.stop.load(.acquire) and nowNs() < ctx.deadline_ns) : (iter += 1) {
        app.actions_service.flushOutbox();
        app.connection_manager.drainSendQueue(ctx.sq, 0);

        for (0..worker_count) |i| {
            const o = obs[i];
            var processed: usize = 0;
            while (o.exec_ids.items.len > 0 and processed < 16) {
                const exec_id = o.exec_ids.orderedRemove(0);
                processed += 1;
                const payload = makeParams(gpa) catch |err| {
                    std.log.debug("worker makeParams: {s}", .{@errorName(err)});
                    break;
                };
                defer freeParams(gpa, &payload);
                const frame = encodeActionReplyFrame(gpa, exec_id, true, &payload) catch |err| {
                    std.log.debug("worker encodeReply: {s}", .{@errorName(err)});
                    break;
                };
                defer gpa.free(frame);
                // Callers live on loops 1..3, so dispatches are always cross-loop.
                app.actions_service.onWorkerReply(slots[i].obs.conn_id, exec_id, true, &payload, frame);
                o.forwarded += 1;
            }
            ctx.decode_errors += o.decode_errors;
            o.decode_errors = 0;
            o.forwarded = 0;
        }

        // Periodically drop/re-register two workers to drive cross-loop
        // `worker_disconnected` events while calls are in flight.
        if (iter > 0 and iter % 80 == 0) {
            for (0..worker_count) |i| {
                if (!slots[i].churn) continue;
                closeOnLoop(app, slots[i].ws, gpa);
                gpa.destroy(slots[i].obs);
                const ws = openOnLoop(app, 0, "service:worker", gpa) catch |err| {
                    std.log.debug("worker reopen: {s}", .{@errorName(err)});
                    continue;
                };
                const conn_id = ws.getConnId();
                const conn = app.connection_manager.acquireConnection(conn_id) catch {
                    closeOnLoop(app, ws, gpa);
                    continue;
                };
                ath.setStoreScopeForNamespace(conn, "public", ctx.scope_namespace_id, ctx.scope_user_doc_id) catch {
                    if (conn.release()) app.releaseConnection(conn);
                    closeOnLoop(app, ws, gpa);
                    continue;
                };
                const o = tryCreateObs(gpa, app, conn_id) catch {
                    if (conn.release()) app.releaseConnection(conn);
                    closeOnLoop(app, ws, gpa);
                    continue;
                };
                attachObserver(app, conn_id, workerObserver, o) catch {
                    if (conn.release()) app.releaseConnection(conn);
                    closeOnLoop(app, ws, gpa);
                    gpa.destroy(o);
                    continue;
                };
                app.actions_service.register(requestCtx(conn, 0, "service:worker"), &.{0}, null) catch {
                    if (conn.release()) app.releaseConnection(conn);
                    closeOnLoop(app, ws, gpa);
                    gpa.destroy(o);
                    continue;
                };
                if (conn.release()) app.releaseConnection(conn);
                obs[i] = o;
                slots[i] = .{ .ws = ws, .obs = o, .churn = true };
            }
        }
    }
    for (0..worker_count) |i| {
        closeOnLoop(app, slots[i].ws, gpa);
        gpa.destroy(obs[i]);
    }
}

fn tryCreateObs(gpa: Allocator, app: *ath.AppTestContext, conn_id: u64) !*WorkerObs {
    const o = try gpa.create(WorkerObs);
    o.* = .{ .app = app, .gpa = gpa, .conn_id = conn_id };
    return o;
}

fn callerLoopFn(ctx: *LoopCtx) void {
    const app = ctx.app;
    const gpa = app.memory_strategy.generalAllocator();
    while (ctx.workers_ready.load(.acquire) < worker_count and !ctx.stop.load(.acquire)) {
        std.Thread.yield() catch |err| std.debug.assert(err == error.SystemCannotYield);
    }

    var caller_obs: [callers_per_loop]*CallerObs = undefined;
    var caller_ws: [callers_per_loop]*WebSocket = undefined;
    var caller_ids: [callers_per_loop]u64 = undefined;
    for (0..callers_per_loop) |i| {
        const ws = openOnLoop(app, ctx.loop_id, "tsan-caller", gpa) catch return;
        const conn_id = ws.getConnId();
        const conn = app.connection_manager.acquireConnection(conn_id) catch {
            closeOnLoop(app, ws, gpa);
            return;
        };
        ath.setStoreScopeForNamespace(conn, "public", ctx.scope_namespace_id, ctx.scope_user_doc_id) catch {
            if (conn.release()) app.releaseConnection(conn);
            closeOnLoop(app, ws, gpa);
            return;
        };
        const o = gpa.create(CallerObs) catch {
            if (conn.release()) app.releaseConnection(conn);
            closeOnLoop(app, ws, gpa);
            return;
        };
        o.* = .{ .gpa = gpa };
        attachObserver(app, conn_id, callerObserver, o) catch {
            if (conn.release()) app.releaseConnection(conn);
            closeOnLoop(app, ws, gpa);
            gpa.destroy(o);
            return;
        };
        caller_obs[i] = o;
        caller_ws[i] = ws;
        caller_ids[i] = conn_id;
        if (conn.release()) app.releaseConnection(conn);
    }

    var req_id: u64 = @as(u64, ctx.loop_id) * 1_000_000;
    while (ctx.calls_started < target_calls and !ctx.stop.load(.acquire) and nowNs() < ctx.deadline_ns) {
        app.connection_manager.drainSendQueue(ctx.sq, ctx.loop_id);
        for (0..callers_per_loop) |i| {
            if (ctx.calls_started >= target_calls) break;
            const conn = app.connection_manager.acquireConnection(caller_ids[i]) catch |err| {
                std.log.debug("acquire caller: {s}", .{@errorName(err)});
                continue;
            };
            defer if (conn.release()) app.releaseConnection(conn);
            var params = makeParams(gpa) catch |err| {
                std.log.debug("caller makeParams: {s}", .{@errorName(err)});
                continue;
            };
            defer freeParams(gpa, &params);
            req_id += 1;
            _ = app.actions_service.call(requestCtx(conn, ctx.loop_id, null), req_id, 0, &params, null) catch |err| {
                std.log.debug("action call: {s}", .{@errorName(err)});
                ctx.call_errors += 1;
                continue;
            };
            ctx.calls_started += 1;
            if (ctx.calls_started % 11 == 0) {
                // Caller scope invalidation must run on this caller's loop.
                app.actions_service.invalidateScope(caller_ids[i], .store);
            }
        }
        for (caller_obs) |o| {
            ctx.responses += o.responses;
            ctx.decode_errors += o.decode_errors;
            o.responses = 0;
            o.decode_errors = 0;
        }
    }
    for (caller_obs) |o| {
        ctx.responses += o.responses;
        ctx.decode_errors += o.decode_errors;
        o.responses = 0;
        o.decode_errors = 0;
    }
    // Bounded settle: worker replies and scope-invalidation errors can still be
    // in flight on other loops when the last call is issued.
    const settle_deadline = nowNs() + msToNs(5_000);
    while (ctx.responses < target_calls and !ctx.stop.load(.acquire) and nowNs() < settle_deadline) {
        app.connection_manager.drainSendQueue(ctx.sq, ctx.loop_id);
        for (caller_obs) |o| {
            ctx.responses += o.responses;
            ctx.decode_errors += o.decode_errors;
            o.responses = 0;
            o.decode_errors = 0;
        }
    }
    for (0..callers_per_loop) |i| {
        closeOnLoop(app, caller_ws[i], gpa);
        gpa.destroy(caller_obs[i]);
    }
}

test "thread safety: cross-loop action events and scope invalidation settle at most once" {
    const allocator = std.heap.smp_allocator;
    const schema = try schema_parse.initFromJson(allocator, schema_json);
    // AppTestContext.deinit() owns and frees `schema`.

    var app: ath.AppTestContext = undefined;
    try app.initWithSchemaAndOptions(allocator, "actions_thread_safety", schema, .{
        .in_memory = false,
        .reader_pool_size = 1,
    });
    defer app.deinit();

    const scope = try app.resolveStoreScopeForTest("public", "tsan-actions-seed");
    const sq = if (app.test_context.send_queue) |*q| q else return error.TestExpectedValue;
    const gpa = app.memory_strategy.generalAllocator();

    var stop = std.atomic.Value(bool).init(false);
    var workers_ready = std.atomic.Value(u32).init(0);
    const deadline_ns = nowNs() + msToNs(60_000);
    var ctxs: [loop_count]LoopCtx = undefined;
    var threads: [loop_count]std.Thread = undefined;
    var spawned: usize = 0;
    defer {
        stop.store(true, .release);
        for (threads[0..spawned]) |t| t.join();
    }

    ctxs[0] = .{
        .app = &app,
        .sq = sq,
        .loop_id = 0,
        .stop = &stop,
        .deadline_ns = deadline_ns,
        .workers_ready = &workers_ready,
        .scope_namespace_id = scope.namespace_id,
        .scope_user_doc_id = scope.user_doc_id,
    };
    threads[spawned] = try std.Thread.spawn(.{}, workerLoopFn, .{&ctxs[0]});
    spawned += 1;
    for (1..loop_count) |l| {
        ctxs[l] = .{
            .app = &app,
            .sq = sq,
            .loop_id = @intCast(l),
            .stop = &stop,
            .deadline_ns = deadline_ns,
            .workers_ready = &workers_ready,
            .scope_namespace_id = scope.namespace_id,
            .scope_user_doc_id = scope.user_doc_id,
        };
        threads[spawned] = try std.Thread.spawn(.{}, callerLoopFn, .{&ctxs[l]});
        spawned += 1;
    }
    for (threads[1..spawned]) |t| t.join();
    stop.store(true, .release);
    threads[0].join();
    spawned = 0;

    var calls: usize = 0;
    var responses: usize = 0;
    var errors: usize = 0;
    for (ctxs) |c| {
        calls += c.calls_started;
        responses += c.responses;
        errors += c.call_errors + c.decode_errors;
    }
    try testing.expect(calls >= 200);
    try testing.expectEqual(calls, responses);
    try testing.expectEqual(@as(usize, 0), errors);

    // After all loop threads are joined, caller pending tables must be empty.
    for (1..loop_count) |l| {
        var it = app.actions_service.tables[l].counts.iterator();
        while (it.next()) |entry| {
            try testing.expectEqual(@as(usize, 0), entry.value_ptr.*);
        }
    }
    _ = gpa;
}
