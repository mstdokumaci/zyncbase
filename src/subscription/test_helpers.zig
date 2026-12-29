const std = @import("std");

const typed = @import("../typed/types.zig");
const MemoryStrategy = @import("../memory/strategy.zig").MemoryStrategy;
const OutcomeFence = @import("../storage_engine/outcome_fence.zig").OutcomeFence;
const ChangeQueue = @import("change_queue.zig").ChangeQueue;
const OwnedRecordChange = @import("change_queue.zig").OwnedRecordChange;
const computeShard = @import("change_queue.zig").computeShard;

const Allocator = std.mem.Allocator;

pub fn pushChange(cq: *ChangeQueue, ms: *MemoryStrategy, change: OwnedRecordChange, fence: ?*OutcomeFence) !void {
    const handle = try ms.acquireArenaDeferred();
    errdefer handle.release();
    if (fence) |f| f.retain();
    errdefer if (fence) |f| f.release();

    const alloc = handle.allocator();
    var arena_change = OwnedRecordChange{
        .table_index = change.table_index,
        .namespace_id = change.namespace_id,
        .doc_id = change.doc_id,
        .old_record = null,
        .new_record = null,
    };
    if (change.old_record) |record| arena_change.old_record = try cloneRecord(alloc, record);
    if (change.new_record) |record| arena_change.new_record = try cloneRecord(alloc, record);
    const slice = try alloc.alloc(OwnedRecordChange, 1);
    slice[0] = arena_change;
    cq.push(computeShard(change.namespace_id, change.table_index, change.doc_id, cq.shardCount()), slice, handle, fence);
}

fn cloneRecord(alloc: Allocator, record: typed.Record) !typed.Record {
    return record.clone(alloc);
}
