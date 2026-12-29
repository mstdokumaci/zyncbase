const std = @import("std");

const msgpack = @import("../msgpack_utils.zig");
const schema_system = @import("../schema/system.zig");
const schema_types = @import("../schema/types.zig");
const thread_budget = @import("../thread_budget.zig");
const typed = @import("../typed/types.zig");
const wire_encode = @import("../wire/encode.zig");
const Delivery = @import("../connection/send_queue.zig").Delivery;
const SendQueueType = @import("../connection/send_queue.zig").SendQueue;
const ArenaHandle = @import("../memory/strategy.zig").ArenaHandle;
const MemoryStrategy = @import("../memory/strategy.zig").MemoryStrategy;
const managedThread = @import("../threading/managed_thread.zig").managedThread;
const Notifier = @import("../threading/notifier.zig").Notifier;
const workerPool = @import("../threading/worker_pool.zig").workerPool;
const ChangeBatch = @import("change_queue.zig").ChangeBatch;
const ChangeQueue = @import("change_queue.zig").ChangeQueue;
const OwnedRecordChange = @import("change_queue.zig").OwnedRecordChange;
const RecordChange = @import("engine.zig").RecordChange;
const SubscriptionEngine = @import("engine.zig").SubscriptionEngine;
const MessageCache = @import("message_cache.zig").MessageCache;

const Allocator = std.mem.Allocator;
const Payload = msgpack.Payload;
const max_event_loop_count = thread_budget.max_event_loop_count;
const MatchOp = SubscriptionEngine.MatchOp;

pub const SubscriptionWorkerPool = struct {
    pool: workerPool(SubscriptionWorker),
    change_queue: *ChangeQueue,
    subscription_engine: *SubscriptionEngine,
    memory_strategy: *MemoryStrategy,
    schema: *const schema_types.Schema,
    send_queue: *SendQueueType,
    notifier: Notifier,
    allocator: Allocator,

    pub fn init(
        allocator: Allocator,
        num_workers: usize,
        change_queue: *ChangeQueue,
        subscription_engine: *SubscriptionEngine,
        memory_strategy: *MemoryStrategy,
        schema: *const schema_types.Schema,
        send_queue: *SendQueueType,
        notifier_fn: ?*const fn (?*anyopaque) void,
        notifier_ctx: ?*anyopaque,
    ) !SubscriptionWorkerPool {
        var pool = try workerPool(SubscriptionWorker).init(allocator, num_workers);
        errdefer pool.deinit();

        for (pool.workers, 0..) |*w, i| {
            w.* = SubscriptionWorker.init(
                i,
                change_queue,
                subscription_engine,
                memory_strategy,
                schema,
                send_queue,
                notifier_fn,
                notifier_ctx,
            );
        }

        return .{
            .pool = pool,
            .change_queue = change_queue,
            .subscription_engine = subscription_engine,
            .memory_strategy = memory_strategy,
            .schema = schema,
            .send_queue = send_queue,
            .notifier = Notifier.init(notifier_fn, notifier_ctx),
            .allocator = allocator,
        };
    }

    pub fn start(self: *SubscriptionWorkerPool) !void {
        try self.pool.start();
    }

    pub fn stop(self: *SubscriptionWorkerPool) void {
        self.change_queue.shutdown();
        self.pool.stop();
    }

    pub fn deinit(self: *SubscriptionWorkerPool) void {
        self.pool.deinit();
    }
};

pub const SubscriptionWorker = struct {
    thread: managedThread(SubscriptionWorker),
    id: usize,
    change_queue: *ChangeQueue,
    subscription_engine: *SubscriptionEngine,
    memory_strategy: *MemoryStrategy,
    schema: *const schema_types.Schema,
    send_queue: *SendQueueType,
    notifier: Notifier,

    pub fn init(
        id: usize,
        change_queue: *ChangeQueue,
        subscription_engine: *SubscriptionEngine,
        memory_strategy: *MemoryStrategy,
        schema: *const schema_types.Schema,
        send_queue: *SendQueueType,
        notifier_fn: ?*const fn (?*anyopaque) void,
        notifier_ctx: ?*anyopaque,
    ) SubscriptionWorker {
        return .{
            .thread = managedThread(SubscriptionWorker).init(change_queue.io),
            .id = id,
            .change_queue = change_queue,
            .subscription_engine = subscription_engine,
            .memory_strategy = memory_strategy,
            .schema = schema,
            .send_queue = send_queue,
            .notifier = Notifier.init(notifier_fn, notifier_ctx),
        };
    }

    pub fn spawn(self: *SubscriptionWorker) !void {
        try self.thread.spawn(workerLoop, self, "subscription");
    }

    pub fn stop(self: *SubscriptionWorker) void {
        self.thread.stop();
    }

    fn workerLoop(self: *SubscriptionWorker) void {
        const shard_idx = self.id % self.change_queue.shardCount();
        const shard = self.change_queue.getShard(shard_idx);

        while (!self.thread.isRequested()) {
            const batch = shard.pop() orelse break;
            self.processBatch(batch);
        }

        while (shard.popTimed(0)) |batch| {
            self.processBatch(batch);
        }
    }

    fn processBatch(self: *SubscriptionWorker, batch: ChangeBatch) void {
        // LIFO: scratch freed first, then the change arena and fence (fence
        // last, after all deltas are queued).
        var batch_mut = batch;
        defer batch_mut.deinit(self.memory_strategy.generalAllocator());

        var scratch_arena = std.heap.ArenaAllocator.init(self.memory_strategy.generalAllocator());
        defer scratch_arena.deinit();

        for (batch_mut.changes) |change| {
            _ = scratch_arena.reset(.{ .retain_with_limit = MemoryStrategy.arena_retain_limit });

            const table_metadata = self.schema.tableByIndex(change.table_index) orelse {
                std.log.err("SubscriptionWorker skipping delta for unknown table index {d}", .{change.table_index});
                continue;
            };

            const record_change = RecordChange{
                .namespace_id = change.namespace_id,
                .table_index = change.table_index,
                .new_record = change.new_record,
                .old_record = change.old_record,
            };

            const record = (change.new_record orelse change.old_record) orelse {
                std.log.err("SubscriptionWorker skipping delta for namespace {d}, table {d} because record has no id", .{ change.namespace_id, change.table_index });
                continue;
            };
            if (record.values.len <= schema_system.id_field_index) {
                std.log.err("SubscriptionWorker skipping delta for namespace {d}, table {d} because record has no id", .{ change.namespace_id, change.table_index });
                continue;
            }
            const id_val = record.values[schema_system.id_field_index];

            const matches = self.subscription_engine.handleRecordChange(record_change, scratch_arena.allocator()) catch |err| {
                std.log.err("SubscriptionWorker handleRecordChange failed: {}", .{err});
                continue;
            };
            if (matches.len == 0) continue;

            const out_handle = self.memory_strategy.acquireArenaDeferred() catch |err| {
                std.log.err("SubscriptionWorker acquireArenaDeferred failed: {}", .{err});
                continue;
            };
            var set_suffix: ?[]const u8 = null;
            var remove_suffix: ?[]const u8 = null;
            if (!encodeDeltaSuffixes(matches, change, table_metadata, id_val, out_handle.allocator(), &set_suffix, &remove_suffix)) {
                out_handle.release();
                continue;
            }

            dispatchDeltasToMatches(self, matches, set_suffix, remove_suffix, out_handle);
        }
    }

    /// Takes ownership of one `handle` reference on entry (released on all exit paths).
    pub fn dispatchDeltasToMatches(
        self: *SubscriptionWorker,
        matches: []const SubscriptionEngine.Match,
        set_suffix: ?[]const u8,
        remove_suffix: ?[]const u8,
        handle: ArenaHandle,
    ) void {
        defer handle.release();
        const alloc = handle.allocator();
        var messages: MessageCache = .{};

        var counts: [max_event_loop_count]usize = @splat(0);
        for (matches) |match| {
            if (matchSuffix(match.op, set_suffix, remove_suffix) == null) continue;
            std.debug.assert(match.loop_id < max_event_loop_count);
            counts[match.loop_id] += 1;
        }

        var slices: [max_event_loop_count][]Delivery = undefined;
        var active_loops: [max_event_loop_count]usize = undefined;
        var active_count: usize = 0;
        for (0..max_event_loop_count) |i| {
            if (counts[i] == 0) continue;
            slices[i] = alloc.alloc(Delivery, counts[i]) catch |err| {
                std.log.err("SubscriptionWorker failed to allocate delivery batch: {}", .{err});
                return;
            };
            active_loops[active_count] = i;
            active_count += 1;
        }

        var filled: [max_event_loop_count]usize = @splat(0);
        for (matches) |match| {
            const suffix = matchSuffix(match.op, set_suffix, remove_suffix) orelse continue;
            const owned_msg = encodeMatchMessage(alloc, &messages, match.subscription_id, match.op, suffix) orelse continue;
            const idx: usize = match.loop_id;
            slices[idx][filled[idx]] = .{
                .conn_id = match.connection_id,
                .data = owned_msg,
                .loop_id = match.loop_id,
            };
            filled[idx] += 1;
        }

        var pushed_any = false;
        for (active_loops[0..active_count]) |i| {
            const slice = slices[i][0..filled[i]];
            if (slice.len == 0) continue;
            self.send_queue.pushLoopBatch(@intCast(i), slice, handle) catch |err| {
                std.log.warn("SubscriptionWorker failed to push fanout batch for loop {}: {}", .{ i, err });
                continue;
            };
            pushed_any = true;
        }
        if (pushed_any) self.notifier.notify();
    }
};

inline fn matchSuffix(op: MatchOp, set_suffix: ?[]const u8, remove_suffix: ?[]const u8) ?[]const u8 {
    return switch (op) {
        .set_op => set_suffix,
        .remove => remove_suffix,
    };
}

fn encodeMatchMessage(alloc: Allocator, messages: *MessageCache, sub_id: u64, op: MatchOp, suffix: []const u8) ?[]const u8 {
    if (messages.get(sub_id, op)) |cached| return cached;
    const total = wire_encode.store_delta_header.len + encodedUintSize(sub_id) + suffix.len;
    const buf = alloc.alloc(u8, total) catch |err| {
        std.log.err("SubscriptionWorker failed to alloc delta: {}", .{err});
        return null;
    };
    var fixed: std.Io.Writer = .fixed(buf);
    fixed.writeAll(&wire_encode.store_delta_header) catch |err| {
        std.log.err("SubscriptionWorker failed to write header: {}", .{err});
        return null;
    };
    msgpack.encode(Payload.uintToPayload(sub_id), &fixed) catch |err| {
        std.log.err("SubscriptionWorker failed to encode subId {}: {}", .{ sub_id, err });
        return null;
    };
    fixed.writeAll(suffix) catch |err| {
        std.log.err("SubscriptionWorker failed to append suffix: {}", .{err});
        return null;
    };
    const msg = buf[0..fixed.end];
    messages.put(sub_id, op, msg);
    return msg;
}

inline fn encodedUintSize(v: u64) usize {
    if (v <= 0x7F) return 1;
    if (v <= 0xFF) return 2;
    if (v <= 0xFFFF) return 3;
    if (v <= 0xFFFFFFFF) return 5;
    return 9;
}

fn encodeDeltaSuffixes(
    matches: []const SubscriptionEngine.Match,
    change: OwnedRecordChange,
    table_metadata: *const schema_types.Table,
    id_val_actual: typed.Value,
    alloc: std.mem.Allocator,
    set_suffix: *?[]const u8,
    remove_suffix: *?[]const u8,
) bool {
    for (matches) |match| {
        if (set_suffix.* == null and match.op == MatchOp.set_op) {
            const new_record = change.new_record orelse {
                std.log.err("SubscriptionWorker skipping set delta for namespace {d}, table {d} because new_record is missing", .{ change.namespace_id, change.table_index });
                return false;
            };
            set_suffix.* = wire_encode.encodeSetDeltaSuffix(
                alloc,
                table_metadata.index,
                new_record,
                table_metadata,
            ) catch |err| {
                std.log.err("SubscriptionWorker failed to encode set suffix for namespace {d}, table {d}: {}", .{ change.namespace_id, change.table_index, err });
                return false;
            };
        }
        if (remove_suffix.* == null and match.op == MatchOp.remove) {
            remove_suffix.* = wire_encode.encodeDeleteDeltaSuffix(
                alloc,
                table_metadata.index,
                id_val_actual,
            ) catch |err| {
                std.log.err("SubscriptionWorker failed to encode remove suffix for namespace {d}, table {d}: {}", .{ change.namespace_id, change.table_index, err });
                return false;
            };
        }
        if (set_suffix.* != null and remove_suffix.* != null) break;
    }
    return true;
}
