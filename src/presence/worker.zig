const std = @import("std");

const msgpack = @import("../msgpack_utils.zig");
const typed_doc_id = @import("../typed/doc_id.zig");
const wire_encode = @import("../wire/encode.zig");
const wire_errors = @import("../wire/errors.zig");
const Delivery = @import("../connection/send_queue.zig").Delivery;
const SendQueueType = @import("../connection/send_queue.zig").SendQueue;
const ArenaHandle = @import("../memory/strategy.zig").ArenaHandle;
const MemoryStrategy = @import("../memory/strategy.zig").MemoryStrategy;
const spscQueue = @import("../queues/spsc_queue.zig").spscQueue;
const managedThread = @import("../threading/managed_thread.zig").managedThread;
const Notifier = @import("../threading/notifier.zig").Notifier;
const Namespace = @import("manager.zig").Namespace;
const PresenceManager = @import("manager.zig").PresenceManager;
const Subscriber = @import("manager.zig").Subscriber;
const PresenceRecord = @import("record.zig").PresenceRecord;

const Allocator = std.mem.Allocator;

/// Flush policy for outgoing presence broadcasts. A broadcast fans out one
/// message per subscriber, so flushes follow the write path's count-or-time
/// batching shape.
pub const BatchConfig = struct {
    /// Max age of a batch before it is flushed, in milliseconds. While ops are
    /// pending, the worker waits out the remaining window so gaps in the
    /// producer feed coalesce into one broadcast instead of forcing a flush.
    /// `0` flushes after every processed op (batching disabled).
    timeout_ms: u32 = 8,
    /// Max pending updates per broadcast. `0` disables the cap.
    max_updates: usize = 512,
};

/// Retry cadence for flushes that retained pending state after a failure.
const flush_retry_ns: u64 = 10 * std.time.ns_per_ms;

/// A presence operation enqueued by the event loop for the dispatcher thread.
/// The `allocator` field owns any heap-allocated data inside `op` (e.g. cloned
/// patches) so that `deinit` can free them without external context.
pub const PresenceOp = struct {
    op: Op,
    allocator: Allocator,

    pub const Op = union(enum) {
        set_user: struct {
            namespace_id: i64,
            user_id: typed_doc_id.DocId,
            conn_id: u64,
            patch: msgpack.Payload,
        },
        set_shared: struct {
            namespace_id: i64,
            patch: msgpack.Payload,
            source_conn: u64,
        },
        remove_user: struct {
            namespace_id: i64,
            user_id: typed_doc_id.DocId,
            conn_id: u64,
        },
        subscribe_user: struct {
            namespace_id: i64,
            conn_id: u64,
            loop_id: u8,
            msg_id: u64,
        },
        subscribe_shared: struct {
            namespace_id: i64,
            conn_id: u64,
            loop_id: u8,
            msg_id: u64,
        },
        unsubscribe_user: struct {
            namespace_id: i64,
            conn_id: u64,
        },
        unsubscribe_shared: struct {
            namespace_id: i64,
            conn_id: u64,
        },
        remove_all_for_connection: struct {
            namespace_id: i64,
            user_id: typed_doc_id.DocId,
            conn_id: u64,
        },
    };

    pub fn deinit(self: *PresenceOp) void {
        switch (self.op) {
            .set_user => |*su| su.patch.free(self.allocator),
            .set_shared => |*ss| ss.patch.free(self.allocator),
            else => {},
        }
    }
};

pub const work_queue_type = spscQueue(PresenceOp, MemoryStrategy.AllocPool);

pub const PresenceWorker = struct {
    allocator: Allocator,
    memory_strategy: *MemoryStrategy,
    presence_manager: *PresenceManager,
    send_queue: *SendQueueType,
    notifier: Notifier,
    thread: managedThread(PresenceWorker),
    pool: MemoryStrategy.AllocPool(work_queue_type.Node),
    work_queue: work_queue_type,
    batch_timeout_ns: u64,
    batch_max_updates: usize,

    pub fn init(
        self: *PresenceWorker,
        allocator: Allocator,
        memory_strategy: *MemoryStrategy,
        presence_manager: *PresenceManager,
        send_queue: *SendQueueType,
        batch: BatchConfig,
        notifier_fn: ?*const fn (?*anyopaque) void,
        notifier_ctx: ?*anyopaque,
    ) !void {
        self.* = .{
            .allocator = allocator,
            .memory_strategy = memory_strategy,
            .presence_manager = presence_manager,
            .send_queue = send_queue,
            .notifier = Notifier.init(notifier_fn, notifier_ctx),
            .thread = managedThread(PresenceWorker).init(presence_manager.io),
            .pool = MemoryStrategy.AllocPool(work_queue_type.Node).init(allocator),
            .batch_timeout_ns = @as(u64, batch.timeout_ms) * std.time.ns_per_ms,
            .batch_max_updates = batch.max_updates,
            // SAFETY: work_queue is initialized inline below via init()
            .work_queue = undefined,
        };
        self.work_queue = try work_queue_type.init(&self.pool);
    }

    pub fn deinit(self: *PresenceWorker) void {
        while (self.work_queue.pop()) |op| {
            var op_mut = op;
            op_mut.deinit();
        }
        self.work_queue.deinit();
    }

    /// Enqueue a presence operation and wake the dispatcher thread.
    pub fn enqueue(self: *PresenceWorker, op: PresenceOp) !void {
        self.thread.lockWork();
        defer self.thread.unlockWork();
        try self.work_queue.push(op);
        self.thread.signal();
    }

    pub fn spawn(self: *PresenceWorker) !void {
        try self.thread.spawn(workerLoop, self, "presence");
    }

    pub fn stop(self: *PresenceWorker) void {
        self.thread.stop();
    }

    fn workerLoop(self: *PresenceWorker) void {
        while (!self.thread.isRequested()) {
            const first = self.work_queue.pop() orelse {
                self.thread.lockWork();
                if (!self.thread.isRequested() and !self.work_queue.hasItems()) {
                    if (self.presence_manager.pendingUpdateCount() != 0) {
                        // A previous flush retained pending state after a
                        // transient failure; retry on a bounded cadence.
                        _ = self.thread.waitForWorkTimed(flush_retry_ns);
                    } else {
                        self.thread.waitForWork();
                    }
                }
                self.thread.unlockWork();

                if (!self.thread.isRequested() and self.presence_manager.pendingUpdateCount() != 0) {
                    self.flush();
                }
                continue;
            };

            // Batch window anchored at the first op of the flush. Flush when the
            // pending-update cap is reached or when the age window elapses,
            // whichever comes first (the write path's count-or-time shape). A
            // broadcast fans out one message per subscriber, so a gap in the
            // producer feed must not force an early flush: while ops are pending,
            // the worker waits out the remaining window and absorbs late arrivals.
            const deadline_ns = std.Io.Clock.awake.now(self.presence_manager.io).toNanoseconds() + self.batch_timeout_ns;
            self.processOp(first);

            if (self.batch_timeout_ns != 0) {
                while (!self.thread.isRequested()) {
                    if (self.batch_max_updates != 0 and self.presence_manager.pendingUpdateCount() >= self.batch_max_updates) break;
                    if (std.Io.Clock.awake.now(self.presence_manager.io).toNanoseconds() >= deadline_ns) break;

                    if (self.work_queue.pop()) |op| {
                        self.processOp(op);
                        continue;
                    }

                    self.thread.lockWork();
                    if (!self.thread.isRequested() and !self.work_queue.hasItems()) {
                        const wait_now_ns = std.Io.Clock.awake.now(self.presence_manager.io).toNanoseconds();
                        if (wait_now_ns < deadline_ns) {
                            _ = self.thread.waitForWorkTimed(@intCast(deadline_ns - wait_now_ns));
                        }
                    }
                    self.thread.unlockWork();
                }
            }

            if (self.thread.isRequested()) break;
            self.flush();
        }

        // Shutdown bypasses the window and publishes everything still pending.
        while (self.work_queue.pop()) |op| {
            self.processOp(op);
        }
        self.flush();
    }

    pub fn processOp(self: *PresenceWorker, op: PresenceOp) void {
        var op_mut = op;
        defer op_mut.deinit();

        switch (op_mut.op) {
            .set_user => |su| {
                self.presence_manager.setUser(su.namespace_id, su.user_id, su.conn_id, su.patch) catch |err| {
                    std.log.err("PresenceWorker setUser failed: {}", .{err});
                };
            },
            .set_shared => |ss| {
                self.presence_manager.setShared(ss.namespace_id, ss.patch, ss.source_conn) catch |err| {
                    std.log.err("PresenceWorker setShared failed: {}", .{err});
                };
            },
            .remove_user => |ru| {
                self.presence_manager.removeConnection(ru.namespace_id, ru.user_id, ru.conn_id) catch |err| {
                    std.log.err("PresenceWorker removeConnection failed: {}", .{err});
                };
            },
            .subscribe_user => |sub| {
                self.processSubscribeUser(sub);
            },
            .subscribe_shared => |sub| {
                self.processSubscribeShared(sub);
            },
            .unsubscribe_user => |unsub| {
                self.presence_manager.onUnsubscribeUser(unsub.namespace_id, unsub.conn_id);
            },
            .unsubscribe_shared => |unsub| {
                self.presence_manager.onUnsubscribeShared(unsub.namespace_id, unsub.conn_id);
            },
            .remove_all_for_connection => |rac| {
                self.presence_manager.removeAllForConnection(rac.namespace_id, rac.user_id, rac.conn_id) catch |err| {
                    std.log.err("PresenceWorker removeAllForConnection failed: {}", .{err});
                };
            },
        }
    }

    fn processSubscribeUser(self: *PresenceWorker, sub: anytype) void {
        const info = self.presence_manager.onSubscribeUser(
            sub.namespace_id,
            sub.conn_id,
            sub.loop_id,
        ) catch |err| {
            self.sendError(sub.conn_id, sub.loop_id, sub.msg_id, wire_errors.getWireError(err));
            return;
        };

        self.sendUserSnapshot(sub, info.ns) catch |err| {
            // Only roll back a registration created by this attempt.
            if (!info.was_subscribed) self.presence_manager.onUnsubscribeUser(sub.namespace_id, sub.conn_id);
            self.sendError(sub.conn_id, sub.loop_id, sub.msg_id, wire_errors.getWireError(err));
        };
    }

    fn sendUserSnapshot(self: *PresenceWorker, sub: anytype, ns: *const Namespace) !void {
        const handle = try self.memory_strategy.acquireArenaDeferred();
        defer handle.release();

        const msg = try wire_encode.encodePresenceUserSnapshot(handle.allocator(), sub.msg_id, ns);
        try self.pushToSendQueue(sub.conn_id, sub.loop_id, msg, handle);
    }

    fn processSubscribeShared(self: *PresenceWorker, sub: anytype) void {
        const info = self.presence_manager.onSubscribeShared(
            sub.namespace_id,
            sub.conn_id,
            sub.loop_id,
        ) catch |err| {
            self.sendError(sub.conn_id, sub.loop_id, sub.msg_id, wire_errors.getWireError(err));
            return;
        };

        self.sendSharedSnapshot(sub, if (info.ns.shared) |*rec| rec else null) catch |err| {
            if (!info.was_subscribed) self.presence_manager.onUnsubscribeShared(sub.namespace_id, sub.conn_id);
            self.sendError(sub.conn_id, sub.loop_id, sub.msg_id, wire_errors.getWireError(err));
        };
    }

    fn sendSharedSnapshot(self: *PresenceWorker, sub: anytype, shared: ?*const PresenceRecord) !void {
        const handle = try self.memory_strategy.acquireArenaDeferred();
        defer handle.release();

        const msg = try wire_encode.encodePresenceSharedSnapshot(handle.allocator(), sub.msg_id, shared);
        try self.pushToSendQueue(sub.conn_id, sub.loop_id, msg, handle);
    }

    fn pushToSendQueue(self: *PresenceWorker, conn_id: u64, loop_id: u8, msg: []const u8, handle: ArenaHandle) !void {
        handle.retain();
        self.send_queue.push(loop_id, .{ .conn_id = conn_id, .data = msg, .arena = handle }) catch |err| {
            handle.release();
            return err;
        };
        self.notifier.notify();
    }

    fn sendError(self: *PresenceWorker, conn_id: u64, loop_id: u8, msg_id: u64, wire_err: wire_errors.WireError) void {
        const handle = self.memory_strategy.acquireArenaDeferred() catch |err| {
            std.log.err("PresenceWorker sendError acquire arena failed: {}", .{err});
            return;
        };
        defer handle.release();

        const err_msg = wire_encode.encodeError(handle.allocator(), msg_id, wire_err) catch |err| {
            std.log.err("PresenceWorker encodeError failed: {}", .{err});
            return;
        };
        self.pushToSendQueue(conn_id, loop_id, err_msg, handle) catch |err| {
            std.log.err("PresenceWorker sendError push failed: {}", .{err});
        };
    }

    const FlushOutcome = struct {
        cleared: bool,
        pushed: bool,
    };

    fn flushUserNamespace(self: *PresenceWorker, ns: *Namespace, alloc: Allocator, handle: ArenaHandle) FlushOutcome {
        if (ns.user_subs.count() == 0) return .{ .cleared = true, .pushed = false };
        const msg = wire_encode.encodePresenceBroadcast(alloc, ns) catch |err| {
            std.log.warn("PresenceWorker encode user broadcast failed: {}", .{err});
            return .{ .cleared = false, .pushed = false };
        };
        const pushed = self.pushBatchToSubscribers(ns.user_subs.values(), msg, handle);
        return .{ .cleared = pushed, .pushed = pushed };
    }

    fn flushSharedNamespace(self: *PresenceWorker, ns: *Namespace, alloc: Allocator, handle: ArenaHandle) FlushOutcome {
        if (ns.shared_subs.count() == 0) return .{ .cleared = true, .pushed = false };
        const rec = if (ns.shared) |*r| r else return .{ .cleared = true, .pushed = false };
        const msg = wire_encode.encodeSharedStateBroadcast(alloc, rec) catch |err| {
            std.log.warn("PresenceWorker encode shared broadcast failed: {}", .{err});
            return .{ .cleared = false, .pushed = false };
        };
        const pushed = self.pushBatchToSubscribers(ns.shared_subs.values(), msg, handle);
        return .{ .cleared = pushed, .pushed = pushed };
    }

    fn pushBatchToSubscribers(self: *PresenceWorker, subs: []const Subscriber, msg: []const u8, handle: ArenaHandle) bool {
        if (subs.len == 0) return false;
        const deliveries = handle.allocator().alloc(Delivery, subs.len) catch |err| {
            std.log.warn("PresenceWorker alloc deliveries failed: {}", .{err});
            return false;
        };
        for (subs, 0..) |sub, i| {
            deliveries[i] = .{ .conn_id = sub.conn_id, .data = msg, .loop_id = sub.loop_id };
        }

        // SendQueue.push routes items -> pushBatch, which hands one caller ref to the first
        // split entry and retains for each additional loop (send_queue.zig:109-163).
        handle.retain();
        self.send_queue.push(subs[0].loop_id, .{
            .conn_id = subs[0].conn_id,
            .data = &.{},
            .items = deliveries,
            .arena = handle,
        }) catch |err| {
            handle.release();
            std.log.warn("PresenceWorker push batch failed: {}", .{err});
            return false;
        };
        return true;
    }

    pub fn flush(self: *PresenceWorker) void {
        const pm = self.presence_manager;
        if (pm.pendingUpdateCount() == 0) {
            pm.evictExpiredGracePeriods();
            return;
        }

        const handle = self.memory_strategy.acquireArenaDeferred() catch |err| {
            std.log.warn("PresenceWorker flush acquire arena failed: {}", .{err});
            return;
        };
        defer handle.release();
        const alloc = handle.allocator();

        // Collect pending namespace ids first so namespace removals during clear*Pending never
        // invalidate a namespaces.iterator() mid-pass. At most one namespace id per pending entry.
        var ns_ids = alloc.alloc(i64, pm.pendingUpdateCount()) catch |err| {
            std.log.warn("PresenceWorker flush alloc namespace ids failed: {}", .{err});
            return;
        };
        var write_idx: usize = 0;
        var it = pm.namespaces.iterator();
        while (it.next()) |entry| {
            if (entry.value_ptr.leaves.items.len > 0 or
                entry.value_ptr.dirty_users.items.len > 0 or
                entry.value_ptr.shared_pending)
            {
                ns_ids[write_idx] = entry.key_ptr.*;
                write_idx += 1;
            }
        }
        ns_ids = ns_ids[0..write_idx];

        var pushed_any = false;
        for (ns_ids) |ns_id| {
            const ns = pm.namespaces.getPtr(ns_id) orelse continue;

            const user_outcome = if (ns.leaves.items.len > 0 or ns.dirty_users.items.len > 0)
                self.flushUserNamespace(ns, alloc, handle)
            else
                FlushOutcome{ .cleared = false, .pushed = false };
            const shared_outcome = if (ns.shared_pending)
                self.flushSharedNamespace(ns, alloc, handle)
            else
                FlushOutcome{ .cleared = false, .pushed = false };

            if (shared_outcome.cleared) pm.clearSharedPending(ns_id);
            if (user_outcome.cleared) pm.clearUserPending(ns_id);
            pushed_any = pushed_any or user_outcome.pushed or shared_outcome.pushed;
            // ns pointer must NOT be used again in this iteration after clear*Pending.
        }

        pm.evictExpiredGracePeriods();

        if (pushed_any) self.notifier.notify();
    }
};
