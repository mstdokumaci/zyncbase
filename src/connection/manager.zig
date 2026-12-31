const std = @import("std");

const authentication_subject = @import("../authentication/subject.zig");
const uws_timer = @import("../uws_timer.zig");
const wire_encode = @import("../wire/encode.zig");
const wire_errors = @import("../wire/errors.zig");
const Session = @import("../authentication/session.zig").Session;
const ArenaHandle = @import("../memory/strategy.zig").ArenaHandle;
const MemoryStrategy = @import("../memory/strategy.zig").MemoryStrategy;
const MessageHandler = @import("../message_handler.zig").MessageHandler;
const ServerMetrics = @import("../observability/metrics.zig").ServerMetrics;
const Schema = @import("../schema/types.zig").Schema;
const max_event_loop_count = @import("../thread_budget.zig").max_event_loop_count;
const Notifier = @import("../threading/notifier.zig").Notifier;
const MessageType = @import("../uwebsockets_wrapper.zig").MessageType;
const WebSocket = @import("../uwebsockets_wrapper.zig").WebSocket;
const c = @import("../uwebsockets_wrapper.zig").c;
const ActionEvent = @import("send_queue.zig").ActionEvent;
const SendQueueType = @import("send_queue.zig").SendQueue;
const Connection = @import("state.zig").Connection;
const WakeRegistry = @import("wake_registry.zig").WakeRegistry;

const Allocator = std.mem.Allocator;

/// Max bytes a single connection may accumulate in one drain pass before it is
/// closed with BACKPRESSURE_LIMIT. A lone entry larger than the cap is a single
/// message, so it is delivered as-is; an oversized entry alongside any other
/// entry is a backlog and closes the connection.
pub const max_pending_group_bytes: usize = 4 * 1024 * 1024;

/// Per-connection drain accumulator for one drain pass. Pieces live in the
/// pass's flat piece array; a group is just the head/tail of its chain.
const Group = struct {
    head: u32 = no_piece,
    tail: u32 = no_piece,
    count: usize = 0,
    bytes: usize = 0,
    dropped: usize = 0,
    over: bool = false,
};

/// One complete existing message in a drain pass. Chains are per-connection,
/// linked in pop order.
const Piece = struct {
    data: []const u8,
    next: u32 = no_piece,
};

const no_piece: u32 = std.math.maxInt(u32);

/// Per-loop reusable grouping map for drainSendQueue. Pieces and owner refs
/// stay in the reset-limited drain arena; only this map survives a pass, and
/// only up to the configured connection capacity.
const DrainScratch = struct {
    groups: std.AutoHashMapUnmanaged(u64, Group) = .empty,

    fn clear(self: *DrainScratch, allocator: Allocator, max_groups: usize) void {
        if (self.groups.count() > max_groups) {
            // More distinct ids than configured connections means stale or
            // closed targets; do not retain that burst capacity.
            self.groups.clearAndFree(allocator);
        } else if (self.groups.count() != 0) {
            self.groups.clearRetainingCapacity();
        }
    }

    fn deinit(self: *DrainScratch, allocator: Allocator) void {
        self.groups.deinit(allocator);
    }
};

fn appendPiece(
    group_allocator: Allocator,
    piece_allocator: Allocator,
    scratch: *DrainScratch,
    pieces: *std.ArrayList(Piece),
    conn_id: u64,
    data: []const u8,
) void {
    const g = scratch.groups.getOrPut(group_allocator, conn_id) catch {
        std.log.warn("drainSendQueue: group alloc failed for conn {}, dropping {} byte entry", .{ conn_id, data.len });
        return;
    };
    if (!g.found_existing) g.value_ptr.* = .{};
    if (g.value_ptr.over) {
        // Cap already crossed: drop further deliveries instead of accumulating
        // so this pass stays bounded no matter how far behind the client is.
        g.value_ptr.dropped += 1;
        return;
    }
    std.debug.assert(pieces.items.len < no_piece);
    const index: u32 = @intCast(pieces.items.len);
    pieces.append(piece_allocator, .{ .data = data }) catch {
        std.log.warn("drainSendQueue: group append failed for conn {}, dropping {} byte entry", .{ conn_id, data.len });
        return;
    };
    if (g.value_ptr.count == 0) {
        g.value_ptr.head = index;
    } else {
        pieces.items[g.value_ptr.tail].next = index;
    }
    g.value_ptr.tail = index;
    g.value_ptr.count += 1;
    g.value_ptr.bytes += data.len;
    const lone_oversized = g.value_ptr.count == 1 and data.len > max_pending_group_bytes;
    if (!lone_oversized and g.value_ptr.bytes > max_pending_group_bytes) g.value_ptr.over = true;
}

/// ConnectionManager handles the lifecycle of client sessions and acts as a relay
/// between the raw network events and the application logic (MessageHandler).
pub const ConnectionManager = struct {
    const Map = std.AutoHashMapUnmanaged(u64, *Connection);
    const LoopShard = struct {
        map: Map = .empty,
        mutex: std.Io.Mutex = .init,
    };
    const TokenSweepCtx = struct {
        manager: *ConnectionManager,
        loop_id: u8,
    };
    /// Top two bits of a connection id carry the owning loop.
    const loop_id_shift: u6 = 62;

    io: std.Io,
    allocator: Allocator,
    memory_strategy: *MemoryStrategy,
    message_handler: *MessageHandler,

    /// Per-reactor maps; reactors never contend on another loop's mutex.
    shards: [max_event_loop_count]LoopShard,

    /// Source of the low 62 bits of process-unique connection ids.
    next_conn_id: std.atomic.Value(u64) = .init(1),

    /// Guards admission limits and subject counts, not per-loop maps.
    admission_mutex: std.Io.Mutex = .init,

    max_connections: usize,
    max_connections_per_subject: usize,
    /// Open connection counts keyed by authenticated subject external id.
    subject_connection_counts: std.StringHashMapUnmanaged(usize) = .empty,

    /// Pre-encoded SchemaSync message sent to every new connection on open.
    schema_sync_msg: []const u8,

    /// Grace period for expired tokens (seconds), used by the timer sweep.
    token_grace_period_seconds: u32,

    /// uWS timers for periodic token expiry sweeps (one per event loop).
    token_sweep_timers: [max_event_loop_count]?*c.struct_us_timer_t = @splat(null),
    token_sweep_ctx: [max_event_loop_count]TokenSweepCtx,

    /// Wake handles by loop id, used to kick the owning reactor after a queued
    /// cross-loop send. Owned by the server and initialized before any worker
    /// can notify; null only in tests that never wake a reactor.
    wake_registry: ?*WakeRegistry = null,
    /// Atomic connection count for cheap shutdown polling (maintained alongside map count).
    active_connection_count: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),

    /// Notifier fired when the last connection closes during shutdown.
    last_conn_notifier: Notifier = .{},

    /// Reusable scratch for drainSendQueue grouping and frame concatenation.
    drain_arenas: [max_event_loop_count]std.heap.ArenaAllocator,
    drain_concat_buffers: [max_event_loop_count]std.ArrayList(u8),
    drain_scratches: [max_event_loop_count]DrainScratch = @splat(.{}),

    /// Queue used by sendToConnection to reach a connection owned by another
    /// reactor. Null only before the server wires it.
    send_queue: ?*SendQueueType = null,

    metrics: ?*ServerMetrics = null,

    pub fn setMetrics(self: *ConnectionManager, metrics: ?*ServerMetrics) void {
        self.metrics = metrics;
    }
    pub fn setSendQueue(self: *ConnectionManager, send_queue: ?*SendQueueType) void {
        self.send_queue = send_queue;
    }
    pub fn setWakeRegistry(self: *ConnectionManager, wake_registry: ?*WakeRegistry) void {
        self.wake_registry = wake_registry;
    }
    fn wakeLoop(self: *ConnectionManager, loop_id: u8) void {
        if (self.wake_registry) |registry| registry.wake(loop_id);
    }

    pub fn loopOf(conn_id: u64) u8 {
        return @intCast(conn_id >> loop_id_shift);
    }

    fn makeConnId(self: *ConnectionManager, loop_id: u8) u64 {
        std.debug.assert(loop_id < max_event_loop_count);
        const seq = self.next_conn_id.fetchAdd(1, .monotonic);
        std.debug.assert(seq < (@as(u64, 1) << loop_id_shift));
        return seq | (@as(u64, loop_id) << loop_id_shift);
    }

    fn shardForLoop(self: *ConnectionManager, loop_id: u8) *LoopShard {
        std.debug.assert(loop_id < max_event_loop_count);
        return &self.shards[loop_id];
    }

    pub fn init(
        self: *ConnectionManager,
        io: std.Io,
        allocator: Allocator,
        memory_strategy: *MemoryStrategy,
        message_handler: *MessageHandler,
        schema: *const Schema,
        max_connections: usize,
        max_connections_per_subject: usize,
        token_grace_period_seconds: u32,
    ) !void {
        // Pre-build SchemaSync message once at startup
        const schema_sync_msg = try wire_encode.encodeSchemaSync(allocator, schema);

        self.* = .{
            .io = io,
            .allocator = allocator,
            .memory_strategy = memory_strategy,
            .message_handler = message_handler,
            .shards = std.mem.zeroes([max_event_loop_count]LoopShard),
            .max_connections = max_connections,
            .max_connections_per_subject = max_connections_per_subject,
            .schema_sync_msg = schema_sync_msg,
            .token_grace_period_seconds = token_grace_period_seconds,
            // SAFETY: populated for every loop in the loop below before any drain runs.
            .drain_arenas = undefined,
            .drain_concat_buffers = std.mem.zeroes([max_event_loop_count]std.ArrayList(u8)),
            .metrics = null,
            // SAFETY: populated for every loop in the loop below before any timer uses it.
            .token_sweep_ctx = undefined,
        };
        for (0..max_event_loop_count) |i| {
            self.drain_arenas[i] = std.heap.ArenaAllocator.init(allocator);
            self.token_sweep_ctx[i] = .{ .manager = self, .loop_id = @intCast(i) };
        }
    }

    pub fn deinit(self: *ConnectionManager) void {
        self.stopTokenSweepTimer();
        for (&self.drain_arenas) |*arena| arena.deinit();
        for (&self.drain_concat_buffers) |*buffer| buffer.deinit(self.allocator);
        for (&self.drain_scratches) |*scratch| scratch.deinit(self.allocator);

        // Swap every shard without allocating; teardown can re-enter the
        // registry (sendToConnection) and the actions service, so run it unlocked.
        var drained: [max_event_loop_count]Map = @splat(.empty);
        self.admission_mutex.lockUncancelable(self.io);
        for (&self.shards, &drained) |*shard, *dst| {
            shard.mutex.lockUncancelable(self.io);
            defer shard.mutex.unlock(self.io);
            dst.* = shard.map;
            shard.map = .empty;
        }
        self.admission_mutex.unlock(self.io);

        for (&drained) |*map| {
            var it = map.iterator();
            while (it.next()) |entry| {
                const conn = entry.value_ptr.*;
                // Ensure all logical cleanup (unsubscriptions) is performed before manager shuts down
                self.message_handler.teardownSession(conn);
                if (conn.release()) {
                    self.memory_strategy.releaseConnection(conn);
                }
            }
            map.deinit(self.allocator);
        }

        var counts_it = self.subject_connection_counts.iterator();
        while (counts_it.next()) |entry| self.allocator.free(entry.key_ptr.*);
        self.subject_connection_counts.deinit(self.allocator);

        self.allocator.free(self.schema_sync_msg);
    }

    /// Subjects excluded from the per-subject cap: anonymous ids can rotate
    /// freely, and service workers are infrastructure that may pool.
    fn countableSubject(sess: Session) ?[]const u8 {
        if (sess.is_anonymous) return null;
        if (authentication_subject.isService(sess.external_id)) return null;
        return sess.external_id;
    }

    /// Caller holds `admission_mutex`. Returns false when the subject is at its cap.
    fn admitSubjectLocked(self: *ConnectionManager, subject: []const u8) !bool {
        const gop = try self.subject_connection_counts.getOrPut(self.allocator, subject);
        if (gop.found_existing) {
            if (gop.value_ptr.* >= self.max_connections_per_subject) return false;
            gop.value_ptr.* += 1;
            return true;
        }
        const key = self.allocator.dupe(u8, subject) catch |err| {
            self.subject_connection_counts.removeByPtr(gop.key_ptr);
            return err;
        };
        gop.key_ptr.* = key;
        gop.value_ptr.* = 1;
        return true;
    }

    /// Caller holds `admission_mutex`. Missing counts are a no-op.
    fn releaseSubjectLocked(self: *ConnectionManager, subject: []const u8) void {
        const count_ptr = self.subject_connection_counts.getPtr(subject) orelse return;
        if (count_ptr.* > 1) {
            count_ptr.* -= 1;
            return;
        }
        if (self.subject_connection_counts.fetchRemove(subject)) |entry| self.allocator.free(entry.key);
    }

    pub fn onOpen(self: *ConnectionManager, ws: *WebSocket) !void {
        // Assigned before anything else: rejected opens burn an id, and onClose
        // reads it back. Never reused, so a stale queued delivery cannot match.
        const conn_id = self.makeConnId(ws.loop_id);
        ws.setConnId(conn_id);

        var sess = ws.takeSession() orelse {
            std.log.warn("Rejecting connection {}: missing session", .{conn_id});
            ws.close();
            return error.MissingSession;
        };
        var sess_transferred = false;
        errdefer if (!sess_transferred) sess.deinit(self.allocator);
        if (sess.external_id.len == 0) {
            std.log.warn("Rejecting connection {}: empty external identity", .{conn_id});
            ws.close();
            return error.MissingSession;
        }

        // The locks cover only admission and the shard map insert. They must be
        // released before any socket send/end: µWS fires the close handler
        // synchronously from end(), and onClose re-locks them, so sending under
        // them self-deadlocks the event loop thread.
        const OpenOutcome = union(enum) {
            conn: *Connection,
            global_limit,
            subject_limit,
        };
        const shard = self.shardForLoop(ws.loop_id);
        const outcome: OpenOutcome = blk: {
            self.admission_mutex.lockUncancelable(self.io);
            defer self.admission_mutex.unlock(self.io);

            if (self.active_connection_count.load(.acquire) >= self.max_connections) break :blk .global_limit;

            var admitted_subject: ?[]const u8 = null;
            if (self.max_connections_per_subject != 0) {
                if (countableSubject(sess)) |subject| {
                    if (!try self.admitSubjectLocked(subject)) break :blk .subject_limit;
                    admitted_subject = subject;
                }
            }
            errdefer if (admitted_subject) |subject| self.releaseSubjectLocked(subject);

            const acquired = try self.memory_strategy.acquireConnection();
            errdefer {
                // Release the subject before the connection: its slice borrows
                // sess.external_id, which the pooled connection may free first.
                if (admitted_subject) |subject| {
                    self.releaseSubjectLocked(subject);
                    admitted_subject = null;
                }
                if (acquired.release()) {
                    self.memory_strategy.releaseConnection(acquired);
                }
            }

            acquired.activate(self.io, conn_id, ws.*);
            acquired.setSession(sess);
            sess_transferred = true;

            shard.mutex.lockUncancelable(self.io);
            defer shard.mutex.unlock(self.io);
            try shard.map.put(self.allocator, conn_id, acquired);
            _ = self.active_connection_count.fetchAdd(1, .acq_rel);
            break :blk .{ .conn = acquired };
        };

        const live_conn = switch (outcome) {
            .conn => |conn| conn,
            .global_limit => {
                std.log.warn("Rejecting connection {}: limit reached", .{conn_id});
                sess.deinit(self.allocator);
                sendDisconnectAndEnd(ws, self.allocator, "MAX_CONNECTIONS", "Server connection limit reached.", 4005, self.metrics);
                return;
            },
            .subject_limit => {
                std.log.warn("Rejecting connection {}: subject limit reached", .{conn_id});
                sess.deinit(self.allocator);
                sendDisconnectAndEnd(ws, self.allocator, "MAX_CONNECTIONS", "Too many connections for this subject.", 4005, self.metrics);
                return;
            },
        };
        if (self.metrics) |m| m.recordConnectionOpen(ws.loop_id);
        std.log.info("Client connected: id={}", .{conn_id});

        // Give the owning socket direct access before any send that can close it.
        ws.setConnection(live_conn);
        live_conn.ws.setConnection(live_conn);
        live_conn.send(self.schema_sync_msg) catch {
            std.log.warn("Connection {}: dropped on schema_sync message, closing", .{conn_id});
            self.message_handler.sendServerDisconnectAndClose(live_conn, "BACKPRESSURE_LIMIT", "Outbound buffer limit exceeded.", 4004);
            return;
        };
        if (self.metrics) |m| m.recordMessageSent(ws.loop_id);
    }

    /// Entry point for WebSocket message events
    pub fn onMessage(self: *ConnectionManager, ws: *WebSocket, data: []const u8, msg_type: MessageType) void {
        const conn_id = ws.getConnId();

        if (self.metrics) |m| m.recordMessageReceived(ws.loop_id);

        // Thread-safe lookup with reference counting
        const conn = if (ws.conn) |existing| blk: {
            std.debug.assert(existing.id == conn_id and existing.loop_id == ws.loop_id);
            existing.acquire();
            break :blk existing;
        } else blk: {
            const shard = self.shardForLoop(ws.loop_id);
            shard.mutex.lockUncancelable(self.io);
            defer shard.mutex.unlock(self.io);
            const existing = shard.map.get(conn_id) orelse return;
            existing.acquire();
            break :blk existing;
        };

        // Release the connection after message handling
        defer if (conn.release()) self.memory_strategy.releaseConnection(conn);

        // Binary MessagePack is the only supported frame type: close per RFC 6455 with 1003.
        // Note: end() fires onClose synchronously; the local ref above keeps conn alive until
        // the defer runs. Do not touch conn or ws after conn.end().
        if (msg_type != .binary) {
            conn.end(1003);
            return;
        }

        self.message_handler.handleMessage(conn, data) catch |err| {
            std.log.debug("MessageHandler error for connection {}: {}", .{ conn_id, err });
        };
    }

    /// Entry point for WebSocket close events
    pub fn onClose(self: *ConnectionManager, ws: *WebSocket, code: i32, reason: []const u8) void {
        const conn_id = ws.getConnId();
        // Clear before releasing the map's last reference: no later callback
        // on this socket may dereference the connection.
        ws.setConnection(null);

        const shard = self.shardForLoop(ws.loop_id);
        const Removal = struct {
            conn: *Connection,
            was_last: bool,
        };
        const maybe_removed: ?Removal = blk: {
            self.admission_mutex.lockUncancelable(self.io);
            defer self.admission_mutex.unlock(self.io);
            shard.mutex.lockUncancelable(self.io);
            defer shard.mutex.unlock(self.io);
            const removed = shard.map.fetchRemove(conn_id) orelse break :blk null;
            // Read the subject under the claims lock before teardown frees it.
            const conn = removed.value;
            conn.lockClaims();
            defer conn.unlockClaims();
            if (conn.session) |sess| {
                if (countableSubject(sess)) |subject| self.releaseSubjectLocked(subject);
            }
            break :blk .{
                .conn = conn,
                .was_last = self.active_connection_count.fetchSub(1, .acq_rel) == 1,
            };
        };

        if (maybe_removed) |removed| {
            const conn = removed.conn;
            conn.ws.setConnection(null);

            // Perform full session teardown (unsubscriptions and metadata clearing)
            self.message_handler.teardownSession(conn);

            if (conn.release()) {
                self.memory_strategy.releaseConnection(conn);
            }
            if (removed.was_last) {
                self.last_conn_notifier.notify();
            }
            std.log.info("Client disconnected: id={} code={} reason={f}", .{ conn_id, code, std.zig.fmtString(reason) });
        }
    }

    /// Helper to get a stable reference to a connection (increments refcount)
    pub fn acquireConnection(self: *ConnectionManager, id: u64) !*Connection {
        const shard = &self.shards[loopOf(id)];
        shard.mutex.lockUncancelable(self.io);
        defer shard.mutex.unlock(self.io);
        const conn = shard.map.get(id) orelse return error.ConnectionNotFound;
        conn.acquire();
        return conn;
    }

    fn sendOrClose(conn: *Connection, data: []const u8, message_handler: *MessageHandler, metrics: ?*ServerMetrics, count: u64) void {
        conn.send(data) catch |err| {
            std.log.warn("Connection {} send failed ({}), closing", .{ conn.id, err });
            message_handler.sendServerDisconnectAndClose(conn, "BACKPRESSURE_LIMIT", "Outbound buffer limit exceeded.", 4004);
            return;
        };
        if (metrics) |m| {
            m.recordMessagesSent(conn.loop_id, count);
            m.recordWsFrame(conn.loop_id, data.len);
        }
    }

    /// Queue a message for delivery on the connection's owning reactor. Safe
    /// from any thread: the bytes are copied into an arena and the owning loop
    /// performs the send during its drain. Used for low-rate control messages
    /// (action replies and errors); worker fanout carries the loop id instead.
    pub fn sendToConnection(self: *ConnectionManager, conn_id: u64, data: []const u8) void {
        const send_queue = self.send_queue orelse return;
        const loop_id = blk: {
            const conn = self.acquireConnection(conn_id) catch return;
            defer if (conn.release()) self.memory_strategy.releaseConnection(conn);
            break :blk conn.loop_id;
        };
        const handle = self.memory_strategy.acquireArenaDeferred() catch |err| {
            std.log.warn("sendToConnection: arena acquire failed for conn {}: {}", .{ conn_id, err });
            return;
        };
        defer handle.release();
        const copy = handle.allocator().dupe(u8, data) catch |err| {
            std.log.warn("sendToConnection: copy failed for conn {}: {}", .{ conn_id, err });
            return;
        };
        handle.retain();
        send_queue.push(loop_id, .{ .conn_id = conn_id, .data = copy, .arena = handle }) catch |err| {
            std.log.warn("sendToConnection: queue push failed for conn {}: {}", .{ conn_id, err });
            handle.release();
            return;
        };
        self.wakeLoop(loop_id);
    }

    /// Queue cross-loop worker action work for `loop_id`'s owning reactor. Safe
    /// from any thread; no-op once `send_queue` is unwired during shutdown.
    pub fn pushActionEvent(self: *ConnectionManager, loop_id: u8, event: ActionEvent) void {
        const send_queue = self.send_queue orelse return;
        const handle = self.memory_strategy.acquireArenaDeferred() catch |err| {
            std.log.warn("pushActionEvent: arena acquire failed: {}", .{err});
            return;
        };
        defer handle.release();
        const alloc = handle.allocator();
        const stored = alloc.create(ActionEvent) catch return;
        stored.* = event;
        if (event.frame.len > 0) {
            stored.frame = alloc.dupe(u8, event.frame) catch return;
        }
        handle.retain();
        send_queue.push(loop_id, .{
            .conn_id = event.worker_conn_id,
            .data = &.{},
            .arena = handle,
            .action_event = stored,
        }) catch |err| {
            std.log.warn("pushActionEvent: queue push failed for worker {}: {}", .{ event.worker_conn_id, err });
            handle.release();
            return;
        };
        self.wakeLoop(loop_id);
    }

    /// Deliver everything already queued for the connection's reactor. Must be
    /// called on that reactor. Used to put earlier frames ahead of a direct
    /// response the caller is about to send.
    pub fn drainOwningLoop(self: *ConnectionManager, conn_id: u64) void {
        const send_queue = self.send_queue orelse return;
        const loop_id = blk: {
            const conn = self.acquireConnection(conn_id) catch return;
            defer if (conn.release()) self.memory_strategy.releaseConnection(conn);
            break :blk conn.loop_id;
        };
        self.drainSendQueue(send_queue, loop_id);
    }
    /// Drain SendQueue and send messages to connections. Must be called from event loop thread.
    /// Called in notifyPostHandler after dispatcher polls.
    /// Groups entries by conn_id and sends each group as ONE concatenated
    /// frame: complete msgpack messages are byte-concatenated in pop order.
    /// The client decodes multiple messages per frame (decodeMulti).
    /// A connection that accumulates more than `max_pending_group_bytes` in one
    /// pass is dropped and closed with BACKPRESSURE_LIMIT.
    pub fn drainSendQueue(self: *ConnectionManager, send_queue: *SendQueueType, loop_id: usize) void {
        std.debug.assert(loop_id < self.drain_arenas.len);
        _ = self.drain_arenas[loop_id].reset(.{ .retain_with_limit = max_pending_group_bytes });
        const alloc = self.drain_arenas[loop_id].allocator();

        const scratch = &self.drain_scratches[loop_id];
        scratch.clear(self.allocator, self.max_connections);

        // Pieces and owner refs live in this pass's arena; the retained groups
        // map only holds indices into it.
        var pieces: std.ArrayList(Piece) = .empty;
        var owners: std.ArrayList(ArenaHandle) = .empty;
        defer {
            for (owners.items) |owner| owner.release();
            owners.deinit(alloc);
        }

        // Phase 1: pop all entries, group deliveries by conn_id, capped per connection.
        var popped: usize = 0;
        while (send_queue.popFrom(loop_id)) |entry| {
            popped += 1;
            owners.append(alloc, entry.arena) catch {
                std.log.warn("drainSendQueue: owner append failed for conn {}, dropping {} byte entry", .{ entry.conn_id, entry.data.len });
                entry.deinit();
                continue;
            };
            if (entry.items) |items| {
                for (items) |delivery| {
                    std.debug.assert(delivery.loop_id == loop_id);
                    appendPiece(self.allocator, alloc, scratch, &pieces, delivery.conn_id, delivery.data);
                }
            } else if (entry.resolution) |apply| {
                // Session-resolution outcome: apply the scope change on this
                // owning loop and encode its response in pop order.
                const conn = self.acquireConnection(entry.conn_id) catch |err| {
                    std.log.debug("drainSendQueue: resolution for unavailable connection {}: {}", .{ entry.conn_id, err });
                    continue;
                };
                const bytes = self.message_handler.applyResolutionOutcome(conn, apply, alloc);
                if (conn.release()) self.memory_strategy.releaseConnection(conn);
                if (bytes) |b| appendPiece(self.allocator, alloc, scratch, &pieces, entry.conn_id, b);
            } else if (entry.action_event) |ev| {
                // Applied on this loop's local pending tables; settled frames
                // enqueue to this loop's send queue and drain in this same pass.
                self.message_handler.applyActionEvent(@intCast(loop_id), ev, alloc);
            } else {
                appendPiece(self.allocator, alloc, scratch, &pieces, entry.conn_id, entry.data);
            }
        }

        if (popped > 0) if (self.metrics) |m| m.recordSendDrain(@intCast(loop_id));

        // Phase 2: per connection, concatenate the group into one frame and send.
        const concat = &self.drain_concat_buffers[loop_id];
        concat.clearRetainingCapacity();
        var it = scratch.groups.iterator();
        while (it.next()) |kv| {
            const conn_id = kv.key_ptr.*;
            const group = kv.value_ptr;

            // Skip groups whose only delivery failed to allocate a piece.
            if (group.count == 0) continue;

            const conn = self.acquireConnection(conn_id) catch |err| {
                // Connection gone: its deliveries are dropped; owners are
                // released by the defer above.
                std.log.debug("drainSendQueue: connection {} unavailable: {}", .{ conn_id, err });
                continue;
            };
            defer if (conn.release()) self.memory_strategy.releaseConnection(conn);

            if (group.over) {
                // The client is not draining fast enough. Drop the backlog
                // rather than writing it to a peer we are about to close: the
                // close is terminal and reconnect resubscribes from scratch.
                std.log.warn("Connection {}: send backlog exceeded {} bytes ({} entries held, {} dropped), closing", .{
                    conn_id,
                    max_pending_group_bytes,
                    group.count,
                    group.dropped,
                });
                self.message_handler.sendServerDisconnectAndClose(conn, "BACKPRESSURE_LIMIT", "Outbound buffer limit exceeded.", 4004);
                continue;
            }

            if (self.metrics) |m| m.recordDrainGroup(@intCast(loop_id));
            sendPiecesOrClose(conn, pieces.items, group, self.allocator, concat, self.message_handler, self.metrics);
        }
    }

    /// Send ServerDisconnect only to connections owned by one event loop.
    pub fn sendDisconnectToAllForLoop(self: *ConnectionManager, loop_id: u8, code: []const u8, message: []const u8, close_code: u16) void {
        self.sendDisconnectToAllFiltered(loop_id, code, message, close_code);
    }
    fn sendDisconnectToAllFiltered(self: *ConnectionManager, filter: ?u8, code: []const u8, message: []const u8, close_code: u16) void {
        const msg = wire_encode.encodeServerDisconnect(self.allocator, code, message) catch |err| blk: {
            std.log.err("Failed to encode ServerDisconnect: {}", .{err});
            break :blk null;
        };
        defer if (msg) |bytes| self.allocator.free(bytes);

        var connections = std.ArrayList(*Connection).empty;
        defer connections.deinit(self.allocator);

        const start: usize = if (filter) |loop_id| loop_id else 0;
        const end: usize = if (filter) |loop_id| loop_id + 1 else max_event_loop_count;
        for (start..end) |loop_index| {
            const shard = &self.shards[loop_index];
            shard.mutex.lockUncancelable(self.io);
            defer shard.mutex.unlock(self.io);
            var it = shard.map.valueIterator();
            while (it.next()) |state| {
                const conn = state.*;
                conn.acquire();
                connections.append(self.allocator, conn) catch |err| {
                    std.log.err("Failed to add connection to disconnect list: {}", .{err});
                    if (conn.release()) {
                        self.memory_strategy.releaseConnection(conn);
                    }
                };
            }
        }

        for (connections.items) |conn| {
            if (msg) |bytes| {
                if (conn.send(bytes)) {
                    if (self.metrics) |m| m.recordMessageSent(conn.loop_id);
                } else |err| {
                    std.log.warn("Failed to send ServerDisconnect to connection {}: {}", .{ conn.id, err });
                }
            }
            conn.end(close_code);
            if (conn.release()) {
                self.memory_strategy.releaseConnection(conn);
            }
        }
    }

    pub fn countForLoop(self: *ConnectionManager, loop_id: u8) usize {
        const shard = self.shardForLoop(loop_id);
        shard.mutex.lockUncancelable(self.io);
        defer shard.mutex.unlock(self.io);
        return shard.map.count();
    }
    pub fn sweepExpiredTokens(self: *ConnectionManager, loop_id: u8) void {
        const now = std.Io.Clock.real.now(self.io).toSeconds();
        const grace_period_seconds = self.token_grace_period_seconds;
        const ExpiryAction = struct {
            conn: *Connection,
            notify: bool,
            close: bool,
        };
        var actions: std.ArrayList(ExpiryAction) = .empty;
        defer actions.deinit(self.allocator);
        var should_notify = false;
        var should_close = false;

        const shard = self.shardForLoop(loop_id);
        shard.mutex.lockUncancelable(self.io);

        var it = shard.map.valueIterator();
        while (it.next()) |state| {
            const conn = state.*;
            if (conn.session) |sess| {
                if (!sess.is_anonymous and now >= sess.token_expires_at) {
                    const close = now >= sess.token_expires_at + @as(i64, @intCast(grace_period_seconds));
                    const notify = !conn.token_expiry_notified;
                    if (!notify and !close) continue;
                    conn.acquire();
                    actions.append(self.allocator, .{ .conn = conn, .notify = notify, .close = close }) catch |err| {
                        std.log.err("Failed to add expired connection to sweep list: {}", .{err});
                        if (conn.release()) {
                            self.memory_strategy.releaseConnection(conn);
                        }
                        continue;
                    };
                    if (notify) conn.token_expiry_notified = true;
                    should_notify = should_notify or notify;
                    should_close = should_close or close;
                }
            }
        }

        shard.mutex.unlock(self.io);

        var notify_msg: ?[]const u8 = null;
        var disconnect_msg: ?[]const u8 = null;
        if (should_notify) {
            notify_msg = wire_encode.encodeError(self.allocator, null, wire_errors.getWireError(error.TokenExpired)) catch |err| blk: {
                std.log.err("Failed to encode TOKEN_EXPIRED notification: {}", .{err});
                break :blk null;
            };
        }
        if (should_close) {
            disconnect_msg = wire_encode.encodeServerDisconnect(self.allocator, "TOKEN_EXPIRED", "Your authentication token has expired.") catch |err| blk: {
                std.log.err("Failed to encode TOKEN_EXPIRED disconnect: {}", .{err});
                break :blk null;
            };
        }
        defer if (notify_msg) |bytes| self.allocator.free(bytes);
        defer if (disconnect_msg) |bytes| self.allocator.free(bytes);

        for (actions.items) |action| {
            const conn = action.conn;
            var backpressure_close = false;
            if (action.notify) {
                if (notify_msg) |bytes| {
                    if (conn.send(bytes)) {
                        if (self.metrics) |m| {
                            m.recordErrorSent(conn.loop_id);
                            m.recordMessageSent(conn.loop_id);
                        }
                    } else |err| {
                        std.log.warn("Failed to notify connection {} about token expiry: {}", .{ conn.id, err });
                        self.message_handler.sendServerDisconnectAndClose(conn, "BACKPRESSURE_LIMIT", "Outbound buffer limit exceeded.", 4004);
                        backpressure_close = true;
                    }
                } else if (!action.close) {
                    shard.mutex.lockUncancelable(self.io);
                    conn.token_expiry_notified = false;
                    shard.mutex.unlock(self.io);
                }
            }
            if (action.close and !backpressure_close) {
                if (disconnect_msg) |bytes| {
                    if (conn.send(bytes)) {
                        if (self.metrics) |m| m.recordMessageSent(conn.loop_id);
                    } else |err| {
                        std.log.warn("Failed to send TOKEN_EXPIRED to connection {}: {}", .{ conn.id, err });
                    }
                }
                conn.end(4006);
            }
            if (conn.release()) {
                self.memory_strategy.releaseConnection(conn);
            }
        }
    }

    pub fn setLastConnectionNotifier(self: *ConnectionManager, n: Notifier) void {
        self.last_conn_notifier = n;
    }

    pub fn startTokenSweepTimer(self: *ConnectionManager, loop_id: u8, loop: *c.struct_us_loop_t) !void {
        std.debug.assert(loop_id < max_event_loop_count);
        self.token_sweep_timers[loop_id] = try uws_timer.startTimer(TokenSweepCtx, &self.token_sweep_ctx[loop_id], loop, tokenSweepCallback, 15_000, 15_000);
    }
    pub fn stopTokenSweepTimer(self: *ConnectionManager) void {
        for (&self.token_sweep_timers) |*timer| uws_timer.stopTimer(timer);
    }
    /// Must be called on the owning loop.
    pub fn stopTokenSweepTimerForLoop(self: *ConnectionManager, loop_id: u8) void {
        std.debug.assert(loop_id < max_event_loop_count);
        uws_timer.stopTimer(&self.token_sweep_timers[loop_id]);
    }
    fn tokenSweepCallback(t: ?*c.struct_us_timer_t) callconv(.c) void {
        const timer = t orelse return;
        const ctx = uws_timer.extractPtr(TokenSweepCtx, timer);
        ctx.manager.sweepExpiredTokens(ctx.loop_id);
    }
};

fn sendDisconnectAndEnd(ws: *WebSocket, allocator: Allocator, code: []const u8, message: []const u8, close_code: u16, metrics: ?*ServerMetrics) void {
    defer ws.end(close_code);
    const payload = wire_encode.encodeServerDisconnect(allocator, code, message) catch return;
    defer allocator.free(payload);
    switch (ws.send(payload, .binary)) {
        .success, .backpressure => {
            if (metrics) |m| m.recordMessageSent(ws.loop_id);
        },
        .dropped => {},
    }
}

/// Send a group of complete messages as a single frame in pop order. A lone
/// message is sent directly without copying. Falls back to per-message sends
/// if the concat buffer cannot be allocated (graceful degradation). The caller
/// releases entry arenas after this returns; uWS copies synchronously.
fn sendPiecesOrClose(
    conn: *Connection,
    pieces: []const Piece,
    group: *const Group,
    owner_alloc: Allocator,
    concat: *std.ArrayList(u8),
    message_handler: *MessageHandler,
    metrics: ?*ServerMetrics,
) void {
    if (group.count == 1) {
        ConnectionManager.sendOrClose(conn, pieces[group.head].data, message_handler, metrics, 1);
        return;
    }

    const total = group.bytes;
    concat.clearRetainingCapacity();
    concat.ensureTotalCapacity(owner_alloc, total) catch {
        var index = group.head;
        while (index != no_piece) : (index = pieces[index].next) {
            ConnectionManager.sendOrClose(conn, pieces[index].data, message_handler, metrics, 1);
        }
        return;
    };
    // Capacity was ensured above, so fill the reserved slice in place.
    concat.items.len = total;
    var offset: usize = 0;
    var index = group.head;
    while (index != no_piece) : (index = pieces[index].next) {
        const data = pieces[index].data;
        @memcpy(concat.items[offset..][0..data.len], data);
        offset += data.len;
    }
    std.debug.assert(offset == total);

    ConnectionManager.sendOrClose(conn, concat.items, message_handler, metrics, @intCast(group.count));
    if (concat.capacity > max_pending_group_bytes) {
        concat.deinit(owner_alloc);
        concat.* = .empty;
    }
}
