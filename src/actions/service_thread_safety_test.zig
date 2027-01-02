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
const clean_round_calls = 10;

const schema_json =
    \\{"version":"1.0.0","store":{},"actions":{
    \\  "checkout":{
    \\    "params":{"cart_id":{"type":"string"}},
    \\    "required":["cart_id"],
    \\    "returns":{"order_id":{"type":"string"}}
    \\  }}
    \\}
;

const allowed_error_codes = [_][]const u8{
    "NO_ACTION_WORKER",
    "WORKER_DISCONNECTED",
    "ACTION_TIMEOUT",
    "REQUEST_SUPERSEDED",
};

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

fn makeParams(allocator: Allocator, cart_id: []const u8) !msgpack.Payload {
    return .{ .arr = try allocator.dupe(msgpack.Payload, &.{
        msgpack.Payload.uintToPayload(0),
        try msgpack.Payload.strToPayload(cart_id, allocator),
    }) };
}

fn freeParams(allocator: Allocator, params: *const msgpack.Payload) void {
    var mutable = params.*;
    mutable.free(allocator);
}

fn isAllowedErrorCode(code: []const u8) bool {
    for (allowed_error_codes) |allowed| {
        if (std.mem.eql(u8, code, allowed)) return true;
    }
    return false;
}

const ExecTask = struct {
    exec_id: u64,
    cart_id: []u8,
};

const WorkerObs = struct {
    app: *ath.AppTestContext,
    gpa: Allocator,
    conn_id: u64,
    exec_tasks: std.ArrayList(ExecTask) = .empty,
    decode_errors: usize = 0,
    forwarded: usize = 0,
};

fn observeWorkerPayload(ctx: *WorkerObs, payload: msgpack.Payload) !void {
    if (payload == .arr and payload.arr.len > 4 and
        payload.arr[0].uint == @backingInt(MessageType.action_forward))
    {
        const exec_id = try integer(payload.arr[1]);
        const params = payload.arr[4];
        if (params != .arr or params.arr.len < 2 or params.arr[1] != .str) return;
        const cart_id = try ctx.gpa.dupe(u8, params.arr[1].str.value());
        errdefer ctx.gpa.free(cart_id);
        try ctx.exec_tasks.append(ctx.gpa, .{ .exec_id = exec_id, .cart_id = cart_id });
    }
}

fn workerObserver(raw: ?*anyopaque, data: []const u8) void {
    const ctx: *WorkerObs = @ptrCast(@alignCast(raw orelse return));
    decodeStream(ctx.gpa, data, &ctx.decode_errors, ctx, observeWorkerPayload);
}

const WorkerSlot = struct {
    ws: ?*WebSocket = null,
    obs: ?*WorkerObs = null,
    churn: bool = false,
};

const CallerObs = struct {
    gpa: Allocator,
    outstanding: std.AutoHashMap(u64, void),
    responses: usize = 0,
    decode_errors: usize = 0,
    match_errors: usize = 0,
    unexpected_errors: usize = 0,
    clean_round_active: bool = false,
    clean_round_ok: usize = 0,
    clean_round_bad: usize = 0,
};

fn observeCallerPayload(ctx: *CallerObs, payload: msgpack.Payload) !void {
    if (payload != .map) return;
    const tag_val = (try mpth.getMapValue(payload, "type")) orelse return;
    const tag = try integer(tag_val);
    if (tag != @backingInt(MessageType.ok) and tag != @backingInt(MessageType.@"error")) return;

    const id_val = (try mpth.getMapValue(payload, "id")) orelse return;
    const req_id = try integer(id_val);
    if (!ctx.outstanding.remove(req_id)) {
        ctx.unexpected_errors += 1;
        return;
    }
    if (!ctx.clean_round_active) ctx.responses += 1;
    if (ctx.clean_round_active) {
        if (tag != @backingInt(MessageType.ok)) {
            ctx.clean_round_bad += 1;
            return;
        }
    }

    if (tag == @backingInt(MessageType.@"error")) {
        if (!ctx.clean_round_active) {
            const code_val = (try mpth.getMapValue(payload, "code")) orelse {
                ctx.unexpected_errors += 1;
                return;
            };
            if (code_val != .str or !isAllowedErrorCode(code_val.str.value())) {
                ctx.unexpected_errors += 1;
            }
        }
        return;
    }

    const value_val = (try mpth.getMapValue(payload, "value")) orelse {
        ctx.match_errors += 1;
        return;
    };
    var expected_buf: [32]u8 = undefined;
    const expected_cart = try std.fmt.bufPrint(&expected_buf, "cart-{d}", .{req_id});
    const ok_echo = value_val == .arr and value_val.arr.len >= 2 and
        value_val.arr[1] == .str and std.mem.eql(u8, value_val.arr[1].str.value(), expected_cart);
    if (!ok_echo) {
        ctx.match_errors += 1;
    } else if (ctx.clean_round_active) {
        ctx.clean_round_ok += 1;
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
    stop_churn: ?*std.atomic.Value(bool) = null,
    churn_settled: ?*std.atomic.Value(bool) = null,
    deadline_ns: u64,
    workers_ready: *std.atomic.Value(u32),
    scope_namespace_id: i64,
    scope_user_doc_id: typed_doc_id.DocId,
    calls_started: usize = 0,
    call_errors: usize = 0,
    responses: usize = 0,
    decode_errors: usize = 0,
    match_errors: usize = 0,
    unexpected_errors: usize = 0,
    clean_round_ok: usize = 0,
    clean_round_bad: usize = 0,
};

fn tryCreateWorkerObs(gpa: Allocator, app: *ath.AppTestContext, conn_id: u64) !*WorkerObs {
    const o = try gpa.create(WorkerObs);
    o.* = .{ .app = app, .gpa = gpa, .conn_id = conn_id };
    return o;
}

fn openWorkerSlot(ctx: *LoopCtx, gpa: Allocator, churn: bool) !WorkerSlot {
    const app = ctx.app;
    const ws = try openOnLoop(app, 0, "service:worker", gpa);
    errdefer closeOnLoop(app, ws, gpa);
    const conn_id = ws.getConnId();
    const conn = try app.connection_manager.acquireConnection(conn_id);
    defer if (conn.release()) app.releaseConnection(conn);
    try ath.setStoreScopeForNamespace(conn, "public", ctx.scope_namespace_id, ctx.scope_user_doc_id);
    const o = try tryCreateWorkerObs(gpa, app, conn_id);
    errdefer {
        o.exec_tasks.deinit(gpa);
        gpa.destroy(o);
    }
    try attachObserver(app, conn_id, workerObserver, o);
    try app.actions_service.register(requestCtx(conn, 0, "service:worker"), &.{0}, null);
    return .{ .ws = ws, .obs = o, .churn = churn };
}

fn closeWorkerSlot(app: *ath.AppTestContext, slot: *WorkerSlot, gpa: Allocator) void {
    if (slot.ws) |ws| closeOnLoop(app, ws, gpa);
    slot.ws = null;
    if (slot.obs) |o| {
        for (o.exec_tasks.items) |task| gpa.free(task.cart_id);
        o.exec_tasks.deinit(gpa);
        gpa.destroy(o);
    }
    slot.obs = null;
}

fn workerLoopFn(ctx: *LoopCtx) void {
    const app = ctx.app;
    const gpa = app.memory_strategy.generalAllocator();
    defer ctx.workers_ready.store(worker_count, .release);

    var slots: [worker_count]WorkerSlot = @splat(.{});
    defer for (&slots) |*slot| closeWorkerSlot(app, slot, gpa);

    for (0..worker_count) |i| {
        slots[i] = openWorkerSlot(ctx, gpa, i >= 2) catch return;
    }
    ctx.workers_ready.store(worker_count, .release);

    var iter: usize = 0;
    var churn_ack = false;
    while (!ctx.stop.load(.acquire) and nowNs() < ctx.deadline_ns) : (iter += 1) {
        const churn_stopped = if (ctx.stop_churn) |sc| sc.load(.acquire) else true;
        if (churn_stopped and !churn_ack) {
            var all_present = true;
            for (slots) |slot| {
                if (slot.obs == null) all_present = false;
            }
            if (all_present) {
                if (ctx.churn_settled) |cs| cs.store(true, .release);
                churn_ack = true;
            }
        }
        app.actions_service.flushOutbox();
        app.connection_manager.drainSendQueue(ctx.sq, 0);

        for (&slots) |*slot| {
            const o = slot.obs orelse continue;
            var processed: usize = 0;
            while (o.exec_tasks.items.len > 0 and processed < 16) {
                const task = o.exec_tasks.orderedRemove(0);
                defer gpa.free(task.cart_id);
                processed += 1;
                const payload = makeParams(gpa, task.cart_id) catch |err| {
                    std.log.debug("worker makeParams: {s}", .{@errorName(err)});
                    break;
                };
                defer freeParams(gpa, &payload);
                const frame = encodeActionReplyFrame(gpa, task.exec_id, true, &payload) catch |err| {
                    std.log.debug("worker encodeReply: {s}", .{@errorName(err)});
                    break;
                };
                defer gpa.free(frame);
                // Callers live on loops 1..3, so dispatches are always cross-loop.
                app.actions_service.onWorkerReply(o.conn_id, task.exec_id, true, &payload, frame);
                o.forwarded += 1;
            }
            ctx.decode_errors += o.decode_errors;
            o.decode_errors = 0;
            o.forwarded = 0;
        }

        // Churn workers only before the callers' final quiet round.
        if (!churn_stopped and iter > 0 and iter % 80 == 0) {
            for (&slots) |*slot| {
                if (slot.churn) {
                    closeWorkerSlot(app, slot, gpa);
                    if (openWorkerSlot(ctx, gpa, true)) |replacement| {
                        slot.* = replacement;
                    } else |err| {
                        std.log.debug("worker churn reopen: {s}", .{@errorName(err)});
                    }
                }
            }
        }
    }
}

fn collectCallerObs(ctx: *LoopCtx, caller_obs: []const *CallerObs) void {
    for (caller_obs) |o| {
        ctx.responses += o.responses;
        ctx.decode_errors += o.decode_errors;
        ctx.match_errors += o.match_errors;
        ctx.unexpected_errors += o.unexpected_errors;
        ctx.clean_round_ok += o.clean_round_ok;
        ctx.clean_round_bad += o.clean_round_bad;
        o.responses = 0;
        o.decode_errors = 0;
        o.match_errors = 0;
        o.unexpected_errors = 0;
        o.clean_round_ok = 0;
        o.clean_round_bad = 0;
    }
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
    var opened: usize = 0;
    defer {
        for (0..opened) |i| {
            closeOnLoop(app, caller_ws[i], gpa);
            caller_obs[i].outstanding.deinit();
            gpa.destroy(caller_obs[i]);
        }
    }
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
        o.* = .{ .gpa = gpa, .outstanding = .init(gpa) };
        attachObserver(app, conn_id, callerObserver, o) catch {
            if (conn.release()) app.releaseConnection(conn);
            closeOnLoop(app, ws, gpa);
            gpa.destroy(o);
            return;
        };
        caller_obs[i] = o;
        caller_ws[i] = ws;
        caller_ids[i] = conn_id;
        opened += 1;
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
            req_id += 1;
            var cart_buf: [32]u8 = undefined;
            const cart_id = std.fmt.bufPrint(&cart_buf, "cart-{d}", .{req_id}) catch |err| {
                std.log.debug("cart format: {s}", .{@errorName(err)});
                continue;
            };
            var params = makeParams(gpa, cart_id) catch |err| {
                std.log.debug("caller makeParams: {s}", .{@errorName(err)});
                continue;
            };
            defer freeParams(gpa, &params);
            _ = app.actions_service.call(requestCtx(conn, ctx.loop_id, null), req_id, 0, &params, null) catch |err| {
                std.log.debug("action call: {s}", .{@errorName(err)});
                ctx.call_errors += 1;
                continue;
            };
            caller_obs[i].outstanding.put(req_id, {}) catch |err| {
                std.log.debug("outstanding put: {s}", .{@errorName(err)});
                ctx.call_errors += 1;
                continue;
            };
            ctx.calls_started += 1;
            if (ctx.calls_started % 11 == 0) {
                // Caller scope invalidation must run on this caller's loop.
                app.actions_service.invalidateScope(caller_ids[i], .store);
            }
        }
        collectCallerObs(ctx, caller_obs[0..]);
    }
    collectCallerObs(ctx, caller_obs[0..]);

    // Bounded settle for in-flight replies/error frames from other loops.
    const settle_deadline = nowNs() + msToNs(5_000);
    while (ctx.responses < target_calls and !ctx.stop.load(.acquire) and nowNs() < settle_deadline) {
        app.connection_manager.drainSendQueue(ctx.sq, ctx.loop_id);
        collectCallerObs(ctx, caller_obs[0..]);
    }

    // Quiet final round: no worker churn and no scope invalidation.
    // Every call must succeed with the exact echoed cart_id.
    const clean_deadline = nowNs() + msToNs(10_000);
    if (ctx.stop_churn) |sc| sc.store(true, .release);
    while (ctx.churn_settled) |cs| {
        if (cs.load(.acquire) or ctx.stop.load(.acquire) or nowNs() >= clean_deadline) break;
        std.Thread.yield() catch |err| std.debug.assert(err == error.SystemCannotYield);
    }
    for (caller_obs) |o| o.clean_round_active = true;
    var clean_sent: usize = 0;
    for (0..clean_round_calls) |_| {
        for (0..callers_per_loop) |i| {
            const conn = app.connection_manager.acquireConnection(caller_ids[i]) catch |err| {
                std.log.debug("clean round acquire: {s}", .{@errorName(err)});
                continue;
            };
            defer if (conn.release()) app.releaseConnection(conn);
            req_id += 1;
            var cart_buf: [32]u8 = undefined;
            const cart_id = std.fmt.bufPrint(&cart_buf, "cart-{d}", .{req_id}) catch |err| {
                std.log.debug("cart format: {s}", .{@errorName(err)});
                continue;
            };
            var params = makeParams(gpa, cart_id) catch |err| {
                std.log.debug("clean round makeParams: {s}", .{@errorName(err)});
                continue;
            };
            defer freeParams(gpa, &params);
            _ = app.actions_service.call(requestCtx(conn, ctx.loop_id, null), req_id, 0, &params, null) catch |err| {
                std.log.debug("clean round call: {s}", .{@errorName(err)});
                ctx.call_errors += 1;
                continue;
            };
            caller_obs[i].outstanding.put(req_id, {}) catch |err| {
                std.log.debug("clean round outstanding: {s}", .{@errorName(err)});
                ctx.call_errors += 1;
                continue;
            };
            clean_sent += 1;
        }
    }
    while (ctx.clean_round_ok < clean_sent and nowNs() < clean_deadline) {
        app.connection_manager.drainSendQueue(ctx.sq, ctx.loop_id);
        collectCallerObs(ctx, caller_obs[0..]);
    }
    for (caller_obs[0..]) |o| o.clean_round_active = false;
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

    var stop = std.atomic.Value(bool).init(false);
    var stop_churn = std.atomic.Value(bool).init(false);
    var churn_settled = std.atomic.Value(bool).init(false);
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
        .stop_churn = &stop_churn,
        .churn_settled = &churn_settled,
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
    var clean_ok: usize = 0;
    var call_errors: usize = 0;
    var decode_errors: usize = 0;
    var match_errors: usize = 0;
    var unexpected_errors: usize = 0;
    var clean_round_bad: usize = 0;
    for (ctxs[1..]) |c| {
        calls += c.calls_started;
        responses += c.responses;
        clean_ok += c.clean_round_ok;
        call_errors += c.call_errors;
        decode_errors += c.decode_errors;
        match_errors += c.match_errors;
        unexpected_errors += c.unexpected_errors;
        clean_round_bad += c.clean_round_bad;
    }
    try testing.expect(calls >= 200);
    try testing.expectEqual(calls, responses);
    try testing.expectEqual(@as(usize, 0), decode_errors);
    try testing.expectEqual(@as(usize, 0), call_errors);
    try testing.expectEqual(@as(usize, 0), match_errors);
    try testing.expectEqual(@as(usize, 0), unexpected_errors);
    try testing.expectEqual(@as(usize, 0), clean_round_bad);
    try testing.expectEqual(@as(usize, (loop_count - 1) * callers_per_loop * clean_round_calls), clean_ok);

    // After all loop threads are joined, caller pending tables must be empty.
    for (1..loop_count) |l| {
        var it = app.actions_service.tables[l].counts.iterator();
        while (it.next()) |entry| {
            try testing.expectEqual(@as(usize, 0), entry.value_ptr.*);
        }
    }
}
