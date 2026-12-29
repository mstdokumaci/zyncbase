const std = @import("std");

const typed_doc_id = @import("../typed/doc_id.zig");
const typed = @import("../typed/types.zig");
const ArenaHandle = @import("../memory/strategy.zig").ArenaHandle;
const spmcBlockingQueue = @import("../queues/spmc_blocking_queue.zig").spmcBlockingQueue;
const OutcomeFence = @import("../storage_engine/outcome_fence.zig").OutcomeFence;

const Allocator = std.mem.Allocator;
const Record = typed.Record;

/// Records borrow storage from the owning ChangeBatch arena; never deinit individually.
pub const OwnedRecordChange = struct {
    table_index: usize,
    namespace_id: i64,
    doc_id: typed_doc_id.DocId,
    old_record: ?Record,
    new_record: ?Record,
};

/// `changes` and every record slice it points to must be backed by `arena`.
pub const ChangeBatch = struct {
    changes: []const OwnedRecordChange,
    arena: ArenaHandle,
    /// Outcomes of the changes' transaction, held until all deltas are pushed.
    fence: ?*OutcomeFence = null,

    pub fn deinit(self: *ChangeBatch, _: std.mem.Allocator) void {
        self.arena.release();
        // Last: workers deinit a batch only after pushing all of its deltas.
        if (self.fence) |fence| fence.release();
    }
};

const shard_queue_type = spmcBlockingQueue(ChangeBatch);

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
    /// `changes` must be non-empty, homogeneous to `shard_index`, and arena-owned.
    pub fn push(
        self: *ChangeQueue,
        shard_index: usize,
        changes: []const OwnedRecordChange,
        arena: ArenaHandle,
        fence: ?*OutcomeFence,
    ) void {
        std.debug.assert(shard_index < self.shards.len);
        std.debug.assert(changes.len > 0);
        for (changes) |change| {
            std.debug.assert(computeShard(change.namespace_id, change.table_index, change.doc_id, self.shards.len) == shard_index);
        }
        var batch = ChangeBatch{ .changes = changes, .arena = arena, .fence = fence };
        self.shards[shard_index].push(batch) catch |err| {
            std.log.err("ChangeQueue push failed (shard {d}): {}", .{ shard_index, err });
            batch.deinit(self.allocator);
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

pub fn computeShard(namespace_id: i64, table_index: usize, doc_id: typed_doc_id.DocId, num_shards: usize) usize {
    var hasher = std.hash.Wyhash.init(0);
    hasher.update(std.mem.asBytes(&namespace_id));
    hasher.update(std.mem.asBytes(&table_index));
    hasher.update(std.mem.asBytes(&doc_id));
    return @intCast(hasher.final() % num_shards);
}
