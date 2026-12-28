const std = @import("std");

const typed_doc_id = @import("../typed/doc_id.zig");
const typed = @import("../typed/types.zig");
const ArenaHandle = @import("../memory/strategy.zig").ArenaHandle;
const spmcBlockingQueue = @import("../queues/spmc_blocking_queue.zig").spmcBlockingQueue;
const OutcomeFence = @import("../storage_engine/outcome_fence.zig").OutcomeFence;

const Allocator = std.mem.Allocator;
const Record = typed.Record;

/// Records borrow storage from the owning ChangeJob arena; never deinit individually.
pub const OwnedRecordChange = struct {
    table_index: usize,
    namespace_id: i64,
    doc_id: typed_doc_id.DocId,
    old_record: ?Record,
    new_record: ?Record,
};

pub const ChangeJob = struct {
    change: OwnedRecordChange,
    arena: ArenaHandle,
    /// Outcomes of the change's transaction, held until its deltas are pushed.
    fence: ?*OutcomeFence = null,

    pub fn deinit(self: *ChangeJob, _: std.mem.Allocator) void {
        self.arena.release();
        // Last: workers deinit a job only after pushing its deltas.
        if (self.fence) |fence| fence.release();
    }
};

const shard_queue_type = spmcBlockingQueue(ChangeJob);

pub const ChangeQueue = struct {
    io: std.Io,
    shards: []shard_queue_type,
    allocator: Allocator,

    pub fn init(io: std.Io, allocator: Allocator, num_shards: usize) !ChangeQueue {
        std.debug.assert(num_shards > 0);
        const shards = try allocator.alloc(shard_queue_type, num_shards);
        for (shards) |*s| s.* = shard_queue_type.init(io, allocator);
        return .{
            .io = io,
            .shards = shards,
            .allocator = allocator,
        };
    }

    /// Takes ownership of one arena reference and one fence reference on both success and failure.
    pub fn push(self: *ChangeQueue, change: OwnedRecordChange, arena: ArenaHandle, fence: ?*OutcomeFence) void {
        const shard = computeShard(change.namespace_id, change.table_index, change.doc_id, self.shards.len);
        var job = ChangeJob{ .change = change, .arena = arena, .fence = fence };
        self.shards[shard].push(job) catch |err| {
            std.log.err("ChangeQueue push failed (shard {d}): {}", .{ shard, err });
            job.deinit(self.allocator);
        };
    }

    pub fn getShard(self: *ChangeQueue, index: usize) *shard_queue_type {
        return &self.shards[index];
    }

    pub fn shardCount(self: *const ChangeQueue) usize {
        return self.shards.len;
    }

    pub fn shutdown(self: *ChangeQueue) void {
        for (self.shards) |*s| s.shutdown();
    }

    pub fn deinit(self: *ChangeQueue) void {
        for (self.shards) |*s| s.deinit();
        self.allocator.free(self.shards);
    }
};

fn computeShard(namespace_id: i64, table_index: usize, doc_id: typed_doc_id.DocId, num_shards: usize) usize {
    var hasher = std.hash.Wyhash.init(0);
    hasher.update(std.mem.asBytes(&namespace_id));
    hasher.update(std.mem.asBytes(&table_index));
    hasher.update(std.mem.asBytes(&doc_id));
    return @intCast(hasher.final() % num_shards);
}
