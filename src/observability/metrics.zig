const std = @import("std");

const max_event_loop_count = @import("../thread_budget.zig").max_event_loop_count;

/// Hot counters are owned by one reactor each. Scrapes sum the shards.
const Counters = struct {
    connections_total: std.atomic.Value(u64) = .init(0),
    messages_received_total: std.atomic.Value(u64) = .init(0),
    messages_sent_total: std.atomic.Value(u64) = .init(0),
    send_drains_total: std.atomic.Value(u64) = .init(0),
    drain_groups_total: std.atomic.Value(u64) = .init(0),
    ws_frames_sent_total: std.atomic.Value(u64) = .init(0),
    ws_frame_bytes_total: std.atomic.Value(u64) = .init(0),
    rate_limit_rejections_total: std.atomic.Value(u64) = .init(0),
    errors_sent_total: std.atomic.Value(u64) = .init(0),
    write_rejections_total: std.atomic.Value(u64) = .init(0),
    read_rejections_total: std.atomic.Value(u64) = .init(0),
    subscription_rejections_total: std.atomic.Value(u64) = .init(0),
};

const shard_pad_len = if (@rem(@sizeOf(Counters), std.atomic.cache_line) == 0)
    0
else
    std.atomic.cache_line - @rem(@sizeOf(Counters), std.atomic.cache_line);

const LoopShard = struct {
    counters: Counters = .{},
    _pad: [shard_pad_len]u8 = @splat(0),
};

pub const Snapshot = struct {
    connections_total: u64 = 0,
    messages_received_total: u64 = 0,
    messages_sent_total: u64 = 0,
    send_drains_total: u64 = 0,
    drain_groups_total: u64 = 0,
    ws_frames_sent_total: u64 = 0,
    ws_frame_bytes_total: u64 = 0,
    rate_limit_rejections_total: u64 = 0,
    errors_sent_total: u64 = 0,
    write_rejections_total: u64 = 0,
    read_rejections_total: u64 = 0,
    subscription_rejections_total: u64 = 0,
};

pub const ServerMetrics = struct {
    /// Unix timestamp (seconds) when the server started accepting connections.
    started_at: i64,
    shards: [max_event_loop_count]LoopShard,

    pub fn init(started_at: i64) ServerMetrics {
        var self: ServerMetrics = .{
            .started_at = started_at,
            // SAFETY: every shard is assigned in the loop below before return.
            .shards = undefined,
        };
        for (&self.shards) |*shard| shard.* = .{};
        return self;
    }

    fn counterShard(self: *ServerMetrics, loop_id: u8) *Counters {
        std.debug.assert(loop_id < max_event_loop_count);
        return &self.shards[loop_id].counters;
    }

    /// Single writer per shard; scrapes read with atomic loads.
    fn bump(counter: *std.atomic.Value(u64), count: u64) void {
        if (count == 0) return;
        const current = counter.load(.monotonic);
        counter.store(current +% count, .monotonic);
    }

    pub fn snapshot(self: *const ServerMetrics) Snapshot {
        var total: Snapshot = .{};
        for (&self.shards) |*shard| {
            const c = &shard.counters;
            total.connections_total += c.connections_total.load(.monotonic);
            total.messages_received_total += c.messages_received_total.load(.monotonic);
            total.messages_sent_total += c.messages_sent_total.load(.monotonic);
            total.send_drains_total += c.send_drains_total.load(.monotonic);
            total.drain_groups_total += c.drain_groups_total.load(.monotonic);
            total.ws_frames_sent_total += c.ws_frames_sent_total.load(.monotonic);
            total.ws_frame_bytes_total += c.ws_frame_bytes_total.load(.monotonic);
            total.rate_limit_rejections_total += c.rate_limit_rejections_total.load(.monotonic);
            total.errors_sent_total += c.errors_sent_total.load(.monotonic);
            total.write_rejections_total += c.write_rejections_total.load(.monotonic);
            total.read_rejections_total += c.read_rejections_total.load(.monotonic);
            total.subscription_rejections_total += c.subscription_rejections_total.load(.monotonic);
        }
        return total;
    }

    pub fn recordConnectionOpen(self: *ServerMetrics, loop_id: u8) void {
        bump(&self.counterShard(loop_id).connections_total, 1);
    }

    pub fn recordMessageReceived(self: *ServerMetrics, loop_id: u8) void {
        bump(&self.counterShard(loop_id).messages_received_total, 1);
    }

    pub fn recordMessagesSent(self: *ServerMetrics, loop_id: u8, count: u64) void {
        bump(&self.counterShard(loop_id).messages_sent_total, count);
    }

    pub fn recordMessageSent(self: *ServerMetrics, loop_id: u8) void {
        self.recordMessagesSent(loop_id, 1);
    }

    pub fn recordSendDrain(self: *ServerMetrics, loop_id: u8) void {
        bump(&self.counterShard(loop_id).send_drains_total, 1);
    }

    pub fn recordDrainGroup(self: *ServerMetrics, loop_id: u8) void {
        bump(&self.counterShard(loop_id).drain_groups_total, 1);
    }

    pub fn recordWsFrame(self: *ServerMetrics, loop_id: u8, bytes: u64) void {
        const counters = self.counterShard(loop_id);
        bump(&counters.ws_frames_sent_total, 1);
        bump(&counters.ws_frame_bytes_total, bytes);
    }

    pub fn recordRateLimitRejection(self: *ServerMetrics, loop_id: u8) void {
        bump(&self.counterShard(loop_id).rate_limit_rejections_total, 1);
    }

    pub fn recordErrorSent(self: *ServerMetrics, loop_id: u8) void {
        bump(&self.counterShard(loop_id).errors_sent_total, 1);
    }

    /// Counts an admission rejection; any other error is ignored.
    pub fn recordRejection(self: *ServerMetrics, loop_id: u8, err: anyerror) void {
        const counters = self.counterShard(loop_id);
        const counter = switch (err) {
            error.WriteQueueFull => &counters.write_rejections_total,
            error.ReadQueueFull => &counters.read_rejections_total,
            error.TooManySubscriptions => &counters.subscription_rejections_total,
            else => return,
        };
        bump(counter, 1);
    }
};
