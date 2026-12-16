const std = @import("std");

const typed_doc_id = @import("../typed/doc_id.zig");
const ChangeQueue = @import("change_queue.zig").ChangeQueue;
const OwnedRecordChange = @import("change_queue.zig").OwnedRecordChange;

const testing = std.testing;

test "ChangeQueue: computeShard determinism and range" {
    const alloc = std.heap.smp_allocator;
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
        .operation = .insert,
        .old_record = null,
        .new_record = null,
    };
    queue.push(change1, alloc, null);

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
    var queue = try ChangeQueue.init(testing.io, alloc, num_shards);
    defer queue.deinit();

    // Push items with different (namespace_id, table_index, doc_id) combinations
    var shard_hits: [num_shards]usize = @splat(0);

    for (0..100) |i| {
        const change = OwnedRecordChange{
            .table_index = i % 3,
            .namespace_id = @intCast(i * 7),
            .doc_id = @intCast(i * 13),
            .operation = .insert,
            .old_record = null,
            .new_record = null,
        };
        queue.push(change, alloc, null);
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
    var queue = try ChangeQueue.init(testing.io, alloc, 4);
    defer queue.deinit();

    const doc_id: typed_doc_id.DocId = 999;
    const namespace_id: i64 = 100;
    const table_index: usize = 2;

    const change = OwnedRecordChange{
        .table_index = table_index,
        .namespace_id = namespace_id,
        .doc_id = doc_id,
        .operation = .update,
        .old_record = null,
        .new_record = null,
    };

    queue.push(change, alloc, null);

    // Pop from all shards and verify exactly one has the item with correct data
    var found = false;
    for (0..queue.shardCount()) |i| {
        const shard = queue.getShard(i);
        if (shard.popTimed(0)) |job| {
            try testing.expect(!found); // Should only find in one shard
            try testing.expectEqual(namespace_id, job.change.namespace_id);
            try testing.expectEqual(table_index, job.change.table_index);
            try testing.expectEqual(doc_id, job.change.doc_id);
            try testing.expectEqual(OwnedRecordChange.Operation.update, job.change.operation);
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
