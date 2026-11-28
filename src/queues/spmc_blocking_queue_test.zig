const std = @import("std");

const spmcBlockingQueue = @import("spmc_blocking_queue.zig").spmcBlockingQueue;

const testing = std.testing;

const TestItem = struct {
    id: u64,
    value: u32,
};

test "SpmcBlockingQueue: empty queue" {
    const alloc = std.testing.allocator;
    var q = spmcBlockingQueue(TestItem).init(testing.io, alloc);
    defer q.deinit();

    try testing.expect(q.popTimed(0) == null);
}

test "SpmcBlockingQueue: push and pop single item" {
    const alloc = std.heap.smp_allocator;
    var q = spmcBlockingQueue(TestItem).init(testing.io, alloc);
    defer q.deinit();

    try q.push(.{ .id = 42, .value = 100 });

    const popped = q.popTimed(0) orelse return error.TestExpectedValue;
    try testing.expectEqual(@as(u64, 42), popped.id);
    try testing.expectEqual(@as(u32, 100), popped.value);
}

test "SpmcBlockingQueue: push and pop multiple items FIFO" {
    const alloc = std.heap.smp_allocator;
    var q = spmcBlockingQueue(TestItem).init(testing.io, alloc);
    defer q.deinit();

    try q.push(.{ .id = 1, .value = 10 });
    try q.push(.{ .id = 2, .value = 20 });
    try q.push(.{ .id = 3, .value = 30 });

    const a = q.popTimed(0) orelse return error.TestExpectedValue;
    try testing.expectEqual(@as(u64, 1), a.id);

    const b = q.popTimed(0) orelse return error.TestExpectedValue;
    try testing.expectEqual(@as(u64, 2), b.id);

    const c = q.popTimed(0) orelse return error.TestExpectedValue;
    try testing.expectEqual(@as(u64, 3), c.id);

    try testing.expect(q.popTimed(0) == null);
}

test "SpmcBlockingQueue: deinit frees remaining items" {
    const alloc = std.heap.smp_allocator;
    var q = spmcBlockingQueue(TestItem).init(testing.io, alloc);

    try q.push(.{ .id = 1, .value = 100 });
    try q.push(.{ .id = 2, .value = 200 });
    try q.push(.{ .id = 3, .value = 300 });

    q.deinit();
}

test "SpmcBlockingQueue: pushBounded rejects at the cap and frees its node" {
    // testing.allocator fails the test if the rejected node leaks.
    var q = spmcBlockingQueue(TestItem).init(testing.io, testing.allocator);
    defer q.deinit();

    try q.pushBounded(.{ .id = 1, .value = 10 }, 2);
    try q.pushBounded(.{ .id = 2, .value = 20 }, 2);
    try testing.expectEqual(@as(usize, 2), q.len());
    try testing.expectError(error.QueueFull, q.pushBounded(.{ .id = 3, .value = 30 }, 2));
    try testing.expectEqual(@as(usize, 2), q.len());

    _ = q.popTimed(0) orelse return error.TestExpectedValue;
    try q.pushBounded(.{ .id = 3, .value = 30 }, 2);
    try testing.expectEqual(@as(u64, 2), (q.popTimed(0) orelse return error.TestExpectedValue).id);
    try testing.expectEqual(@as(u64, 3), (q.popTimed(0) orelse return error.TestExpectedValue).id);
    try testing.expectEqual(@as(usize, 0), q.len());
}
