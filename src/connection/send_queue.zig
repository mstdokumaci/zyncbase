const std = @import("std");

const memory_strategy = @import("../memory/strategy.zig");
const thread_budget = @import("../thread_budget.zig");
const typed_doc_id = @import("../typed/doc_id.zig");
const mpscQueue = @import("../queues/mpsc_queue.zig").mpscQueue;

const ArenaHandle = memory_strategy.ArenaHandle;

/// One delivery inside a batched subscription-fanout entry. `loop_id` is the
/// event loop that owns the connection; it lets the producer split a change
/// into one batch per loop without a global lookup.
pub const Delivery = struct {
    conn_id: u64,
    data: []const u8,
    loop_id: u8,
};
/// Writer-computed namespace resolution outcome. The owning loop applies it
/// to the connection (scope mutation) and encodes the response during its
/// send-queue drain; `data` stays empty for these entries.
pub const ResolutionApply = struct {
    msg_id: u64,
    scope_seq: u64,
    namespace_id: i64,
    user_doc_id: typed_doc_id.DocId,
    is_presence: bool,
    /// Writer-side failure (DB resolution or namespace authorization); null on success.
    err: ?anyerror = null,
    /// Authorization failures clear the pending scope; DB-resolution failures leave it.
    reset_on_error: bool = false,
};
/// Worker-originated action work applied on the target loop's local pending
/// table during its send-queue drain instead of sending `data`. The struct and
/// `frame` bytes live inside the entry's arena like `resolution`.
pub const ActionEvent = struct {
    pub const Kind = enum { reply, worker_disconnected };

    kind: Kind,
    worker_conn_id: u64,
    exec_id: u64 = 0,
    ok: bool = false,
    frame: []const u8 = &.{},
};

pub const Entry = struct {
    conn_id: u64,
    data: []const u8,
    arena: ArenaHandle,
    /// Non-null for a session-resolution entry; applied on the owning loop
    /// instead of sending `data`.
    resolution: ?*ResolutionApply = null,
    /// Non-null for cross-loop worker action work; applied on the owning loop
    /// instead of sending `data`.
    action_event: ?*ActionEvent = null,
    /// Non-null for a batched subscription-fanout entry. The `data` slices in
    /// `items` point into the same arena and use the same lifetime as `data`.
    items: ?[]const Delivery = null,
    pub fn deinit(self: *const Entry) void {
        self.arena.release();
    }
    /// The queue allocates its node from this owner, so the arena must
    /// outlive the entry: the caller holds a reference across the push.
    pub fn owner(self: Entry) ArenaHandle {
        return self.arena;
    }
};
/// Per-loop send queues. Each queue has exactly one consumer (its event loop).
/// Producers pass the owning loop explicitly; there is no conn-id tag or global
/// lookup on the push path.
pub const SendQueue = struct {
    const max_event_loop_count = thread_budget.max_event_loop_count;
    const inner_queue = mpscQueue(Entry, ArenaHandle);
    queues: [max_event_loop_count]inner_queue,
    pub fn init(allocator: std.mem.Allocator) !@This() {
        // SAFETY: every queue is initialized in the loop below before return.
        var self: @This() = undefined;
        var initialized: usize = 0;
        errdefer for (0..initialized) |i| self.queues[i].deinit();
        for (0..max_event_loop_count) |i| {
            self.queues[i] = try inner_queue.init(allocator);
            initialized += 1;
        }
        return self;
    }
    pub fn deinit(self: *@This()) void {
        for (&self.queues) |*queue| queue.deinit();
    }
    pub fn push(self: *@This(), loop_id: u8, item: Entry) !void {
        std.debug.assert(loop_id < max_event_loop_count);
        if (item.items) |items| return self.pushBatch(item, items);
        return self.queues[loop_id].push(item);
    }
    /// Push pre-bucketed deliveries that all belong to `loop_id` without re-splitting.
    /// Takes one new arena reference for the queued entry; caller keeps its own ref.
    pub fn pushLoopBatch(self: *@This(), loop_id: u8, items: []const Delivery, arena: ArenaHandle) !void {
        std.debug.assert(loop_id < max_event_loop_count);
        std.debug.assert(items.len > 0);
        arena.retain();
        self.queues[loop_id].push(.{
            .conn_id = items[0].conn_id,
            .data = &.{},
            .items = items,
            .arena = arena,
        }) catch |err| {
            arena.release();
            return err;
        };
    }
    fn pushBatch(self: *@This(), item: Entry, items: []const Delivery) !void {
        std.debug.assert(items.len > 0);
        var per_loop: [max_event_loop_count]usize = @splat(0);
        for (items) |delivery| {
            std.debug.assert(delivery.loop_id < max_event_loop_count);
            per_loop[delivery.loop_id] += 1;
        }
        var only: ?usize = null;
        for (0..max_event_loop_count) |i| {
            if (per_loop[i] == 0) continue;
            if (only != null) {
                only = null;
                break;
            }
            only = i;
        }
        if (only) |idx| {
            var entry = item;
            entry.conn_id = items[0].conn_id;
            return self.queues[idx].push(entry);
        }
        // A change can match subscribers on more than one loop. Split the
        // batch into one queue entry per loop; all entries share the arena and
        // take their own reference.
        const alloc = item.arena.allocator();
        var slices: [max_event_loop_count]?[]Delivery = @splat(null);
        for (0..max_event_loop_count) |i| {
            if (per_loop[i] == 0) continue;
            slices[i] = try alloc.alloc(Delivery, per_loop[i]);
        }
        var positions: [max_event_loop_count]usize = @splat(0);
        for (items) |delivery| {
            const idx = delivery.loop_id;
            (slices[idx] orelse unreachable)[positions[idx]] = delivery;
            positions[idx] += 1;
        }
        var pushed: usize = 0;
        for (0..max_event_loop_count) |i| {
            const slice = slices[i] orelse continue;
            if (pushed > 0) item.arena.retain();
            const entry = Entry{
                .conn_id = slice[0].conn_id,
                .data = &.{},
                .items = slice,
                .arena = item.arena,
            };
            self.queues[i].push(entry) catch |err| {
                if (pushed == 0) return err;
                item.arena.release();
                std.log.warn("send_queue: dropping fanout batch for loop {}: {}", .{ i, err });
                continue;
            };
            pushed += 1;
        }
    }
    pub fn popFrom(self: *@This(), loop_index: usize) ?Entry {
        std.debug.assert(loop_index < max_event_loop_count);
        return self.queues[loop_index].pop();
    }
    pub fn hasItems(self: *const @This()) bool {
        for (&self.queues) |*queue| {
            if (queue.hasItems()) return true;
        }
        return false;
    }
};
