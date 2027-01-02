const std = @import("std");

const spmcBlockingQueue = @import("spmc_blocking_queue.zig").spmcBlockingQueue;

const testing = std.testing;

const TestItem = struct {
    id: u64,
    value: u32,
};

test "SpmcBlockingQueue: pop blocks until item is pushed" {
    const alloc = std.heap.smp_allocator;
    var q = spmcBlockingQueue(TestItem).init(testing.io, alloc);
    defer q.deinit();

    const Context = struct {
        q: *spmcBlockingQueue(TestItem),
    };

    var ctx = Context{ .q = &q };

    const pusher = struct {
        fn run(c: *Context) void {
            std.testing.io.sleep(.fromNanoseconds(10 * std.time.ns_per_ms), .awake) catch @panic("test sleep canceled");
            c.q.push(.{ .id = 99, .value = 999 }) catch @panic("unexpected push failure");
        }
    }.run;

    const thread = try std.Thread.spawn(.{}, pusher, .{&ctx});

    const popped = q.pop() orelse return error.TestExpectedValue;
    try testing.expectEqual(@as(u64, 99), popped.id);
    try testing.expectEqual(@as(u32, 999), popped.value);

    thread.join();
}

test "SpmcBlockingQueue: shutdown unblocks waiting consumers" {
    const alloc = std.heap.smp_allocator;
    var q = spmcBlockingQueue(TestItem).init(testing.io, alloc);
    defer q.deinit();

    const Context = struct {
        q: *spmcBlockingQueue(TestItem),
    };

    var ctx = Context{ .q = &q };

    const consumer = struct {
        fn run(c: *Context) !void {
            const item = c.q.pop();
            try testing.expect(item == null);
        }
    }.run;

    const thread = try std.Thread.spawn(.{}, consumer, .{&ctx});

    try std.testing.io.sleep(.fromNanoseconds(10 * std.time.ns_per_ms), .awake);
    q.shutdown();

    thread.join();
}

test "SpmcBlockingQueue: multiple consumers process items fairly" {
    const alloc = std.heap.smp_allocator;
    var q = spmcBlockingQueue(TestItem).init(testing.io, alloc);
    defer q.deinit();

    const consumer_count = 4;
    const total_items = 4_000;

    const Stats = struct {
        consumed: std.atomic.Value(usize) = .init(0),
        duplicates: std.atomic.Value(usize) = .init(0),
        corrupt: std.atomic.Value(usize) = .init(0),
        seen: []std.atomic.Value(u32),
    };
    const ConsumerContext = struct {
        q: *spmcBlockingQueue(TestItem),
        stats: *Stats,
    };

    const consumer = struct {
        fn run(ctx: *ConsumerContext) void {
            // Production's ReadWorker / SubscriptionWorker use pop(), which
            // drains remaining items even after shutdown() is requested.
            while (ctx.q.pop()) |item| {
                if (item.id >= ctx.stats.seen.len or item.value != item.id) {
                    _ = ctx.stats.corrupt.fetchAdd(1, .monotonic);
                    continue;
                }
                const prev = ctx.stats.seen[item.id].fetchAdd(1, .monotonic);
                if (prev != 0) _ = ctx.stats.duplicates.fetchAdd(1, .monotonic);
                _ = ctx.stats.consumed.fetchAdd(1, .monotonic);
            }
        }
    }.run;

    const seen = try alloc.alloc(std.atomic.Value(u32), total_items);
    defer alloc.free(seen);
    for (seen) |*flag| flag.* = .init(0);

    var stats = Stats{ .seen = seen };
    var threads: [consumer_count]std.Thread = undefined;
    var ctxs: [consumer_count]ConsumerContext = undefined;

    for (0..consumer_count) |i| {
        ctxs[i] = .{ .q = &q, .stats = &stats };
        threads[i] = try std.Thread.spawn(.{}, consumer, .{&ctxs[i]});
    }

    for (0..total_items) |i| {
        try q.push(.{ .id = @intCast(i), .value = @intCast(i) });
    }
    q.shutdown();

    for (threads) |t| t.join();

    try testing.expectEqual(@as(usize, total_items), stats.consumed.load(.monotonic));
    try testing.expectEqual(@as(usize, 0), stats.duplicates.load(.monotonic));
    try testing.expectEqual(@as(usize, 0), stats.corrupt.load(.monotonic));
    for (seen) |flag| try testing.expectEqual(@as(u32, 1), flag.load(.monotonic));
}
