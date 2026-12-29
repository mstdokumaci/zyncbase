const std = @import("std");

const typed_doc_id = @import("../typed/doc_id.zig");
const sub_test_helpers = @import("test_helpers.zig");
const SendQueueType = @import("../connection/send_queue.zig").SendQueue;
const MemoryStrategy = @import("../memory/strategy.zig").MemoryStrategy;
const OutcomeFence = @import("../storage_engine/outcome_fence.zig").OutcomeFence;
const Notifier = @import("../threading/notifier.zig").Notifier;
const ChangeQueue = @import("change_queue.zig").ChangeQueue;
const OwnedRecordChange = @import("change_queue.zig").OwnedRecordChange;
const computeShard = @import("change_queue.zig").computeShard;

const testing = std.testing;

test "ChangeQueue: computeShard determinism and range" {
    const alloc = std.heap.smp_allocator;
    var ms: MemoryStrategy = undefined;
    try ms.init();
    defer ms.deinit();
    var queue = try ChangeQueue.init(testing.io, alloc, 8);
    defer queue.deinit();

    const doc_id: typed_doc_id.DocId = 12345;
    const namespace_id: i64 = 42;
    const table_index: usize = 0;

    // Push same change multiple times - should always route to same shard
    const change1 = OwnedRecordChange{
        .table_index = table_index,
        .namespace_id = namespace_id,
        .doc_id = doc_id,
        .old_record = null,
        .new_record = null,
    };
    try sub_test_helpers.pushChange(&queue, &ms, change1, null);

    // Verify item is in exactly one shard
    var found_shard: ?usize = null;
    for (0..queue.shardCount()) |i| {
        const shard = queue.getShard(i);
        if (shard.popTimed(0)) |job| {
            try testing.expect(found_shard == null); // Should only find in one shard
            found_shard = i;
            var mut_job = job;
            mut_job.deinit(alloc);
        }
    }
    try testing.expect(found_shard != null);
}

test "ChangeQueue: computeShard distribution across shards" {
    const alloc = std.heap.smp_allocator;
    const num_shards = 8;
    var ms: MemoryStrategy = undefined;
    try ms.init();
    defer ms.deinit();
    var queue = try ChangeQueue.init(testing.io, alloc, num_shards);
    defer queue.deinit();

    // Push items with different (namespace_id, table_index, doc_id) combinations
    var shard_hits: [num_shards]usize = @splat(0);

    for (0..100) |i| {
        const change = OwnedRecordChange{
            .table_index = i % 3,
            .namespace_id = @intCast(i * 7),
            .doc_id = @intCast(i * 13),
            .old_record = null,
            .new_record = null,
        };
        try sub_test_helpers.pushChange(&queue, &ms, change, null);
    }

    // Count which shards received items
    for (0..num_shards) |i| {
        const shard = queue.getShard(i);
        while (shard.popTimed(0)) |job| {
            shard_hits[i] += 1;
            var mut_job = job;
            mut_job.deinit(alloc);
        }
    }

    // Verify distribution: at least 2 shards should be used (not all collapsed to one)
    var non_empty_shards: usize = 0;
    for (shard_hits) |count| {
        if (count > 0) non_empty_shards += 1;
    }
    try testing.expect(non_empty_shards >= 2);
}

test "ChangeQueue: push routes to correct shard" {
    const alloc = std.heap.smp_allocator;
    var ms: MemoryStrategy = undefined;
    try ms.init();
    defer ms.deinit();
    var queue = try ChangeQueue.init(testing.io, alloc, 4);
    defer queue.deinit();

    const doc_id: typed_doc_id.DocId = 999;
    const namespace_id: i64 = 100;
    const table_index: usize = 2;

    const change = OwnedRecordChange{
        .table_index = table_index,
        .namespace_id = namespace_id,
        .doc_id = doc_id,
        .old_record = null,
        .new_record = null,
    };

    try sub_test_helpers.pushChange(&queue, &ms, change, null);

    // Pop from all shards and verify exactly one has the item with correct data
    var found = false;
    for (0..queue.shardCount()) |i| {
        const shard = queue.getShard(i);
        if (shard.popTimed(0)) |job| {
            try testing.expect(!found); // Should only find in one shard
            try testing.expectEqual(@as(usize, 1), job.changes.len);
            try testing.expectEqual(namespace_id, job.changes[0].namespace_id);
            try testing.expectEqual(table_index, job.changes[0].table_index);
            try testing.expectEqual(doc_id, job.changes[0].doc_id);
            found = true;
            var mut_job = job;
            mut_job.deinit(alloc);
        }
    }
    try testing.expect(found);
}

test "ChangeQueue: multi-change batch lands in one shard in commit order" {
    const alloc = std.heap.smp_allocator;
    var ms: MemoryStrategy = undefined;
    try ms.init();
    defer ms.deinit();
    const shard_count = 4;
    var queue = try ChangeQueue.init(testing.io, alloc, shard_count);
    defer queue.deinit();

    const handle = try ms.acquireArenaDeferred();
    defer handle.release();
    const slice = try handle.allocator().alloc(OwnedRecordChange, 3);
    var count: usize = 0;
    var doc_id: typed_doc_id.DocId = 1;
    while (count < slice.len) : (doc_id += 1) {
        if (computeShard(1, 0, doc_id, shard_count) != 2) continue;
        slice[count] = .{
            .table_index = 0,
            .namespace_id = 1,
            .doc_id = doc_id,
            .old_record = null,
            .new_record = null,
        };
        count += 1;
    }
    handle.retain();
    queue.push(2, slice, handle, null);

    var found = false;
    for (0..queue.shardCount()) |i| {
        const shard = queue.getShard(i);
        if (shard.popTimed(0)) |job| {
            try testing.expect(!found);
            try testing.expectEqual(@as(usize, 3), job.changes.len);
            for (slice, job.changes) |expected, actual| {
                try testing.expectEqual(expected.doc_id, actual.doc_id);
            }
            found = true;
            var mut_job = job;
            mut_job.deinit(alloc);
        }
    }
    try testing.expect(found);
}

test "ChangeQueue: multi-shard init and deinit" {
    const alloc = std.heap.smp_allocator;

    // Test various shard counts
    for ([_]usize{ 1, 2, 4, 8, 16 }) |num_shards| {
        var ms: MemoryStrategy = undefined;
        try ms.init();
        defer ms.deinit();
        var queue = try ChangeQueue.init(testing.io, alloc, num_shards);
        defer queue.deinit();
        try testing.expectEqual(num_shards, queue.shardCount());

        // Verify each shard is accessible and initially empty
        for (0..num_shards) |i| {
            const shard = queue.getShard(i);
            if (shard.popTimed(0)) |job| {
                var mut_job = job;
                mut_job.deinit(alloc);
                try testing.expect(false);
            }
        }
    }
}

test "ChangeQueue: deinit releases unconsumed job arenas and fences" {
    const alloc = std.heap.smp_allocator;
    var ms: MemoryStrategy = undefined;
    try ms.init();
    defer ms.deinit();
    var send_queue = try SendQueueType.init(ms.generalAllocator());
    defer {
        while (send_queue.popFrom(0)) |entry| entry.deinit();
        send_queue.deinit();
    }
    const baseline_active = ms.arena_pool.active_count.load(.acquire);

    var queue = try ChangeQueue.init(testing.io, alloc, 1);
    var queue_alive = true;
    defer if (queue_alive) queue.deinit();

    const fence = try OutcomeFence.create(&ms, &send_queue, Notifier{});
    for (0..5) |i| {
        const change = OwnedRecordChange{
            .table_index = 0,
            .namespace_id = 1,
            .doc_id = @intCast(i + 1),
            .old_record = null,
            .new_record = null,
        };
        try sub_test_helpers.pushChange(&queue, &ms, change, if (i < 3) fence else null);
    }
    fence.release();

    queue.deinit();
    queue_alive = false;
    while (send_queue.popFrom(0)) |entry| entry.deinit();
    try testing.expectEqual(baseline_active, ms.arena_pool.active_count.load(.acquire));
}
