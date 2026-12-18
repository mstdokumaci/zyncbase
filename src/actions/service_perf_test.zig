const builtin = @import("builtin");
const std = @import("std");

const helpers = @import("../app_test_helpers.zig");
const msgpack = @import("../msgpack_utils.zig");
const wire_encode = @import("../wire/encode.zig");
const service_mod = @import("service.zig");
const RequestContext = @import("../connection/request_context.zig").RequestContext;

const testing = std.testing;
const AppTestContext = helpers.AppTestContext;

const schema_json =
    \\{"version":"1.0.0","store":{},"actions":{
    \\  "ingest":{
    \\    "params":{"seq":{"type":"integer"},"value":{"type":"integer"}},
    \\    "required":["seq"],
    \\    "returns":null
    \\  }
    \\}}
;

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

// Measures the staged async forward path with one registered worker, shaped as
// event-loop iterations: `burst_size` calls arrive, then flushOutbox() delivers
// one concatenated frame per worker. Stages:
//   A: call() × burst_size — authorization, schema validation, exec-id
//      allocation, forward encoding, and staging into the outbox.
//   B: flushOutbox() + drain — one frame per worker per burst.
//   C: encodeActionForward() alone — attribution reference for A.
// Pre-batching baseline for the same 1-worker path: call=347 ns/call,
// frames/call=1.0 (ReleaseFast).
test "ActionsService: async forward dispatch throughput (1 worker)" {
    const allocator = std.heap.smp_allocator;
    var app: AppTestContext = undefined;
    try app.initWithSchemaJSON(allocator, "actions-forward-perf", schema_json);
    defer app.deinit();

    const worker = try app.setupMockConnection();
    defer worker.deinit();
    const caller = try app.setupMockConnection();
    defer caller.deinit();

    var capture: [256]u8 = undefined;
    var recorder = helpers.SendRecorder.init(&capture);
    worker.conn.ws.test_send_observer = helpers.sendRecorderObserver;
    worker.conn.ws.test_send_observer_ctx = &recorder;
    recorder.reset();

    try app.actions_service.register(workerContext(worker.conn), &.{0}, null);

    var params = try makePairs(allocator, &.{
        .{ .index = 0, .value = msgpack.Payload.uintToPayload(7) },
        .{ .index = 1, .value = msgpack.Payload.uintToPayload(42) },
    });
    defer params.free(allocator);

    const caller_ctx = connectionContext(caller.conn);

    const is_debug = builtin.mode == .debug;
    const is_tsan = builtin.sanitize_thread;
    const burst_size: usize = 64;
    const burst_count: usize = if (is_tsan) 32 else if (is_debug) 320 else 1_600;
    const total_calls = burst_count * burst_size;

    for (0..5) |b| {
        for (0..burst_size) |i| {
            try testing.expectEqual(
                service_mod.CallOutcome.accepted,
                try app.actions_service.call(caller_ctx, @intCast(b * burst_size + i), 0, &params, null),
            );
        }
        app.actions_service.flushOutbox();
        if (app.test_context.send_queue) |*sq| app.connection_manager.drainSendQueue(sq, 0);
    }
    recorder.reset();

    var total_call_ns: u64 = 0;
    var total_flush_ns: u64 = 0;
    for (0..burst_count) |b| {
        const call_start_ns = std.Io.Clock.awake.now(testing.io).toNanoseconds();
        for (0..burst_size) |i| {
            _ = try app.actions_service.call(caller_ctx, @intCast(b * burst_size + i), 0, &params, null);
        }
        const flush_start_ns = std.Io.Clock.awake.now(testing.io).toNanoseconds();
        app.actions_service.flushOutbox();
        if (app.test_context.send_queue) |*sq| app.connection_manager.drainSendQueue(sq, 0);
        const flush_end_ns = std.Io.Clock.awake.now(testing.io).toNanoseconds();
        total_call_ns += @intCast(flush_start_ns - call_start_ns);
        total_flush_ns += @intCast(flush_end_ns - flush_start_ns);
    }

    // One concatenated frame per burst replaces one frame per call.
    const frames = recorder.send_count.load(.monotonic);
    try testing.expectEqual(@as(u64, @intCast(burst_count)), frames);

    const user_id = caller.conn.user_doc_id;
    const encode_start_ns = std.Io.Clock.awake.now(testing.io).toNanoseconds();
    for (0..total_calls) |i| {
        const bytes = try wire_encode.encodeActionForward(allocator, @intCast(i + 1), user_id, 0, &params, &.{}, null, "public");
        allocator.free(bytes);
    }
    const encode_ns: u64 = @intCast(std.Io.Clock.awake.now(testing.io).toNanoseconds() - encode_start_ns);

    const inv_calls = 1.0 / @as(f64, @floatFromInt(total_calls));
    const inv_bursts = 1.0 / @as(f64, @floatFromInt(burst_count));
    const avg_call_ns = @as(f64, @floatFromInt(total_call_ns)) * inv_calls;
    const avg_flush_ns = @as(f64, @floatFromInt(total_flush_ns)) * inv_bursts;
    const avg_encode_ns = @as(f64, @floatFromInt(encode_ns)) * inv_calls;
    const frames_per_call = @as(f64, @floatFromInt(frames)) * inv_calls;
    const calls_per_second = @as(f64, @floatFromInt(total_calls)) /
        (@as(f64, @floatFromInt(total_call_ns + total_flush_ns)) / 1e9);

    std.debug.print(
        "Actions async forward (1 worker, {d}x{d} calls): call(A)={d:.0} ns/call flush(B)={d:.0} ns/burst encode(C)={d:.0} ns/call frames/call={d:.4} calls/s={d:.0}\n",
        .{
            burst_count,
            burst_size,
            avg_call_ns,
            avg_flush_ns,
            avg_encode_ns,
            frames_per_call,
            calls_per_second,
        },
    );

    // 4x local median: per-call timing is noisy at sub-microsecond scale.
    // TSan target sized for Docker-on-macOS TSan overhead (~2.5x native).
    const target_call_ns: f64 = if (is_tsan) 36_000 else if (is_debug) 8_900 else 1_120;
    try testing.expect(avg_call_ns < target_call_ns);
}
