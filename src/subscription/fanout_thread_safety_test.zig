const std = @import("std");

const ath = @import("../app_test_helpers.zig");
const mpth = @import("../msgpack_test_helpers.zig");
const msgpack = @import("../msgpack_utils.zig");
const query_ast = @import("../query/ast.zig");
const qth = @import("../query/test_helpers.zig");
const schema_helpers = @import("../schema/test_helpers.zig");
const storage_mod = @import("../storage_engine.zig");
const sth = @import("../storage_engine_test_helpers.zig");
const typed_doc_id = @import("../typed/doc_id.zig");
const tth = @import("../typed/test_helpers.zig");
const SendQueueType = @import("../connection/send_queue.zig").SendQueue;
const ReadRequest = @import("../storage_engine/read_buffer.zig").ReadRequest;
const WebSocket = @import("../uwebsockets_wrapper.zig").WebSocket;
const MessageType = @import("../wire/message_type.zig").MessageType;
const ChangeQueue = @import("change_queue.zig").ChangeQueue;
const SubscriptionWorkerPool = @import("worker_pool.zig").SubscriptionWorkerPool;

const Allocator = std.mem.Allocator;
const testing = std.testing;
const DocId = typed_doc_id.DocId;

const loop_count = 4;
const slots_per_loop = 11; // slot 0 is the never-closed origin; 1..10 churn
const order_slots_per_loop = 2;

const items_one_field_def = schema_helpers.TableDef{
    .name = "items",
    .fields = &.{"val"},
    .types = &.{.integer},
};
const items_two_fields_def = schema_helpers.TableDef{
    .name = "items",
    .fields = &.{ "val", "k" },
    .types = &.{ .integer, .integer },
};

const Fixture = struct {
    app: ath.AppTestContext,
    send_queue: *SendQueueType,
    change_queue: *ChangeQueue,
    pool: ?*SubscriptionWorkerPool = null,
    pool_started: bool = false,
    pool_stopped: bool = false,
    namespace_id: i64 = 0,
    table_index: usize = 0,
    val_index: usize = 0,
    key_index: usize = 0,

    fn init(
        self: *Fixture,
        allocator: Allocator,
        prefix: []const u8,
        table_defs: []const schema_helpers.TableDef,
        reader_count: usize,
        start_pool: bool,
    ) !void {
        try self.app.initWithOptions(allocator, prefix, table_defs, .{
            .in_memory = false,
            .reader_pool_size = reader_count,
            .synchronous = .normal,
        });
        errdefer self.app.deinit();

        self.send_queue = if (self.app.test_context.send_queue) |*sq| sq else return error.TestExpectedValue;
        self.change_queue = if (self.app.test_context.change_queue) |*cq| cq else return error.TestExpectedValue;
        const scope = try self.app.resolveStoreScopeForTest("public", "tsan-seed");
        self.namespace_id = scope.namespace_id;

        const table = try self.app.tableMetadata("items");
        self.table_index = table.index;
        self.val_index = table.fieldIndex("val") orelse return error.TestExpectedValue;
        self.key_index = table.fieldIndex("k") orelse 0;

        // Ordered before any write is enqueued; the enqueue mutex publishes it.
        self.app.storage_engine.write_worker.subscription_count =
            &self.app.subscription_engine.active_count;

        if (start_pool) {
            const pool = try allocator.create(SubscriptionWorkerPool);
            errdefer allocator.destroy(pool);
            pool.* = try SubscriptionWorkerPool.init(
                allocator,
                4,
                self.change_queue,
                &self.app.subscription_engine,
                &self.app.memory_strategy,
                &self.app.schema,
                self.send_queue,
                null,
                null,
            );
            errdefer pool.deinit();
            try pool.start();
            self.pool = pool;
            self.pool_started = true;
        }
    }

    fn stopPool(self: *Fixture) void {
        if (self.pool_started and !self.pool_stopped) {
            // Wait for ChangeQueue to drain before pool.stop(): otherwise a
            // leftover fence-bearing ChangeBatch would publish into send_queue
            // during TestContext.deinit() (which frees send_queue first).
            const deadline = nowNs() + msToNs(10_000);
            while (nowNs() < deadline) {
                var pending: usize = 0;
                for (0..self.change_queue.shardCount()) |i| {
                    pending += self.change_queue.getShard(i).len();
                }
                if (pending == 0) break;
                testing.io.sleep(.fromNanoseconds(msToNs(1)), .awake) catch |err| {
                    std.log.debug("stopPool sleep: {s}", .{@errorName(err)});
                    break;
                };
            }
            if (self.pool) |pool| pool.stop();
            self.pool_stopped = true;
        }
    }

    fn deinit(self: *Fixture, allocator: Allocator) void {
        self.stopPool();
        if (self.pool) |pool| {
            pool.deinit();
            allocator.destroy(pool);
            self.pool = null;
        }
        self.app.deinit();
    }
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

/// Decodes a concatenated MessagePack frame stream. `errors` is owned solely
/// by the calling loop thread; read from main only after joining all threads.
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

fn subscribeConn(
    app: *ath.AppTestContext,
    allocator: Allocator,
    namespace_id: i64,
    table_index: usize,
    conn_id: u64,
    sub_id: u64,
    loop_id: u8,
) !void {
    var filter = try qth.makeDefaultFilter(allocator);
    defer filter.deinit(allocator);
    try app.subscription_engine.subscribe(namespace_id, table_index, filter, conn_id, sub_id, loop_id);
}

fn writeUpsert(
    fixture: *Fixture,
    doc_id: DocId,
    val: i64,
    k_val: ?i64,
    loop_id: u8,
    conn_id: u64,
    msg_id: u64,
) !void {
    var columns = [2]sth.ColumnValue{
        .{ .index = fixture.val_index, .value = tth.valInt(val) },
        .{ .index = 0, .value = tth.valNil() },
    };
    const cols: []const sth.ColumnValue = if (k_val) |k| blk: {
        columns[1] = .{ .index = fixture.key_index, .value = tth.valInt(k) };
        break :blk columns[0..2];
    } else columns[0..1];
    while (true) {
        sth.enqueueUpsert(
            &fixture.app.storage_engine,
            fixture.table_index,
            doc_id,
            fixture.namespace_id,
            typed_doc_id.zero,
            cols,
            null,
            .{ .conn_id = conn_id, .loop_id = loop_id, .msg_id = msg_id },
        ) catch |err| switch (err) {
            error.WriteQueueFull => {
                try std.Thread.yield();
                continue;
            },
            else => return err,
        };
        return;
    }
}

fn writeBatchTwo(
    fixture: *Fixture,
    doc_id: DocId,
    val: i64,
    k_val: i64,
    loop_id: u8,
    conn_id: u64,
    msg_id: u64,
) !void {
    const allocator = fixture.app.allocator;
    while (true) {
        const entries = try allocator.alloc(storage_mod.WriteOp, 2);
        var built: usize = 0;
        errdefer {
            for (entries[0..built]) |*e| e.deinit(allocator);
            allocator.free(entries);
        }
        for (entries, 0..) |*entry, i| {
            const row_k: i64 = if (i == 0) k_val else k_val + 100_000;
            entry.* = .{ .upsert = .{
                .table_index = fixture.table_index,
                .id = doc_id + @as(DocId, @intCast(i * 100_000)),
                .namespace_id = fixture.namespace_id,
                .owner_doc_id = typed_doc_id.zero,
                .columns = try allocator.dupe(sth.ColumnValue, &.{
                    .{ .index = fixture.val_index, .value = tth.valInt(val) },
                    .{ .index = fixture.key_index, .value = tth.valInt(row_k) },
                }),
                .timestamp = std.Io.Clock.real.now(testing.io).toMicroseconds(),
                .ack = null,
            } };
            built += 1;
        }
        const op = storage_mod.WriteOp{ .batch = .{
            .entries = entries,
            .ack = .{ .conn_id = conn_id, .loop_id = loop_id, .msg_id = msg_id },
        } };
        fixture.app.storage_engine.enqueueWriteOp(op) catch |err| {
            op.deinit(allocator);
            switch (err) {
                error.WriteQueueFull => {
                    try std.Thread.yield();
                    continue;
                },
                else => return err,
            }
        };
        return;
    }
}

// =========================================================================
// Test 1: multi-loop fanout + close + reentrant close
// =========================================================================

const ObsState = struct {
    fixture: *Fixture,
    gpa: Allocator,
    ws: ?*WebSocket = null,
    conn_id: u64 = 0,
    sub_id: u64 = 0,
    loop_id: u8 = 0,
    reentrant: bool = false,
    open: bool = false,
    needs_reopen: bool = false,
    decode_errors: usize = 0,
    deliveries: usize = 0,
    commits_seen: usize = 0,
    saw_commit: bool = false,
};

fn observeChurnPayload(ctx: *ObsState, payload: msgpack.Payload) !void {
    ctx.deliveries += 1;
    if (payload == .arr and payload.arr.len >= 2 and
        payload.arr[0].uint == @backingInt(MessageType.write_committed))
    {
        ctx.commits_seen += 1;
    }
    if (ctx.reentrant and !ctx.needs_reopen and payload == .arr and payload.arr.len > 0) {
        ctx.needs_reopen = true;
        // Exact reentrant-close pattern from manager_test.zig: onClose runs
        // while drainSendQueue holds an acquired Connection reference.
        const ws = ctx.ws orelse return;
        var copy = ws.*;
        ws.setConnection(null);
        ctx.fixture.app.connection_manager.onClose(&copy, 1000, "");
        ctx.open = false;
    }
}

fn churnObserver(raw: ?*anyopaque, data: []const u8) void {
    const ctx: *ObsState = @ptrCast(@alignCast(raw orelse return));
    decodeStream(ctx.gpa, data, &ctx.decode_errors, ctx, observeChurnPayload);
}

const ChurnLoopCtx = struct {
    fixture: *Fixture,
    sq: *SendQueueType,
    loop_id: u8,
    slots: []ObsState,
    stop: *const std.atomic.Value(bool),
    deadline_ns: u64,
    next_sub_id: *std.atomic.Value(u64),
    iter: usize = 0,
    closes_completed: usize = 0,
};

fn churnLoopFn(ctx: *ChurnLoopCtx) void {
    const app = &ctx.fixture.app;
    const gpa = app.memory_strategy.generalAllocator();
    while (!ctx.stop.load(.acquire) and nowNs() < ctx.deadline_ns) {
        ctx.iter += 1;
        // Deterministic periodic close (all slots 1..10 rotate).
        if (ctx.iter % 7 == 0) {
            const idx = 1 + (ctx.iter / 7) % (slots_per_loop - 1);
            ctx.slots[idx].needs_reopen = true;
        }
        for (0..slots_per_loop) |i| {
            const slot = &ctx.slots[i];
            if (i == 0) continue; // origin connection stays open
            if (!slot.needs_reopen) continue;
            if (slot.open) {
                if (slot.ws) |ws| closeOnLoop(app, ws, gpa);
                slot.open = false;
                slot.ws = null;
            }
            slot.needs_reopen = false;
            const ws = openOnLoop(app, ctx.loop_id, "tsan-churn", gpa) catch |err| {
                std.log.debug("churn reopen: {s}", .{@errorName(err)});
                continue;
            };
            const conn_id = ws.getConnId();
            slot.ws = ws;
            slot.conn_id = conn_id;
            slot.sub_id = ctx.next_sub_id.fetchAdd(1, .monotonic);
            slot.open = true;
            subscribeConn(
                app,
                gpa,
                ctx.fixture.namespace_id,
                ctx.fixture.table_index,
                conn_id,
                slot.sub_id,
                ctx.loop_id,
            ) catch |err| {
                std.log.debug("churn subscribe: {s}", .{@errorName(err)});
                continue;
            };
            attachObserver(app, conn_id, churnObserver, slot) catch |err| {
                std.log.debug("churn observer: {s}", .{@errorName(err)});
                continue;
            };
            ctx.closes_completed += 1;
        }
        app.connection_manager.drainSendQueue(ctx.sq, ctx.loop_id);
    }
}

const ChurnWriterCtx = struct {
    fixture: *Fixture,
    loop_id: u8,
    conn_id: u64,
    stop: *const std.atomic.Value(bool),
    deadline_ns: u64,
    writer_id: u64,
    writes: usize = 0,
};

fn churnWriterFn(ctx: *ChurnWriterCtx) void {
    var seq: u64 = 0;
    while (!ctx.stop.load(.acquire) and nowNs() < ctx.deadline_ns) {
        seq += 1;
        const msg_id = (ctx.writer_id + 1) * 100_000_000 + seq;
        const doc_id: DocId = @intCast(1000 + (seq % 64));
        writeUpsert(ctx.fixture, doc_id, @intCast(msg_id), null, ctx.loop_id, ctx.conn_id, msg_id) catch |err| {
            std.log.err("churn writer failed: {s}", .{@errorName(err)});
            return;
        };
        ctx.writes += 1;
    }
}

test "thread safety: multi-loop fanout survives concurrent close and reentrant close" {
    const allocator = std.heap.smp_allocator;
    var fixture: Fixture = undefined;
    try fixture.init(allocator, "fanout_close_thread_safety", &.{items_one_field_def}, 2, true);
    defer fixture.deinit(allocator);

    const gpa = fixture.app.memory_strategy.generalAllocator();
    var slots = try gpa.alloc(ObsState, loop_count * slots_per_loop);
    defer gpa.free(slots);
    for (slots) |*slot| slot.* = .{ .fixture = &fixture, .gpa = gpa };
    defer {
        for (slots) |*slot| {
            if (slot.open) {
                if (slot.ws) |ws| closeOnLoop(&fixture.app, ws, gpa);
                slot.open = false;
                slot.ws = null;
            } else if (slot.ws) |ws| {
                if (ws.session) |*s| s.deinit(gpa);
                gpa.destroy(ws);
                slot.ws = null;
            }
        }
    }
    var origins: [loop_count]u64 = undefined;
    var next_sub_id = std.atomic.Value(u64).init(1);

    for (0..loop_count) |l| {
        for (0..slots_per_loop) |i| {
            const idx = l * slots_per_loop + i;
            const ws = openOnLoop(&fixture.app, @intCast(l), "tsan-origin", gpa) catch |err| {
                std.log.debug("setup open: {s}", .{@errorName(err)});
                return err;
            };
            const conn_id = ws.getConnId();
            const sub_id = next_sub_id.fetchAdd(1, .monotonic);
            slots[idx] = .{
                .fixture = &fixture,
                .gpa = gpa,
                .ws = ws,
                .conn_id = conn_id,
                .sub_id = sub_id,
                .loop_id = @intCast(l),
                .reentrant = (i > 0 and i % 3 == 0),
                .open = true,
            };
            subscribeConn(&fixture.app, gpa, fixture.namespace_id, fixture.table_index, conn_id, sub_id, @intCast(l)) catch |err| {
                std.log.debug("setup subscribe: {s}", .{@errorName(err)});
                return err;
            };
            attachObserver(&fixture.app, conn_id, churnObserver, &slots[idx]) catch |err| {
                std.log.debug("setup observer: {s}", .{@errorName(err)});
                return err;
            };
            if (i == 0) origins[l] = conn_id;
        }
    }

    var stop_producers = std.atomic.Value(bool).init(false);
    var stop_drains = std.atomic.Value(bool).init(false);
    const deadline_ns = nowNs() + msToNs(2_000);

    var loop_ctxs: [loop_count]ChurnLoopCtx = undefined;
    var loop_threads: [loop_count]std.Thread = undefined;
    var spawned: usize = 0;
    defer {
        stop_producers.store(true, .release);
        stop_drains.store(true, .release);
        for (loop_threads[0..spawned]) |t| t.join();
    }

    for (0..loop_count) |l| {
        loop_ctxs[l] = .{
            .fixture = &fixture,
            .sq = fixture.send_queue,
            .loop_id = @intCast(l),
            .slots = slots[l * slots_per_loop .. (l + 1) * slots_per_loop],
            .stop = &stop_drains,
            .deadline_ns = deadline_ns + msToNs(2_000),
            .next_sub_id = &next_sub_id,
        };
        loop_threads[spawned] = try std.Thread.spawn(.{}, churnLoopFn, .{&loop_ctxs[l]});
        spawned += 1;
    }

    var writer_ctxs: [loop_count]ChurnWriterCtx = undefined;
    var writer_threads: [loop_count]std.Thread = undefined;
    var writer_spawned: usize = 0;
    defer {
        stop_producers.store(true, .release);
        for (writer_threads[0..writer_spawned]) |t| t.join();
        fixture.app.storage_engine.flushPendingWrites() catch |err| {
            std.log.debug("defer flush: {s}", .{@errorName(err)});
        };
        fixture.stopPool();
        testing.io.sleep(.fromNanoseconds(msToNs(30)), .awake) catch |err| {
            std.log.debug("defer sleep: {s}", .{@errorName(err)});
        };
    }

    for (0..loop_count) |l| {
        writer_ctxs[l] = .{
            .fixture = &fixture,
            .loop_id = @intCast(l),
            .conn_id = origins[l],
            .stop = &stop_producers,
            .deadline_ns = deadline_ns,
            .writer_id = @intCast(l),
        };
        writer_threads[writer_spawned] = try std.Thread.spawn(.{}, churnWriterFn, .{&writer_ctxs[l]});
        writer_spawned += 1;
    }

    // Wait for the churn deadline on the main thread, then wind down in order:
    // writers -> flush -> pool.stop (drains ChangeQueue) -> loop drains.
    // Wind down: writers -> flush -> loop drains -> health check while workers
    // are still alive -> pool.stop (drains ChangeQueue) -> deinit.
    while (nowNs() < deadline_ns) try testing.io.sleep(.fromNanoseconds(std.time.ns_per_ms), .awake);
    stop_producers.store(true, .release);
    for (writer_threads[0..writer_spawned]) |t| t.join();
    writer_spawned = 0;
    try fixture.app.storage_engine.flushPendingWrites();
    stop_drains.store(true, .release);
    for (loop_threads[0..spawned]) |t| t.join();
    spawned = 0;

    // Post-churn health: main thread is now the sole consumer of loop 0.
    var health = ObsState{ .fixture = &fixture, .gpa = gpa };
    const ws = try openOnLoop(&fixture.app, 0, "tsan-health", gpa);
    defer closeOnLoop(&fixture.app, ws, gpa);
    health.ws = ws;
    health.conn_id = ws.getConnId();
    try subscribeConn(&fixture.app, gpa, fixture.namespace_id, fixture.table_index, health.conn_id, 999_999, 0);
    try attachObserver(&fixture.app, health.conn_id, healthObserver, &health);
    try writeUpsert(&fixture, 77, 999_999_999, null, 0, health.conn_id, 999_999_999);
    try fixture.app.storage_engine.flushPendingWrites();
    const health_deadline = nowNs() + msToNs(5_000);
    while (!health.saw_commit and nowNs() < health_deadline) {
        fixture.app.connection_manager.drainSendQueue(fixture.send_queue, 0);
    }
    try testing.expect(health.saw_commit);
    try testing.expectEqual(@as(usize, 0), health.decode_errors);
    fixture.stopPool();

    var writes: usize = 0;
    for (writer_ctxs) |w| writes += w.writes;
    var closes: usize = 0;
    var decode_errors: usize = 0;
    var commits_seen: usize = 0;
    for (loop_ctxs) |lc| {
        closes += lc.closes_completed;
        commits_seen += lc.slots[0].commits_seen;
        for (0..slots_per_loop) |i| decode_errors += lc.slots[i].decode_errors;
    }
    try testing.expect(writes >= 1_000);
    try testing.expect(commits_seen >= 1_000);
    try testing.expect(closes >= 10);
    try testing.expectEqual(@as(usize, 0), decode_errors);
}

fn observeHealth(ctx: *ObsState, payload: msgpack.Payload) !void {
    if (payload == .arr and payload.arr.len >= 2 and
        payload.arr[0].uint == @backingInt(MessageType.write_committed) and
        (try integer(payload.arr[1])) == 999_999_999)
    {
        ctx.saw_commit = true;
    }
}

fn healthObserver(raw: ?*anyopaque, data: []const u8) void {
    const ctx: *ObsState = @ptrCast(@alignCast(raw orelse return));
    decodeStream(ctx.gpa, data, &ctx.decode_errors, ctx, observeHealth);
}

// =========================================================================
// Test 2: delta-before-outcome + get-after-outcome across reader threads
// =========================================================================

const Phase = enum { idle, awaiting_write, awaiting_read_request, awaiting_read };

const OrderState = struct {
    fixture: *Fixture,
    gpa: Allocator,
    ws: ?*WebSocket = null,
    conn_id: u64 = 0,
    sub_id: u64 = 0,
    loop_id: u8 = 0,
    doc_id: DocId = 0,
    k_val: i64 = 0,
    phase: Phase = .idle,
    msg_id: u64 = 0,
    read_msg_id: u64 = 0,
    expected_val: i64 = 0,
    expected_deltas: u32 = 1,
    deltas_for_write: u32 = 0,
    cycles_done: u32 = 0,
    errors: usize = 0,
    saw_commit: bool = false,
};

const OrderLoopCtx = struct {
    fixture: *Fixture,
    sq: *SendQueueType,
    loop_id: u8,
    slots: []OrderState,
    stop: *const std.atomic.Value(bool),
    deadline_ns: u64,
    target_cycles: u32,
};

fn keyFilter(allocator: Allocator, key_index: usize, k_val: i64) !query_ast.QueryFilter {
    return try qth.makeFilterWithConditions(allocator, &[_]query_ast.Condition{
        .{
            .field_index = key_index,
            .op = .eq,
            .value = tth.valInt(k_val),
            .field_type = .integer,
            .items_type = null,
        },
    });
}

fn observeOrderPayload(ctx: *OrderState, payload: msgpack.Payload) !void {
    switch (payload) {
        .arr => |items| {
            if (items.len < 2) return;
            const tag = items[0].uint;
            if (tag == @backingInt(MessageType.store_delta) and items.len > 4) {
                if (ctx.phase == .awaiting_write and
                    items[4] == .arr and items[4].arr.len > ctx.fixture.val_index and
                    (try integer(items[4].arr[ctx.fixture.val_index])) == @as(u64, @intCast(ctx.expected_val)))
                {
                    ctx.deltas_for_write += 1;
                }
            } else if (tag == @backingInt(MessageType.write_committed)) {
                if (ctx.phase == .awaiting_write and (try integer(items[1])) == ctx.msg_id) {
                    if (ctx.deltas_for_write != ctx.expected_deltas) ctx.errors += 1;
                    ctx.saw_commit = true;
                    ctx.phase = .awaiting_read_request;
                }
            }
        },
        .map => {
            const tag_val = (try mpth.getMapValue(payload, "type")) orelse return;
            const id_val = (try mpth.getMapValue(payload, "id")) orelse return;
            if ((try integer(id_val)) != ctx.read_msg_id) return;
            const tag = try integer(tag_val);
            if (tag == @backingInt(MessageType.@"error")) {
                ctx.errors += 1;
                ctx.phase = .idle;
                return;
            }
            if (tag != @backingInt(MessageType.ok) or ctx.phase != .awaiting_read) return;
            const value = (try mpth.getMapValue(payload, "value")) orelse {
                ctx.errors += 1;
                ctx.phase = .idle;
                return;
            };
            const rows = switch (value) {
                .arr => |a| a,
                else => {
                    ctx.errors += 1;
                    ctx.phase = .idle;
                    return;
                },
            };
            if (rows.len != 1 or rows[0] != .arr or rows[0].arr.len <= ctx.fixture.val_index or
                (try integer(rows[0].arr[ctx.fixture.val_index])) != @as(u64, @intCast(ctx.expected_val)))
            {
                ctx.errors += 1;
            } else {
                ctx.cycles_done += 1;
            }
            ctx.phase = .idle;
        },
        else => {},
    }
}

fn orderObserver(raw: ?*anyopaque, data: []const u8) void {
    const ctx: *OrderState = @ptrCast(@alignCast(raw orelse return));
    decodeStream(ctx.gpa, data, &ctx.errors, ctx, observeOrderPayload);
}

fn orderLoopFn(ctx: *OrderLoopCtx) void {
    const allocator = ctx.fixture.app.memory_strategy.generalAllocator();
    while (!ctx.stop.load(.acquire) and nowNs() < ctx.deadline_ns) {
        ctx.fixture.app.connection_manager.drainSendQueue(ctx.sq, ctx.loop_id);
        for (0..order_slots_per_loop) |i| {
            const slot = &ctx.slots[i];
            if (slot.cycles_done >= ctx.target_cycles) continue;
            switch (slot.phase) {
                .idle => {
                    slot.expected_val = (@as(i64, @intCast(slot.sub_id)) + 1) * 1_000_000 + @as(i64, @intCast(slot.cycles_done + 1));
                    slot.msg_id = slot.sub_id * 10_000_000 + @as(u64, slot.cycles_done + 1);
                    slot.expected_deltas = if (slot.cycles_done % 4 == 3) 2 else 1;
                    slot.deltas_for_write = 0;
                    const doc_id: DocId = @intCast(slot.sub_id);
                    if (slot.expected_deltas == 1) {
                        writeUpsert(ctx.fixture, doc_id, slot.expected_val, slot.k_val, ctx.loop_id, slot.conn_id, slot.msg_id) catch |err| {
                            std.log.debug("order writer: {s}", .{@errorName(err)});
                            slot.errors += 1;
                            continue;
                        };
                    } else {
                        writeBatchTwo(ctx.fixture, doc_id, slot.expected_val, slot.k_val, ctx.loop_id, slot.conn_id, slot.msg_id) catch |err| {
                            std.log.debug("order batch: {s}", .{@errorName(err)});
                            slot.errors += 1;
                            continue;
                        };
                    }
                    slot.phase = .awaiting_write;
                },
                .awaiting_read_request => {
                    slot.read_msg_id = slot.sub_id * 10_000_000 + 500_000 + @as(u64, slot.cycles_done);
                    const req = ReadRequest{
                        .conn_id = slot.conn_id,
                        .loop_id = ctx.loop_id,
                        .msg_id = slot.read_msg_id,
                        .table_index = ctx.fixture.table_index,
                        .namespace_id = ctx.fixture.namespace_id,
                        .filter = keyFilter(allocator, ctx.fixture.key_index, slot.k_val) catch |err| {
                            std.log.err("filter failed: {s}", .{@errorName(err)});
                            slot.errors += 1;
                            slot.phase = .idle;
                            continue;
                        },
                        .sub_id = null,
                        .is_subscribe = false,
                    };
                    ctx.fixture.app.storage_engine.enqueueRead(req) catch |err| {
                        var mutable = req;
                        mutable.deinit(allocator);
                        switch (err) {
                            error.ReadQueueFull => continue,
                            else => {
                                std.log.err("enqueueRead failed: {s}", .{@errorName(err)});
                                slot.errors += 1;
                                slot.phase = .idle;
                                continue;
                            },
                        }
                    };
                    slot.phase = .awaiting_read;
                },
                else => {},
            }
        }
    }
}

test "thread safety: deltas precede outcomes and get after outcome reads committed value" {
    const allocator = std.heap.smp_allocator;
    const target_cycles: u32 = 30;
    var fixture: Fixture = undefined;
    try fixture.init(allocator, "outcome_read_thread_safety", &.{items_two_fields_def}, 4, true);
    defer fixture.deinit(allocator);

    const gpa = fixture.app.memory_strategy.generalAllocator();
    var slots = try gpa.alloc(OrderState, loop_count * order_slots_per_loop);
    defer gpa.free(slots);
    var next_sub_id = std.atomic.Value(u64).init(1);

    for (0..loop_count) |l| {
        for (0..order_slots_per_loop) |i| {
            const idx = l * order_slots_per_loop + i;
            const ws = openOnLoop(&fixture.app, @intCast(l), "tsan-order", gpa) catch |err| {
                std.log.debug("order setup open: {s}", .{@errorName(err)});
                return err;
            };
            const conn_id = ws.getConnId();
            const sub_id = next_sub_id.fetchAdd(1, .monotonic);
            slots[idx] = .{
                .fixture = &fixture,
                .gpa = gpa,
                .ws = ws,
                .conn_id = conn_id,
                .sub_id = sub_id,
                .loop_id = @intCast(l),
                .doc_id = @intCast(sub_id),
                .k_val = @intCast(1000 + idx),
            };
            // Subscribe to all rows so both ops of a 2-op batch produce an
            // observable delta; read queries filter by `k` for exactly 1 row.
            var filter = try qth.makeDefaultFilter(gpa);
            defer filter.deinit(gpa);
            try fixture.app.subscription_engine.subscribe(
                fixture.namespace_id,
                fixture.table_index,
                filter,
                conn_id,
                sub_id,
                @intCast(l),
            );
            try attachObserver(&fixture.app, conn_id, orderObserver, &slots[idx]);
        }
    }

    var stop = std.atomic.Value(bool).init(false);
    const deadline_ns = nowNs() + msToNs(90_000);
    var loop_ctxs: [loop_count]OrderLoopCtx = undefined;
    var threads: [loop_count]std.Thread = undefined;
    var spawned: usize = 0;
    defer {
        stop.store(true, .release);
        for (threads[0..spawned]) |t| t.join();
        for (slots) |*slot| if (slot.ws) |ws| {
            closeOnLoop(&fixture.app, ws, gpa);
            slot.ws = null;
        };
    }
    for (0..loop_count) |l| {
        loop_ctxs[l] = .{
            .fixture = &fixture,
            .sq = fixture.send_queue,
            .loop_id = @intCast(l),
            .slots = slots[l * order_slots_per_loop .. (l + 1) * order_slots_per_loop],
            .stop = &stop,
            .deadline_ns = deadline_ns,
            .target_cycles = target_cycles,
        };
        threads[spawned] = try std.Thread.spawn(.{}, orderLoopFn, .{&loop_ctxs[l]});
        spawned += 1;
    }
    for (threads[0..spawned]) |t| t.join();
    spawned = 0;

    var cycles: u32 = 0;
    var errors: usize = 0;
    for (slots) |*slot| {
        cycles += slot.cycles_done;
        errors += slot.errors;
    }
    try testing.expectEqual(@as(u32, loop_count * order_slots_per_loop * target_cycles), cycles);
    try testing.expectEqual(@as(usize, 0), errors);
}
