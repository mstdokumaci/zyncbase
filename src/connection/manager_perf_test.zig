const builtin = @import("builtin");
const std = @import("std");

const helpers = @import("../app_test_helpers.zig");
const wire_encode = @import("../wire/encode.zig");
const ServerMetrics = @import("../observability/metrics.zig").ServerMetrics;
const WebSocket = @import("../uwebsockets_wrapper.zig").WebSocket;
const MessageType = @import("../wire/message_type.zig").MessageType;
const Delivery = @import("send_queue.zig").Delivery;
const SendQueue = @import("send_queue.zig").SendQueue;
const Connection = @import("state.zig").Connection;

const testing = std.testing;
const AppTestContext = helpers.AppTestContext;

const loop_count: usize = 4;
const connections_per_loop: usize = if (builtin.sanitize_thread)
    500
else if (builtin.mode == .debug)
    1_000
else
    4_000;
const warmup_waves: usize = if (builtin.sanitize_thread or builtin.mode == .debug) 1 else 3;
const measured_waves: usize = if (builtin.sanitize_thread)
    5
else if (builtin.mode == .debug)
    11
else
    31;
const deliveries_per_connection: usize = 2;

/// Two complete msgpack nil messages concatenated into one frame.
const drain_frame = [_]u8{ 0xc0, 0xc0 };
const single_drain_message = [_]u8{0xc0};
/// Minimal correlated Ping: [MessageType.ping, 42].
const ping_message = [_]u8{ 0x92, @backingInt(MessageType.ping), 42 };
const ping_id: u64 = 42;

const ObserverMode = enum(u8) {
    setup = 0,
    drain,
    ping,
};

/// One per loop, padded so concurrent observers never share a cache line.
/// Counters are single-writer during a wave; spawn/join orders resets and reads.
const LoopStats = struct {
    frames: u64 = 0,
    bytes: u64 = 0,
    unexpected: u64 = 0,
    mode: ObserverMode = .setup,
    expected_ping: ?[]const u8 = null,
    expected_drain: []const u8 = &.{},
    _pad: [std.atomic.cache_line - (3 * @sizeOf(u64) + @sizeOf(ObserverMode) + @sizeOf(?[]const u8))]u8 = @splat(0),
};

fn sendObserver(ctx: ?*anyopaque, bytes: []const u8) void {
    const stats: *LoopStats = @ptrCast(@alignCast(ctx orelse return));
    stats.frames += 1;
    stats.bytes += bytes.len;
    switch (stats.mode) {
        .setup => {},
        .drain => {
            if (!std.mem.eql(u8, bytes, stats.expected_drain)) stats.unexpected += 1;
        },
        .ping => {
            if (stats.expected_ping) |expected| {
                if (!std.mem.eql(u8, bytes, expected)) stats.unexpected += 1;
            } else {
                stats.unexpected += 1;
            }
        },
    }
}

const OpenEntry = struct {
    ws: *WebSocket,
    conn: *Connection,
};

const Fixture = struct {
    app: *AppTestContext,
    allocator: std.mem.Allocator,
    stats: *[loop_count]LoopStats,
    expected_ping: []const u8,
    sockets: []WebSocket,
    entries: []OpenEntry,
    opened: usize = 0,
    held: usize = 0,

    fn init(
        self: *Fixture,
        app: *AppTestContext,
        stats: *[loop_count]LoopStats,
        expected_ping: []const u8,
    ) !void {
        const allocator = std.heap.smp_allocator;
        const gpa = app.memory_strategy.generalAllocator();
        const sockets = try allocator.alloc(WebSocket, loop_count * connections_per_loop);
        const entries = alloc_entries: {
            errdefer allocator.free(sockets);
            const e = try allocator.alloc(OpenEntry, sockets.len);
            break :alloc_entries e;
        };

        self.* = .{
            .app = app,
            .allocator = allocator,
            .stats = stats,
            .expected_ping = expected_ping,
            .sockets = sockets,
            .entries = entries,
        };
        errdefer self.deinit();

        for (sockets, 0..) |*ws, index| {
            const loop: u8 = @intCast(index / connections_per_loop);
            ws.* = helpers.createMockWebSocket(gpa);
            ws.loop_id = loop;
            try app.connection_manager.onOpen(ws);
            self.opened += 1;

            const conn = try app.connection_manager.acquireConnection(ws.getConnId());
            self.entries[index] = .{ .ws = ws, .conn = conn };
            self.held += 1;

            // onOpen copied the WebSocket value into Connection.ws; both
            // copies need the observer so drain and Ping sends are counted.
            ws.test_send_observer = sendObserver;
            ws.test_send_observer_ctx = &stats[loop];
            conn.ws.test_send_observer = sendObserver;
            conn.ws.test_send_observer_ctx = &stats[loop];
        }
        resetStats(stats, .setup, expected_ping);
    }

    fn deinit(self: *Fixture) void {
        for (0..self.opened) |i| {
            self.app.connection_manager.onClose(&self.sockets[i], 1000, "");
        }
        for (0..self.held) |i| {
            const conn = self.entries[i].conn;
            if (conn.release()) self.app.memory_strategy.releaseConnection(conn);
        }
        self.allocator.free(self.entries);
        self.allocator.free(self.sockets);
    }
};

fn resetStatsFor(stats: *[loop_count]LoopStats, mode: ObserverMode, expected_ping: []const u8, expected_drain: []const u8) void {
    for (stats) |*stat| {
        stat.* = .{
            .mode = mode,
            .expected_ping = if (mode == .ping) expected_ping else null,
            .expected_drain = expected_drain,
        };
    }
}

fn resetStats(stats: *[loop_count]LoopStats, mode: ObserverMode, expected_ping: []const u8) void {
    resetStatsFor(stats, mode, expected_ping, &drain_frame);
}

const DeliveryOrder = enum { grouped, interleaved };

fn prepareBatchOrdered(
    fixture: *const Fixture,
    queue: *SendQueue,
    active_loops: usize,
    payload_src: []const u8,
    order: DeliveryOrder,
) !u64 {
    const app = fixture.app;
    const started = std.Io.Clock.awake.now(testing.io).toNanoseconds();
    const handle = try app.memory_strategy.acquireArenaDeferred();
    defer handle.release();
    const alloc = handle.allocator();

    const payload = try alloc.dupe(u8, payload_src);
    const total_deliveries = active_loops * connections_per_loop * deliveries_per_connection;
    const deliveries = try alloc.alloc(Delivery, total_deliveries);

    var next: usize = 0;
    switch (order) {
        .grouped => {
            for (0..active_loops) |loop| {
                for (0..connections_per_loop) |local| {
                    const entry = fixture.entries[loop * connections_per_loop + local];
                    for (0..deliveries_per_connection) |_| {
                        deliveries[next] = .{
                            .conn_id = entry.conn.id,
                            .data = payload,
                            .loop_id = @intCast(loop),
                        };
                        next += 1;
                    }
                }
            }
        },
        .interleaved => {
            for (0..active_loops) |loop| {
                for (0..deliveries_per_connection) |_| {
                    for (0..connections_per_loop) |local| {
                        const entry = fixture.entries[loop * connections_per_loop + local];
                        deliveries[next] = .{
                            .conn_id = entry.conn.id,
                            .data = payload,
                            .loop_id = @intCast(loop),
                        };
                        next += 1;
                    }
                }
            }
        },
    }

    handle.retain();
    try queue.push(0, .{
        .conn_id = 0,
        .data = &.{},
        .items = deliveries,
        .arena = handle,
    });
    return @intCast(std.Io.Clock.awake.now(testing.io).toNanoseconds() - started);
}

fn prepareBatch(
    fixture: *const Fixture,
    queue: *SendQueue,
    active_loops: usize,
) !u64 {
    return prepareBatchOrdered(fixture, queue, active_loops, &single_drain_message, .grouped);
}

const WorkerContext = struct {
    fixture: *const Fixture,
    queue: *SendQueue,
    barrier: *std.atomic.Value(u32),
    worker_count: u32,
    loop_id: u8,
    elapsed_ns: u64 = 0,
};

fn drainWorker(ctx: *WorkerContext) void {
    _ = ctx.barrier.fetchAdd(1, .acq_rel);
    while (ctx.barrier.load(.acquire) < ctx.worker_count) std.atomic.spinLoopHint();

    const started = std.Io.Clock.awake.now(testing.io).toNanoseconds();
    ctx.fixture.app.connection_manager.drainSendQueue(ctx.queue, ctx.loop_id);
    ctx.elapsed_ns = @intCast(std.Io.Clock.awake.now(testing.io).toNanoseconds() - started);
}

fn pingWorker(ctx: *WorkerContext) void {
    _ = ctx.barrier.fetchAdd(1, .acq_rel);
    while (ctx.barrier.load(.acquire) < ctx.worker_count) std.atomic.spinLoopHint();

    const cm = &ctx.fixture.app.connection_manager;
    const started = std.Io.Clock.awake.now(testing.io).toNanoseconds();
    const base = @as(usize, ctx.loop_id) * connections_per_loop;
    for (0..connections_per_loop) |local| {
        cm.onMessage(ctx.fixture.entries[base + local].ws, &ping_message, .binary);
    }
    ctx.elapsed_ns = @intCast(std.Io.Clock.awake.now(testing.io).toNanoseconds() - started);
}

fn runWorkers(
    fixture: *const Fixture,
    queue: *SendQueue,
    active_loops: usize,
    comptime worker_fn: anytype,
) !u64 {
    const allocator = std.heap.smp_allocator;
    const barrier = try allocator.create(std.atomic.Value(u32));
    defer allocator.destroy(barrier);
    barrier.* = .init(0);
    const contexts = try allocator.alloc(WorkerContext, active_loops);
    defer allocator.free(contexts);
    var threads: [loop_count]std.Thread = undefined;

    for (0..active_loops) |loop| {
        contexts[loop] = .{
            .fixture = fixture,
            .queue = queue,
            .barrier = barrier,
            .worker_count = @intCast(active_loops),
            .loop_id = @intCast(loop),
        };
        threads[loop] = try std.Thread.spawn(.{}, worker_fn, .{&contexts[loop]});
    }
    for (0..active_loops) |loop| threads[loop].join();

    var slowest: u64 = 0;
    for (0..active_loops) |loop| {
        if (contexts[loop].elapsed_ns > slowest) slowest = contexts[loop].elapsed_ns;
    }
    return slowest;
}

fn assertStats(stats: *const [loop_count]LoopStats, active_loops: usize, mode: ObserverMode) !void {
    const expected_frames: u64 = if (mode == .ping)
        connections_per_loop
    else
        connections_per_loop;
    const expected_bytes: u64 = expected_frames * (if (mode == .ping) wire_encode.success_response_buffer_len else drain_frame.len);
    for (0..loop_count) |loop| {
        const stat = &stats[loop];
        try testing.expectEqual(@as(u64, 0), stat.unexpected);
        if (loop < active_loops) {
            try testing.expectEqual(expected_frames, stat.frames);
            try testing.expectEqual(expected_bytes, stat.bytes);
        } else {
            try testing.expectEqual(@as(u64, 0), stat.frames);
        }
    }
}

fn median(values: []u64) u64 {
    std.mem.sort(u64, values, {}, comptime std.sort.asc(u64));
    return values[values.len / 2];
}

fn p95(values: []u64) u64 {
    std.mem.sort(u64, values, {}, comptime std.sort.asc(u64));
    return values[(values.len * 95 - 1) / 100];
}

const WaveSample = struct {
    push: u64,
    drain: u64,
    ping: u64,
};

const StageSamples = struct {
    push: [measured_waves]u64 = @splat(0),
    drain: [measured_waves]u64 = @splat(0),
    ping: [measured_waves]u64 = @splat(0),

    fn store(self: *StageSamples, index: usize, sample: WaveSample) void {
        self.push[index] = sample.push;
        self.drain[index] = sample.drain;
        self.ping[index] = sample.ping;
    }
};

fn runWave(fixture: *Fixture, queue: *SendQueue, active_loops: usize) !WaveSample {
    resetStats(fixture.stats, .drain, fixture.expected_ping);
    const push_ns = try prepareBatch(fixture, queue, active_loops);
    const drain_ns = try runWorkers(fixture, queue, active_loops, drainWorker);
    try assertStats(fixture.stats, active_loops, .drain);

    resetStats(fixture.stats, .setup, fixture.expected_ping);
    for (0..active_loops) |loop| {
        const base = loop * connections_per_loop;
        for (0..connections_per_loop) |local| {
            const conn = fixture.entries[base + local].conn;
            conn.ping_tokens = 0;
            conn.last_ping_time = null;
        }
    }
    resetStats(fixture.stats, .ping, fixture.expected_ping);
    const ping_ns = try runWorkers(fixture, queue, active_loops, pingWorker);
    try assertStats(fixture.stats, active_loops, .ping);

    return .{ .push = push_ns, .drain = drain_ns, .ping = ping_ns };
}

fn printStage(comptime name: []const u8, one: *StageSamples, four: *StageSamples) void {
    const one_push = median(one.push[0..]);
    const four_push = median(four.push[0..]);
    const one_drain = median(one.drain[0..]);
    const four_drain = median(four.drain[0..]);
    const one_ping = median(one.ping[0..]);
    const four_ping = median(four.ping[0..]);

    const drain_ratio = @as(f64, @floatFromInt(four_drain)) / @as(f64, @floatFromInt(one_drain));
    const ping_ratio = @as(f64, @floatFromInt(four_ping)) / @as(f64, @floatFromInt(one_ping));
    const per_loop_drain = @as(f64, @floatFromInt(connections_per_loop * deliveries_per_connection)) /
        (@as(f64, @floatFromInt(one_drain)) / 1e9);
    const parallel_drain = @as(f64, @floatFromInt(loop_count * connections_per_loop * deliveries_per_connection)) /
        (@as(f64, @floatFromInt(four_drain)) / 1e9);

    std.debug.print(
        "ConnectionManager {s} ({d} conns/loop, {d} msgs/conn): push 1={d:.3}ms 4={d:.3}ms | drain 1={d:.3}ms(p95={d:.3}) 4={d:.3}ms(p95={d:.3}) ratio={d:.2} msgs/s 1={d:.0} 4={d:.0} | ping 1={d:.3}ms 4={d:.3}ms ratio={d:.2}\n",
        .{
            name,
            connections_per_loop,
            deliveries_per_connection,
            @as(f64, @floatFromInt(one_push)) / 1e6,
            @as(f64, @floatFromInt(four_push)) / 1e6,
            @as(f64, @floatFromInt(one_drain)) / 1e6,
            @as(f64, @floatFromInt(p95(one.drain[0..]))) / 1e6,
            @as(f64, @floatFromInt(four_drain)) / 1e6,
            @as(f64, @floatFromInt(p95(four.drain[0..]))) / 1e6,
            drain_ratio,
            per_loop_drain,
            parallel_drain,
            @as(f64, @floatFromInt(one_ping)) / 1e6,
            @as(f64, @floatFromInt(four_ping)) / 1e6,
            ping_ratio,
        },
    );
}

test "ConnectionManager: multi-reactor drain and inbound throughput" {
    const allocator = std.heap.smp_allocator;
    var app: AppTestContext = undefined;
    try app.init(allocator, "conn-mgr-perf", &.{});
    defer app.deinit();

    var metrics = ServerMetrics.init(0);
    app.handler.setMetrics(&metrics);
    app.connection_manager.setMetrics(&metrics);

    var success_buf: [wire_encode.success_response_buffer_len]u8 = undefined;
    const expected_ping = wire_encode.encodeSuccessIntoBuffer(ping_id, &success_buf);
    var stats: [loop_count]LoopStats = std.mem.zeroes([loop_count]LoopStats);

    var fixture: Fixture = undefined;
    try fixture.init(&app, &stats, expected_ping);
    defer fixture.deinit();

    const queue = &(app.test_context.send_queue orelse return error.TestExpectedValue);

    var one: StageSamples = .{};
    var four: StageSamples = .{};
    for (0..warmup_waves) |_| {
        _ = try runWave(&fixture, queue, 1);
        _ = try runWave(&fixture, queue, loop_count);
    }
    // Alternate start order to cancel slow drift across measured waves.
    for (0..measured_waves) |wave| {
        if (wave % 2 == 0) {
            one.store(wave, try runWave(&fixture, queue, 1));
            four.store(wave, try runWave(&fixture, queue, loop_count));
        } else {
            four.store(wave, try runWave(&fixture, queue, loop_count));
            one.store(wave, try runWave(&fixture, queue, 1));
        }
    }

    printStage("1-loop vs 4-loop", &one, &four);

    // Broad regression ceilings following the other *_perf_test.zig files,
    // sized from the pre-sharding baseline with CI/EDR variance headroom.
    const is_debug = builtin.mode == .debug;
    const is_tsan = builtin.sanitize_thread;
    const drain_ceiling_ms: f64 = if (is_tsan) 30 else if (is_debug) 10 else 12;
    const ping_ceiling_ms: f64 = if (is_tsan) 30 else if (is_debug) 10 else 12;
    try testing.expect(@as(f64, @floatFromInt(median(four.drain[0..]))) / 1e6 < drain_ceiling_ms);
    try testing.expect(@as(f64, @floatFromInt(median(four.ping[0..]))) / 1e6 < ping_ceiling_ms);
}
// --- Less-synthetic drain variants: payload size and delivery order ---

const VariantSample = struct {
    push: u64,
    drain: u64,
};

const VariantScenario = struct {
    name: []const u8,
    payload_len: usize,
    order: DeliveryOrder,
};

const variant_scenarios = [_]VariantScenario{
    .{ .name = "1B-grouped", .payload_len = 1, .order = .grouped },
    .{ .name = "1B-interleaved", .payload_len = 1, .order = .interleaved },
    .{ .name = "256B-grouped", .payload_len = 256, .order = .grouped },
    .{ .name = "256B-interleaved", .payload_len = 256, .order = .interleaved },
    .{ .name = "4KiB-grouped", .payload_len = 4096, .order = .grouped },
    .{ .name = "4KiB-interleaved", .payload_len = 4096, .order = .interleaved },
};

const max_variant_waves: usize = 31;
const variant_waves: usize = if (builtin.sanitize_thread) 3 else if (builtin.mode == .debug) 5 else 15;
const variant_warmup: usize = if (builtin.sanitize_thread or builtin.mode == .debug) 1 else 2;

fn assertDrainBytes(stats: *const [loop_count]LoopStats, active_loops: usize, expected_frame: []const u8) !void {
    for (0..loop_count) |loop| {
        const stat = &stats[loop];
        try testing.expectEqual(@as(u64, 0), stat.unexpected);
        if (loop < active_loops) {
            try testing.expectEqual(@as(u64, connections_per_loop), stat.frames);
            try testing.expectEqual(@as(u64, connections_per_loop * expected_frame.len), stat.bytes);
        } else {
            try testing.expectEqual(@as(u64, 0), stat.frames);
            try testing.expectEqual(@as(u64, 0), stat.bytes);
        }
    }
}

fn runVariantWave(
    fixture: *Fixture,
    queue: *SendQueue,
    active_loops: usize,
    payload: []const u8,
    expected_frame: []const u8,
    order: DeliveryOrder,
) !VariantSample {
    resetStatsFor(fixture.stats, .drain, fixture.expected_ping, expected_frame);
    const push_ns = try prepareBatchOrdered(fixture, queue, active_loops, payload, order);
    const drain_ns = try runWorkers(fixture, queue, active_loops, drainWorker);
    try assertDrainBytes(fixture.stats, active_loops, expected_frame);
    return .{ .push = push_ns, .drain = drain_ns };
}

fn medianVariant(samples: []const VariantSample, comptime field: enum { push, drain }) u64 {
    var values: [max_variant_waves]u64 = undefined;
    for (samples, 0..) |sample, i| {
        values[i] = switch (field) {
            .push => sample.push,
            .drain => sample.drain,
        };
    }
    return median(values[0..samples.len]);
}

fn p95VariantDrain(samples: []const VariantSample) u64 {
    var values: [max_variant_waves]u64 = undefined;
    for (samples, 0..) |sample, i| values[i] = sample.drain;
    return p95(values[0..samples.len]);
}

fn printVariant(name: []const u8, loops: usize, samples: []const VariantSample) void {
    std.debug.print(
        "ConnectionManager drain variant {s} loops={d}: push={d:.3}ms drain={d:.3}ms (p95={d:.3})\n",
        .{
            name,
            loops,
            @as(f64, @floatFromInt(medianVariant(samples, .push))) / 1e6,
            @as(f64, @floatFromInt(medianVariant(samples, .drain))) / 1e6,
            @as(f64, @floatFromInt(p95VariantDrain(samples))) / 1e6,
        },
    );
}

fn runVariantScenario(
    fixture: *Fixture,
    queue: *SendQueue,
    allocator: std.mem.Allocator,
    scenario: VariantScenario,
) !void {
    const payload = try allocator.alloc(u8, scenario.payload_len);
    defer allocator.free(payload);
    for (payload, 0..) |*byte, i| byte.* = @truncate(i);

    const expected = try allocator.alloc(u8, scenario.payload_len * deliveries_per_connection);
    defer allocator.free(expected);
    for (0..deliveries_per_connection) |i| {
        @memcpy(expected[i * scenario.payload_len ..][0..scenario.payload_len], payload);
    }

    var one: [max_variant_waves]VariantSample = undefined;
    var four: [max_variant_waves]VariantSample = undefined;
    for (0..variant_warmup) |_| {
        _ = try runVariantWave(fixture, queue, 1, payload, expected, scenario.order);
        _ = try runVariantWave(fixture, queue, loop_count, payload, expected, scenario.order);
    }
    for (0..variant_waves) |wave| {
        if (wave % 2 == 0) {
            one[wave] = try runVariantWave(fixture, queue, 1, payload, expected, scenario.order);
            four[wave] = try runVariantWave(fixture, queue, loop_count, payload, expected, scenario.order);
        } else {
            four[wave] = try runVariantWave(fixture, queue, loop_count, payload, expected, scenario.order);
            one[wave] = try runVariantWave(fixture, queue, 1, payload, expected, scenario.order);
        }
    }
    printVariant(scenario.name, 1, one[0..variant_waves]);
    printVariant(scenario.name, loop_count, four[0..variant_waves]);
}

test "ConnectionManager: drain payload and order variants" {
    const allocator = std.heap.smp_allocator;
    var app: AppTestContext = undefined;
    try app.init(allocator, "conn-mgr-drain-variants", &.{});
    defer app.deinit();

    var success_buf: [wire_encode.success_response_buffer_len]u8 = undefined;
    const expected_ping = wire_encode.encodeSuccessIntoBuffer(ping_id, &success_buf);
    var stats: [loop_count]LoopStats = std.mem.zeroes([loop_count]LoopStats);
    var fixture: Fixture = undefined;
    try fixture.init(&app, &stats, expected_ping);
    defer fixture.deinit();

    const queue = &(app.test_context.send_queue orelse return error.TestExpectedValue);
    for (variant_scenarios) |scenario| {
        try runVariantScenario(&fixture, queue, allocator, scenario);
    }
}
