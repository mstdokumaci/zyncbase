const std = @import("std");

const query_ast = @import("../query/ast.zig");
const latch_mod = @import("../threading/latch.zig");
const typed_doc_id = @import("../typed/doc_id.zig");
const sql = @import("sql.zig");
const MemoryStrategy = @import("../memory/strategy.zig").MemoryStrategy;
const spscQueue = @import("../queues/spsc_queue.zig").spscQueue;

const Allocator = std.mem.Allocator;

pub const CheckpointMode = enum {
    /// Passive mode: checkpoint without blocking readers/writers
    passive,
    /// Full mode: wait for readers to finish, then checkpoint
    full,
    /// Restart mode: checkpoint and reset WAL
    restart,
    /// Truncate mode: checkpoint and truncate WAL to zero bytes
    truncate,
};

pub const CheckpointStats = struct {
    mode: CheckpointMode,
    duration_ms: u64,
    /// SQLite reported that it could not complete the checkpoint as requested:
    /// a concurrent checkpoint held the lock, or a reader/writer prevented the
    /// blocking step. Frame counts alone do not reveal this, because SQLite
    /// reports log/ckpt as -1 when the lock is taken away before they are set.
    busy: bool,
    frames_checkpointed: usize,
    frames_in_wal: usize,
    wal_size_before: usize,
    wal_size_after: usize,
};

/// Latch for checkpoint ops that return stats. This constant is a type,
/// so it uses the PascalCase type naming convention.
// zwanzig-disable-next-line: identifier-style
pub const CheckpointLatch = latch_mod.latch(CheckpointStats);

/// Addressing target extracted from a write op's payload. Used by the flush
/// and batch paths to build eviction keys without re-switching on the union.
pub const OpTarget = struct {
    table_index: usize,
    id: typed_doc_id.DocId,
    namespace_id: i64,
};

/// Extract the (table_index, id, namespace_id) targeted by a write op.
/// Returns null for variants that don't target a single document row
/// (checkpoint, resolve_session, batch).
pub fn getOpTarget(op: WriteOp) ?OpTarget {
    return switch (op) {
        .upsert => |o| .{ .table_index = o.table_index, .id = o.id, .namespace_id = o.namespace_id },
        .update => |o| .{ .table_index = o.table_index, .id = o.id, .namespace_id = o.namespace_id },
        .delete => |o| .{ .table_index = o.table_index, .id = o.id, .namespace_id = o.namespace_id },
        else => null,
    };
}

/// The connection and request id a write outcome is reported to.
pub const WriteAck = struct {
    conn_id: u64,
    loop_id: u8,
    msg_id: u64,
};

pub const WriteOp = union(enum) {
    checkpoint: struct { mode: CheckpointMode, latch: *CheckpointLatch },
    upsert: struct {
        table_index: usize,
        id: typed_doc_id.DocId,
        namespace_id: i64,
        owner_doc_id: typed_doc_id.DocId,
        columns: []sql.ColumnValue,
        guard_predicate: ?query_ast.FilterPredicate = null,
        /// Why this set may not create the row; the writer returns it only
        /// when the row is missing at execution time.
        create_denial: ?anyerror = null,
        timestamp: i64,
        ack: ?WriteAck = null,
    },
    update: struct {
        table_index: usize,
        id: typed_doc_id.DocId,
        namespace_id: i64,
        columns: []sql.ColumnValue,
        increments: []sql.IncrementValue = &.{},
        guard_predicate: ?query_ast.FilterPredicate = null,
        precondition_predicate: ?query_ast.FilterPredicate = null,
        timestamp: i64,
        ack: ?WriteAck = null,
    },
    delete: struct {
        table_index: usize,
        id: typed_doc_id.DocId,
        namespace_id: i64,
        guard_predicate: ?query_ast.FilterPredicate = null,
        precondition_predicate: ?query_ast.FilterPredicate = null,
        ack: ?WriteAck = null,
    },
    resolve_session: struct {
        conn_id: u64,
        loop_id: u8,
        msg_id: u64,
        scope_seq: u64,
        namespace: []const u8,
        external_user_id: []const u8,
        timestamp: i64,
        is_presence: bool = false,
    },
    batch: struct {
        entries: []WriteOp,
        /// Entries carry no ack of their own; the batch reports one outcome.
        ack: ?WriteAck = null,
    },

    /// Where the writer reports this op's outcome; null for internal writes.
    pub fn ack(self: WriteOp) ?WriteAck {
        return switch (self) {
            .upsert => |op| op.ack,
            .update => |op| op.ack,
            .delete => |op| op.ack,
            .batch => |op| op.ack,
            else => null,
        };
    }

    pub fn deinit(self: WriteOp, allocator: Allocator) void {
        switch (self) {
            .upsert => |op| {
                for (op.columns) |col| col.value.deinit(allocator);
                allocator.free(op.columns);
                if (op.guard_predicate) |*pred| pred.freeMemory(allocator);
            },
            .update => |op| {
                for (op.columns) |col| col.value.deinit(allocator);
                allocator.free(op.columns);
                if (op.increments.len > 0) allocator.free(op.increments);
                if (op.guard_predicate) |*pred| pred.freeMemory(allocator);
                if (op.precondition_predicate) |*pred| pred.freeMemory(allocator);
            },
            .delete => |op| {
                if (op.guard_predicate) |*pred| pred.freeMemory(allocator);
                if (op.precondition_predicate) |*pred| pred.freeMemory(allocator);
            },
            .resolve_session => |op| {
                allocator.free(op.namespace);
                allocator.free(op.external_user_id);
            },
            .batch => |op| {
                for (op.entries) |entry| entry.deinit(allocator);
                allocator.free(op.entries);
            },
            else => {},
        }
    }
};

pub const write_queue_type = spscQueue(WriteOp, MemoryStrategy.IndexPool);
