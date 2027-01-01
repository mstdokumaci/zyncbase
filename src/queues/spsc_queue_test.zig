const std = @import("std");

const MemoryStrategy = @import("../memory/strategy.zig").MemoryStrategy;
const spscQueue = @import("spsc_queue.zig").spscQueue;

const testing = std.testing;

const queue_type = spscQueue(u32, MemoryStrategy.AllocPool);
const PoolType = MemoryStrategy.AllocPool(queue_type.Node);

fn FailingPoolFn(comptime Node: type) type {
    return struct {
        const Self = @This();
        allocator: std.mem.Allocator,
        should_fail: bool = false,

        pub fn init(allocator: std.mem.Allocator) Self {
            return .{ .allocator = allocator };
        }

        pub fn acquire(self: *Self) !*Node {
            if (self.should_fail) return error.OutOfMemory;
            return self.allocator.create(Node);
        }

        pub fn release(self: *Self, node: *Node) void {
            self.allocator.destroy(node);
        }
    };
}

const FailingPoolType = FailingPoolFn(spscQueue(u32, FailingPoolFn).Node);

test "SpscQueue: empty queue" {
    const alloc = std.testing.allocator;
    var pool = PoolType.init(alloc);
    var q = try queue_type.init(&pool);
    defer q.deinit();

    try testing.expect(!q.hasItems());
    try testing.expect(q.pop() == null);
}

test "SpscQueue: single push and pop" {
    const alloc = std.testing.allocator;
    var pool = PoolType.init(alloc);
    var q = try queue_type.init(&pool);
    defer q.deinit();

    try q.push(42);
    try testing.expect(q.hasItems());

    const val = q.pop() orelse return error.TestExpectedValue;
    try testing.expectEqual(@as(u32, 42), val);

    try testing.expect(!q.hasItems());
    try testing.expect(q.pop() == null);
}

test "SpscQueue: FIFO ordering across multiple pushes" {
    const alloc = std.testing.allocator;
    var pool = PoolType.init(alloc);
    var q = try queue_type.init(&pool);
    defer q.deinit();

    for (0..10) |i| {
        try q.push(@intCast(i));
    }
    try testing.expect(q.hasItems());

    for (0..10) |i| {
        const val = q.pop() orelse return error.TestExpectedValue;
        try testing.expectEqual(@as(u32, @intCast(i)), val);
    }

    try testing.expect(!q.hasItems());
    try testing.expect(q.pop() == null);
}

test "SpscQueue: deinit releases only the stub node" {
    const alloc = std.testing.allocator;
    var pool = PoolType.init(alloc);
    var q = try queue_type.init(&pool);

    try q.push(1);
    try q.push(2);
    try q.push(3);

    // deinit only releases the stub: callers must drain first
    _ = q.pop();
    _ = q.pop();
    _ = q.pop();
    try testing.expect(!q.hasItems());

    q.deinit();
}

test "SpscQueue: hasItems reflects queue state" {
    const alloc = std.testing.allocator;
    var pool = PoolType.init(alloc);
    var q = try queue_type.init(&pool);
    defer q.deinit();

    try testing.expect(!q.hasItems());
    try q.push(10);
    try testing.expect(q.hasItems());
    _ = q.pop();
    try testing.expect(!q.hasItems());
}

test "SpscQueue: pool acquire failure propagates as error from push" {
    const alloc = std.testing.allocator;
    var pool = FailingPoolType.init(alloc);
    var q = try spscQueue(u32, FailingPoolFn).init(&pool);
    defer q.deinit();

    pool.should_fail = true;
    try testing.expectError(error.OutOfMemory, q.push(1));
}

test "SpscQueue: concurrent single-producer single-consumer" {
    const alloc = std.heap.smp_allocator;
    var pool = PoolType.init(alloc);
    var q = try queue_type.init(&pool);
    defer q.deinit();

    const count: u32 = 1000;

    const Producer = struct {
        fn run(queue: *queue_type, n: u32) void {
            var i: u32 = 0;
            while (i < n) : (i += 1) {
                queue.push(i) catch {
                    std.log.err("SpscQueue producer push failed at {}", .{i});
                    return;
                };
            }
        }
    };

    const Consumer = struct {
        fn run(queue: *queue_type, n: u32, out: *u32) void {
            var received: u32 = 0;
            while (received < n) {
                if (queue.pop()) |v| {
                    if (v != received) {
                        std.log.err("SpscQueue consumer expected {} got {}", .{ received, v });
                    }
                    received += 1;
                }
            }
            out.* = received;
        }
    };

    var received: u32 = 0;
    const producer = try std.Thread.spawn(.{}, Producer.run, .{ &q, count });
    const consumer = try std.Thread.spawn(.{}, Consumer.run, .{ &q, count, &received });
    producer.join();
    consumer.join();

    try testing.expectEqual(count, received);
    try testing.expect(!q.hasItems());
}
