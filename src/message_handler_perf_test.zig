//! In-process request-path benchmark for per-loop request arenas, zero-copy
//! subtree decode, and on-demand namespace authorization.
//!
//! This harness deliberately uses only the pre-PR1 public surface
//! (`AppTestContext`, mock sockets, `MessageHandler.handleMessage`) so the
//! exact same file compiles and runs against the baseline commit in a
//! worktree. Scope is established through the real
//! `presence_set_namespace` handshake.
//!
//! Run one scenario in ReleaseFast:
//!   zig build test -Doptimize=ReleaseFast -Dtest-filter=MessageHandlerPerf
const builtin = @import("builtin");
const std = @import("std");

const helpers = @import("app_test_helpers.zig");
const auth_parse = @import("authorization/parse.zig");
const msgpack = @import("msgpack_utils.zig");
const Connection = @import("connection/state.zig").Connection;
const MessageHandler = @import("message_handler.zig").MessageHandler;
const WebSocket = @import("uwebsockets_wrapper.zig").WebSocket;
const MessageType = @import("wire/message_type.zig").MessageType;

const is_tsan = builtin.sanitize_thread;
const testing = std.testing;
const AppTestContext = helpers.AppTestContext;

const loop_count: usize = 4;
const namespace = "tenant:acme";
const big_note_len: usize = 64 * 1024;
const big_extra_len: usize = 64 * 1024;

const schema_json =
    \\{
    \\  "version": "1.0.0",
    \\  "store": { "users": { "fields": {} } },
    \\  "presence": { "user": {
    \\    "status": { "type": "string" },
    \\    "note": { "type": "string" },
    \\    "extra": { "type": "string" }
    \\  } }
    \\}
;

/// Parameterized namespace rule: presence writes resolve `$namespace.tenant`
/// from the pattern capture, exercising capture lookup on every request.
const auth_json =
    \\{
    \\  "namespaces": [
    \\    {
    \\      "pattern": "tenant:{tenant}",
    \\      "storeFilter": true,
    \\      "presenceRead": true,
    \\      "presenceWrite": { "$namespace.tenant": { "eq": "acme" } },
    \\      "presenceSharedWrite": true
    \\    }
    \\  ],
    \\  "store": []
    \\}
;

const is_debug = builtin.mode == .debug;

const auth_iters: usize = if (is_tsan) 200 else if (is_debug) 400 else 20_000;
const big_iters: usize = if (is_tsan) 20 else if (is_debug) 40 else 2_000;
const small_iters: usize = if (is_tsan) 200 else if (is_debug) 400 else 20_000;
const measured_waves: usize = if (is_debug or is_tsan) 3 else 9;
const warmup_waves: usize = if (is_debug or is_tsan) 1 else 3;

const Recorder = struct {
    count: u32 = 0,
    len: usize = 0,
    buf: []u8,

    fn observe(ctx: ?*anyopaque, message: []const u8) void {
        const rec: *Recorder = @ptrCast(@alignCast(ctx orelse return));
        rec.count += 1;
        const n = @min(rec.buf.len - rec.len, message.len);
        if (n == 0) return;
        @memcpy(rec.buf[rec.len..][0..n], message[0..n]);
        rec.len += n;
    }

    fn bytes(self: *const Recorder) []const u8 {
        return self.buf[0..self.len];
    }
};

fn nowNs() i128 {
    return std.Io.Clock.awake.now(testing.io).toNanoseconds();
}

fn median(values: []u64) u64 {
    std.mem.sort(u64, values, {}, comptime std.sort.asc(u64));
    return values[values.len / 2];
}

fn presenceFieldIndex(app: *const AppTestContext, name: []const u8) !usize {
    for (app.schema.presence_user_fields, 0..) |field, i| {
        if (std.mem.eql(u8, field.name, name)) return i;
    }
    return error.MissingPresenceField;
}

/// Build a `[type, id, ...]` request frame whose final element is `body`.
fn encodeFrame(
    frame_alloc: std.mem.Allocator,
    msg_type: MessageType,
    msg_id: u64,
    body: msgpack.Payload,
) ![]const u8 {
    var tuple: [3]msgpack.Payload = .{
        msgpack.Payload.uintToPayload(@backingInt(msg_type)),
        msgpack.Payload.uintToPayload(msg_id),
        body,
    };
    return try helpers.encodePayloadToBytes(frame_alloc, .{ .arr = tuple[0..] });
}

fn buildFrames(
    app: *AppTestContext,
    frame_alloc: std.mem.Allocator,
) !struct {
    namespace: []const u8,
    small: []const u8,
    large: []const u8,
} {
    var tree_arena = std.heap.ArenaAllocator.init(frame_alloc);
    defer tree_arena.deinit();
    const tree = tree_arena.allocator();

    const ns_body = try msgpack.Payload.strToPayload(namespace, tree);
    const namespace_frame = try encodeFrame(frame_alloc, .presence_set_namespace, 1, ns_body);

    const status_idx = try presenceFieldIndex(app, "status");
    const note_idx = try presenceFieldIndex(app, "note");
    const extra_idx = try presenceFieldIndex(app, "extra");

    const active = try msgpack.Payload.strToPayload("active", tree);
    const small_fields = try tree.alloc(msgpack.Payload, 4);
    small_fields[0] = msgpack.Payload.uintToPayload(status_idx);
    small_fields[1] = active;
    // Duplicate status index: last-wins must keep "active".
    small_fields[2] = msgpack.Payload.uintToPayload(status_idx);
    small_fields[3] = active;
    const small_body: msgpack.Payload = .{ .arr = small_fields };
    const small_frame = try encodeFrame(frame_alloc, .presence_set, 2, small_body);

    const note_bytes = try tree.alloc(u8, big_note_len);
    @memset(note_bytes, 'n');
    const extra_bytes = try tree.alloc(u8, big_extra_len);
    @memset(extra_bytes, 'x');
    const note = try msgpack.Payload.strToPayload(note_bytes, tree);
    const extra = try msgpack.Payload.strToPayload(extra_bytes, tree);

    const large_fields = try tree.alloc(msgpack.Payload, 6);
    large_fields[0] = msgpack.Payload.uintToPayload(status_idx);
    large_fields[1] = active;
    large_fields[2] = msgpack.Payload.uintToPayload(note_idx);
    large_fields[3] = note;
    large_fields[4] = msgpack.Payload.uintToPayload(extra_idx);
    large_fields[5] = extra;
    const large_body: msgpack.Payload = .{ .arr = large_fields };
    const large_frame = try encodeFrame(frame_alloc, .presence_set, 3, large_body);

    return .{ .namespace = namespace_frame, .small = small_frame, .large = large_frame };
}

/// Open `loop_count` mock connections pinned to loops 0..3 with an active
/// presence scope for `namespace`.
const Fixture = struct {
    app: *AppTestContext,
    allocator: std.mem.Allocator,
    sockets: []WebSocket,
    conns: []*Connection,

    fn init(app: *AppTestContext, allocator: std.mem.Allocator, namespace_frame: []const u8) !Fixture {
        const gpa = app.memory_strategy.generalAllocator();
        const sockets = try allocator.alloc(WebSocket, loop_count);
        errdefer allocator.free(sockets);
        const conns = try allocator.alloc(*Connection, loop_count);
        errdefer allocator.free(conns);

        for (0..loop_count) |i| {
            sockets[i] = helpers.createMockWebSocketWithExternalId(gpa, helpers.test_external_user_id);
            sockets[i].loop_id = @intCast(i);
            try app.connection_manager.onOpen(&sockets[i]);
            conns[i] = try app.connection_manager.acquireConnection(sockets[i].getConnId());
        }

        // Establish the presence scope through the real handshake. The scope
        // cache was warmed by resolveStoreScopeForTest before this point.
        for (conns) |conn| {
            try app.handler.handleMessage(conn, namespace_frame);
            try testing.expect(conn.presence_ready);
            try testing.expect(conn.presence_namespace != null);
        }

        return .{ .app = app, .allocator = allocator, .sockets = sockets, .conns = conns };
    }

    fn deinit(self: *Fixture) void {
        for (self.sockets) |*ws| self.app.connection_manager.onClose(ws, 1000, "");
        for (self.conns) |conn| {
            if (conn.release()) self.app.memory_strategy.releaseConnection(conn);
        }
        self.allocator.free(self.conns);
        self.allocator.free(self.sockets);
    }
};

fn runSerial(handler: *MessageHandler, conn: *Connection, frame: []const u8, iters: usize) !u64 {
    const started = nowNs();
    var i: usize = 0;
    while (i < iters) : (i += 1) {
        try handler.handleMessage(conn, frame);
    }
    return @intCast(nowNs() - started);
}

const LoopWorker = struct {
    handler: *MessageHandler,
    conn: *Connection,
    frame: []const u8,
    iters: usize,
    barrier: *std.atomic.Value(u32),
    worker_count: u32,
    elapsed_ns: u64 = 0,
    failed: bool = false,

    fn run(self: *LoopWorker) void {
        _ = self.barrier.fetchAdd(1, .acq_rel);
        while (self.barrier.load(.acquire) < self.worker_count) std.atomic.spinLoopHint();

        const started = nowNs();
        var i: usize = 0;
        while (i < self.iters) : (i += 1) {
            self.handler.handleMessage(self.conn, self.frame) catch |err| {
                std.log.err("MessageHandlerPerf worker request failed: {}", .{err});
                self.failed = true;
                break;
            };
        }
        self.elapsed_ns = @intCast(nowNs() - started);
    }
};

const ConcurrentResult = struct {
    slowest_ns: u64,
    failed: bool,
};

fn runConcurrent(
    allocator: std.mem.Allocator,
    handler: *MessageHandler,
    conns: []*Connection,
    frame: []const u8,
    active_loops: usize,
    iters: usize,
) !ConcurrentResult {
    const barrier = try allocator.create(std.atomic.Value(u32));
    defer allocator.destroy(barrier);
    barrier.* = .init(0);

    const workers = try allocator.alloc(LoopWorker, active_loops);
    defer allocator.free(workers);
    var threads: [loop_count]std.Thread = undefined;

    for (0..active_loops) |i| {
        workers[i] = .{
            .handler = handler,
            .conn = conns[i],
            .frame = frame,
            .iters = iters,
            .barrier = barrier,
            .worker_count = @intCast(active_loops),
        };
        threads[i] = try std.Thread.spawn(.{}, LoopWorker.run, .{&workers[i]});
    }

    var slowest: u64 = 0;
    var failed = false;
    for (0..active_loops) |i| {
        threads[i].join();
        if (workers[i].failed) failed = true;
        if (workers[i].elapsed_ns > slowest) slowest = workers[i].elapsed_ns;
    }
    return .{ .slowest_ns = slowest, .failed = failed };
}

test "MessageHandlerPerf: request arenas, zero-copy decode, namespace auth" {
    const allocator = std.heap.smp_allocator;

    var app: AppTestContext = undefined;
    try app.initWithSchemaJSON(allocator, "mh-perf-pr1", schema_json);
    defer app.deinit();

    // Install the parameterized auth config. The handler/services hold a
    // pointer to `app.auth_config`, so replacing the field in place is seen by
    // every component, including the session resolver.
    app.auth_config.deinit();
    app.auth_config = try auth_parse.initFromJson(allocator, auth_json, &app.schema, .{});

    // The default 100 rps limiter would truncate the timed loop; disable it.
    app.handler.security_config.max_messages_per_second = 0;

    // Warm the namespace/user scope cache through the real worker resolution so
    // the synchronous presence namespace handshake takes its cached branch.
    _ = try app.resolveStoreScopeForTest(namespace, helpers.test_external_user_id);

    const frames = try buildFrames(&app, allocator);

    var fixture = try Fixture.init(&app, allocator, frames.namespace);
    defer fixture.deinit();

    // Functional correctness gate before measuring: three small requests must
    // each produce an `ok` frame through the real send path.
    var capture: [4096]u8 = undefined;
    var recorder = Recorder{ .buf = &capture };
    fixture.conns[0].ws.test_send_observer = Recorder.observe;
    fixture.conns[0].ws.test_send_observer_ctx = &recorder;
    for (0..3) |_| {
        try app.handler.handleMessage(fixture.conns[0], frames.small);
    }
    fixture.conns[0].ws.test_send_observer = null;
    try testing.expectEqual(@as(u32, 3), recorder.count);
    const parsed = try helpers.parseResponse(testing.allocator, recorder.bytes());
    defer if (parsed.code) |code| testing.allocator.free(code);
    try testing.expectEqual(MessageType.ok, parsed.resp_type);

    // ---- Scenario 1: parameterized namespace auth + small payload ---------
    var auth_samples: [measured_waves]u64 = undefined;
    for (0..warmup_waves) |_| {
        _ = try runSerial(&app.handler, fixture.conns[0], frames.small, auth_iters);
    }
    for (0..measured_waves) |w| {
        auth_samples[w] = try runSerial(&app.handler, fixture.conns[0], frames.small, auth_iters);
    }
    const auth_median = median(auth_samples[0..]);
    const auth_ns_per_req = auth_median / auth_iters;
    std.debug.print(
        "MessageHandlerPerf auth+small: {d} req/wave x{d} waves, median {d:.3} ms = {d} ns/req\n",
        .{ auth_iters, measured_waves, @as(f64, @floatFromInt(auth_median)) / 1e6, auth_ns_per_req },
    );

    // ---- Scenario 2: large string/bin payload (decode-copy visibility) ----
    var big_samples: [measured_waves]u64 = undefined;
    for (0..warmup_waves) |_| {
        _ = try runSerial(&app.handler, fixture.conns[0], frames.large, big_iters);
    }
    for (0..measured_waves) |w| {
        big_samples[w] = try runSerial(&app.handler, fixture.conns[0], frames.large, big_iters);
    }
    const big_median = median(big_samples[0..]);
    const big_ns_per_req = big_median / big_iters;
    std.debug.print(
        "MessageHandlerPerf large {d}KB strings: {d} req/wave, median {d:.3} ms = {d} ns/req\n",
        .{ (big_note_len + big_extra_len) / 1024, big_iters, @as(f64, @floatFromInt(big_median)) / 1e6, big_ns_per_req },
    );

    // ---- Scenario 3: many small requests, 1 loop vs 4 loops ---------------
    var one_samples: [measured_waves]u64 = undefined;
    var four_samples: [measured_waves]u64 = undefined;
    for (0..warmup_waves) |_| {
        const w1 = try runConcurrent(allocator, &app.handler, fixture.conns, frames.small, 1, small_iters);
        try testing.expect(!w1.failed);
        const w4 = try runConcurrent(allocator, &app.handler, fixture.conns, frames.small, loop_count, small_iters);
        try testing.expect(!w4.failed);
    }
    for (0..measured_waves) |wave| {
        if (wave % 2 == 0) {
            const one = try runConcurrent(allocator, &app.handler, fixture.conns, frames.small, 1, small_iters);
            try testing.expect(!one.failed);
            one_samples[wave] = one.slowest_ns;
            const four = try runConcurrent(allocator, &app.handler, fixture.conns, frames.small, loop_count, small_iters);
            try testing.expect(!four.failed);
            four_samples[wave] = four.slowest_ns;
        } else {
            const four = try runConcurrent(allocator, &app.handler, fixture.conns, frames.small, loop_count, small_iters);
            try testing.expect(!four.failed);
            four_samples[wave] = four.slowest_ns;
            const one = try runConcurrent(allocator, &app.handler, fixture.conns, frames.small, 1, small_iters);
            try testing.expect(!one.failed);
            one_samples[wave] = one.slowest_ns;
        }
    }

    const one_median = median(one_samples[0..]);
    const four_median = median(four_samples[0..]);
    const one_rps = @as(f64, @floatFromInt(small_iters)) / (@as(f64, @floatFromInt(one_median)) / 1e9);
    const four_total = small_iters * loop_count;
    const four_rps = @as(f64, @floatFromInt(four_total)) / (@as(f64, @floatFromInt(four_median)) / 1e9);
    std.debug.print(
        "MessageHandlerPerf small contention: 1-loop {d} req {d:.3} ms ({d:.0} req/s) | 4-loop {d} req {d:.3} ms ({d:.0} aggregate req/s, {d:.0}/loop)\n",
        .{
            small_iters,
            @as(f64, @floatFromInt(one_median)) / 1e6,
            one_rps,
            four_total,
            @as(f64, @floatFromInt(four_median)) / 1e6,
            four_rps,
            four_rps / @as(f64, loop_count),
        },
    );

    // Connections survive the measured traffic without backpressure closes.
    for (fixture.conns) |conn| {
        try testing.expect(conn.isOpen());
        try testing.expect(conn.presence_ready);
    }

    // Local medians [ns/req auth, ns/req 128KB, 1-loop rps, 4-loop rps]:
    // TSan 35.8k / 237k / 27.6k / 105k
    // Debug 4.0k / 87.6k / 250k / 968k
    // ReleaseSafe 575 / 81.9k / 1.70M / 4.46M; ReleaseFast 433 / 73.3k / 2.44M / 6.10M.
    // Budgets ~3-4x local median (throughput floor ~median/3), release sized for ReleaseSafe.
    const auth_ns_budget: u64 = if (is_tsan) 150_000 else if (is_debug) 16_000 else 3_000;
    const big_ns_budget: u64 = if (is_tsan) 1_000_000 else 360_000;
    const one_rps_budget: f64 = if (is_tsan) 8_000 else if (is_debug) 70_000 else 450_000;
    const four_rps_budget: f64 = if (is_tsan) 30_000 else if (is_debug) 300_000 else 1_200_000;
    try testing.expect(auth_ns_per_req < auth_ns_budget);
    try testing.expect(big_ns_per_req < big_ns_budget);
    try testing.expect(one_rps > one_rps_budget);
    try testing.expect(four_rps > four_rps_budget);
}
