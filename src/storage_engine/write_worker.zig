const std = @import("std");

const sqlite = @import("sqlite");

const query_ast = @import("../query/ast.zig");
const schema_system = @import("../schema/system.zig");
const schema_types = @import("../schema/types.zig");
const change_queue_mod = @import("../subscription/change_queue.zig");
const typed_doc_id = @import("../typed/doc_id.zig");
const typed = @import("../typed/types.zig");
const storage_cache = @import("cache.zig");
const connection = @import("connection.zig");
const errors = @import("errors.zig");
const filter_sql = @import("filter_sql.zig");
const reader = @import("reader.zig");
const sql = @import("sql.zig");
const write_queue = @import("write_queue.zig");
const SessionResolver = @import("../authorization/session_resolver.zig").SessionResolver;
const PerformanceConfig = @import("../config/state.zig").Config.PerformanceConfig;
const SendQueueType = @import("../connection/send_queue.zig").SendQueue;
const MemoryStrategy = @import("../memory/strategy.zig").MemoryStrategy;
const managedThread = @import("../threading/managed_thread.zig").managedThread;
const Notifier = @import("../threading/notifier.zig").Notifier;
const WaitGroup = @import("../threading/wait_group.zig").WaitGroup;
const OutcomeFence = @import("outcome_fence.zig").OutcomeFence;

const Allocator = std.mem.Allocator;
const ChangeQueue = change_queue_mod.ChangeQueue;
const OwnedRecordChange = change_queue_mod.OwnedRecordChange;
const DocId = typed_doc_id.DocId;
const Record = typed.Record;
const StorageError = errors.StorageError;
const StatementCache = sql.StatementCache;
const WriteAck = write_queue.WriteAck;
const WriteOp = write_queue.WriteOp;
const write_queue_type = write_queue.write_queue_type;

const Rejection = struct {
    index: usize,
    err: anyerror,
};

fn rejectionFor(rejected: []const Rejection, op_idx: usize) ?anyerror {
    for (rejected) |rejection| {
        if (rejection.index == op_idx) return rejection.err;
    }
    return null;
}

/// Classify a database error, log it, and optionally deinit an old record.
/// Used as the catch handler in executeBatch* / handle*Entry functions.
fn mapAndLogError(
    label: []const u8,
    err: anyerror,
    table_name: []const u8,
    allocator: Allocator,
    old_record: ?Record,
) anyerror {
    if (old_record) |r| r.deinit(allocator);
    const classified_err = errors.classifyError(err);
    errors.logDatabaseError(label, classified_err, table_name);
    return classified_err;
}

pub fn claimNextCreatedAt(last: *i64, candidate_us: i64) StorageError!i64 {
    if (last.* < 0 or last.* >= schema_system.max_safe_timestamp_us or candidate_us < 0 or candidate_us > schema_system.max_safe_timestamp_us) {
        return StorageError.InvalidOperation;
    }
    const next = @max(candidate_us, last.* + 1);
    last.* = next;
    return next;
}

pub const WriteWorker = struct {
    io: std.Io,
    allocator: Allocator,
    memory_strategy: *MemoryStrategy,
    conn: sqlite.Db,
    stmt_cache: StatementCache,
    /// Pre-prepared `SELECT <cols> FROM "<table>" WHERE "id"=? AND "namespace_id"=?`
    /// per table, indexed by `table.index`. Used by `getDocumentHelper` (prefetch
    /// + guard post-check), the hottest read path on the writer. Prepared in
    /// `StorageEngine.start()`; finalized in `deinit`.
    select_document_stmts: []?*sqlite.c.sqlite3_stmt = &.{},
    /// Pre-prepared stmt for `sql.resolveNamespaceId`. Compile-time SQL literal,
    /// stable for process lifetime. Prepared in `StorageEngine.start()`.
    resolve_namespace_stmt: ?*sqlite.c.sqlite3_stmt = null,
    /// Pre-prepared stmt for `sql.resolveUserId`. Compile-time SQL literal.
    /// Prepared in `StorageEngine.start()`.
    resolve_user_stmt: ?*sqlite.c.sqlite3_stmt = null,
    thread: managedThread(WriteWorker),
    flush_wg: WaitGroup,
    change_queue: ?*ChangeQueue,
    /// Live subscription count; set before `start` when subscription workers
    /// consume `change_queue`. Null means no outcome waits for deltas.
    subscription_count: ?*const std.atomic.Value(usize) = null,
    session_resolver: ?*SessionResolver,
    send_queue: ?*SendQueueType,
    notifier: Notifier,
    namespace_cache: *storage_cache.namespace_cache_type,
    identity_cache: *storage_cache.identity_cache_type,
    last_created_at: []i64,
    schema: *const schema_types.Schema,
    is_healthy: std.atomic.Value(bool),
    /// Resolution batches taken by the bulk path and the individual fallback.
    /// Diagnostic counters; the bulk-path test asserts the fallback stays idle.
    bulk_resolution_batches: usize = 0,
    individual_resolution_batches: usize = 0,
    queue: write_queue_type,
    performance_config: PerformanceConfig,
    db_path: [:0]const u8,
    in_memory: bool,
    /// Per-batch arena for JIT SQL generation and guard rendering.
    /// Acquired from MemoryStrategy pool at init, held for worker lifetime.
    /// Reset (retaining up to MemoryStrategy.arena_retain_limit) at the start of each batch flush.
    batch_arena: *std.heap.ArenaAllocator,
    /// Reusable scratch buffer for streaming array-to-JSON serialization.
    /// Reset (length only) between uses; capacity is retained for steady-state reuse.
    json_buf: sql.JsonBuf,

    pub fn beginOp(self: *WriteWorker) void {
        self.flush_wg.add(1);
    }

    pub fn endOp(self: *WriteWorker, count: usize) void {
        self.flush_wg.done(count);
    }

    pub fn enqueueOp(self: *WriteWorker, op: WriteOp) !void {
        self.thread.lockWork();
        defer self.thread.unlockWork();
        if (!self.is_healthy.load(.acquire)) {
            return StorageError.EngineUnhealthy;
        }
        self.beginOp();
        self.queue.push(op) catch |err| {
            self.endOp(1);
            return err;
        };
        self.thread.signal();
    }

    pub fn isHealthy(self: *const WriteWorker) bool {
        return self.is_healthy.load(.acquire);
    }

    pub fn pendingOpCount(self: *const WriteWorker) usize {
        return self.flush_wg.value();
    }

    pub fn notifyChanges(self: *WriteWorker) void {
        self.notifier.notify();
    }

    fn claimCreatedAt(self: *WriteWorker, table_index: usize, candidate_us: i64) StorageError!i64 {
        if (table_index >= self.last_created_at.len) return StorageError.UnknownTable;
        return claimNextCreatedAt(&self.last_created_at[table_index], candidate_us);
    }

    /// Collects a transaction's outcomes; null when none are tracked or the
    /// fence cannot be created (the client's write timeout then reports it).
    fn createFence(self: *WriteWorker, tracked: bool) ?*OutcomeFence {
        if (!tracked) return null;
        const sq = self.send_queue orelse {
            std.log.warn("WriteWorker: send_queue not set, dropping write outcomes", .{});
            return null;
        };
        return OutcomeFence.create(self.memory_strategy, sq, self.notifier) catch |err| {
            std.log.err("WriteWorker: failed to create outcome fence, dropping write outcomes: {}", .{err});
            return null;
        };
    }

    /// The fence the transaction's change jobs carry. Without subscribers no
    /// delta can follow, so outcomes publish as soon as the writer releases.
    fn orderedFence(self: *const WriteWorker, fence: ?*OutcomeFence) ?*OutcomeFence {
        const count = self.subscription_count orelse return null;
        return if (count.load(.acquire) > 0) fence else null;
    }

    /// Reports one outcome that has no deltas to wait for.
    fn reportOutcome(self: *WriteWorker, ack: WriteAck, err: anyerror) void {
        const fence = self.createFence(true) orelse return;
        fence.add(ack, err, null);
        fence.release();
    }

    pub fn spawn(self: *WriteWorker) !void {
        try self.thread.spawn(writeThreadLoop, self, "writer");
    }

    pub fn stop(self: *WriteWorker) void {
        self.thread.stop();
    }

    pub fn flushPendingWrites(self: *WriteWorker) void {
        std.log.debug("flushPendingWrites: count={}", .{self.pendingOpCount()});
        self.flush_wg.wait();
    }

    pub fn setupConn(self: *WriteWorker) *sqlite.Db {
        return &self.conn;
    }

    pub fn finalizeStmts(self: *WriteWorker) void {
        if (self.select_document_stmts.len > 0) {
            sql.finalizeStaticStmts(self.select_document_stmts);
            self.allocator.free(self.select_document_stmts);
            self.select_document_stmts = &.{};
        }
        if (self.resolve_namespace_stmt) |s| {
            _ = sqlite.c.sqlite3_finalize(s);
            self.resolve_namespace_stmt = null;
        }
        if (self.resolve_user_stmt) |s| {
            _ = sqlite.c.sqlite3_finalize(s);
            self.resolve_user_stmt = null;
        }
        self.stmt_cache.deinit(self.allocator);
    }

    pub fn deinit(self: *WriteWorker) void {
        self.json_buf.deinit();
        self.finalizeStmts();
        self.conn.deinit();
        self.allocator.free(self.db_path);
        while (self.queue.pop()) |op| {
            op.deinit(self.allocator);
        }
        self.queue.deinit();
        self.memory_strategy.releaseArena(self.batch_arena);
    }
    // Use sqlite3_exec for transaction-control statements because sqlite.Db.exec
    // logs an error from Statement.deinit when a control statement is expected to fail.
    fn execTransactionControl(conn: *sqlite.Db, statement: [:0]const u8) !void {
        var err_msg: [*c]u8 = null;
        const rc = sqlite.c.sqlite3_exec(conn.db, statement.ptr, null, null, &err_msg);
        defer if (err_msg != null) sqlite.c.sqlite3_free(err_msg);
        if (rc != sqlite.c.SQLITE_OK) {
            if (err_msg != null) {
                std.log.debug("SQLite transaction control failed for {s}: {s}", .{ statement, std.mem.span(err_msg) });
            }
            return errors.classifyStepError(conn);
        }
    }

    fn execTransactionControlChecked(conn: *sqlite.Db, statement: [:0]const u8, comptime label: []const u8) !void {
        execTransactionControl(conn, statement) catch |err| {
            const classified_err = errors.classifyError(err);
            errors.logDatabaseError(label, classified_err, "");
            return classified_err;
        };
    }

    fn getDocumentHelper(
        self: *WriteWorker,
        table_index: usize,
        namespace_id: i64,
        id: DocId,
    ) !?Record {
        const table_metadata = self.schema.tableByIndex(table_index) orelse return null;
        const stmt = self.select_document_stmts[table_metadata.index] orelse return error.StatementNotPrepared;
        var mstmt = try sql.acquireStaticStmt(stmt);
        defer mstmt.release();
        return reader.execSelectDocument(self.allocator, &self.conn, mstmt.stmt, id, namespace_id, table_metadata, null, &self.json_buf);
    }

    /// Probe whether a row matches a predicate, inside the open write
    /// transaction. Used only on the rejection path; the happy path never
    /// executes this.
    fn matchesPredicate(
        self: *WriteWorker,
        table_metadata: *const schema_types.Table,
        namespace_id: i64,
        id: DocId,
        predicate: *const query_ast.FilterPredicate,
    ) !bool {
        const arena_alloc = self.batch_arena.allocator();
        const rendered = (try filter_sql.renderAndClause(arena_alloc, table_metadata, predicate)) orelse return true;
        const sql_str = try std.mem.concat(arena_alloc, u8, &.{
            "SELECT 1 FROM ",
            table_metadata.name_quoted,
            " WHERE ",
            schema_system.quoted_id,
            "=? AND ",
            schema_system.quoted_namespace_id,
            "=?",
            rendered.sql,
            " LIMIT 1",
        });
        var mstmt = try self.stmt_cache.acquire(self.allocator, &self.conn, std.hash.Wyhash.hash(0, sql_str), sql_str);
        defer mstmt.release();
        const stmt = mstmt.stmt;

        try sql.bindDocIdNamespace(stmt, &self.conn, 1, id, namespace_id);
        var bind_idx: c_int = 3;
        try self.bindValueSlice(stmt, &bind_idx, rendered.values);
        return try sql.stepHasMore(&self.conn, stmt);
    }

    fn hasNamespacedReferences(
        self: *WriteWorker,
        table_metadata: *const schema_types.Table,
        columns: []const sql.ColumnValue,
    ) bool {
        if (!table_metadata.namespaced) return false;
        for (columns) |col| {
            if (col.index >= table_metadata.fields.len) continue;
            const target = table_metadata.fields[col.index].references orelse continue;
            const parent = self.schema.table(target) orelse continue;
            if (parent.namespaced) return true;
        }
        return false;
    }

    /// References never cross tenants: a namespaced row may point to a global
    /// row or to one in its own namespace. The SQLite foreign key matches by id
    /// only, so this checks the namespace before the statement runs. A miss
    /// fails like a missing parent, revealing nothing about other namespaces.
    fn checkReferenceNamespaces(
        self: *WriteWorker,
        table_metadata: *const schema_types.Table,
        namespace_id: i64,
        id: DocId,
        columns: []const sql.ColumnValue,
    ) !void {
        if (!table_metadata.namespaced) return;
        for (columns) |col| {
            if (col.index >= table_metadata.fields.len) return StorageError.UnknownField;
            const target = table_metadata.fields[col.index].references orelse continue;
            const parent = self.schema.table(target) orelse return StorageError.UnknownTable;
            if (!parent.namespaced) continue;
            const parent_id = switch (col.value) {
                .scalar => |scalar| switch (scalar) {
                    .doc_id => |doc_id| doc_id,
                    else => continue,
                },
                else => continue, // null clears the reference
            };
            // A row may reference itself; it does not exist until this statement runs.
            if (parent.index == table_metadata.index and parent_id == id) continue;

            const sql_str = try std.mem.concat(self.batch_arena.allocator(), u8, &.{
                "SELECT 1 FROM ",
                parent.name_quoted,
                " WHERE ",
                schema_system.quoted_id,
                "=? AND ",
                schema_system.quoted_namespace_id,
                "=?",
            });
            var mstmt = try self.stmt_cache.acquire(self.allocator, &self.conn, std.hash.Wyhash.hash(0, sql_str), sql_str);
            defer mstmt.release();
            try sql.bindDocIdNamespace(mstmt.stmt, &self.conn, 1, parent_id, namespace_id);
            if (!try sql.stepHasMore(&self.conn, mstmt.stmt)) return StorageError.ConstraintViolation;
        }
    }

    /// The reference namespace probe is a constraint check, so it must not
    /// preempt the row-existence, auth, and client-precondition outcomes.
    /// `old_record` is the prefetched row, when the caller has one.
    fn checkReferenceNamespacesForUpdate(
        self: *WriteWorker,
        entry: anytype,
        namespace_id: i64,
        table_metadata: *const schema_types.Table,
        old_record: ?Record,
    ) !void {
        if (!self.hasNamespacedReferences(table_metadata, entry.columns)) return;

        var fetched: ?Record = null;
        defer if (fetched) |record| record.deinit(self.allocator);
        const existing = old_record orelse blk: {
            fetched = try self.getDocumentHelper(table_metadata.index, namespace_id, entry.id);
            break :blk fetched;
        };
        if (existing == null) return;

        if (entry.guard_predicate) |*guard| {
            if (!try self.matchesPredicate(table_metadata, namespace_id, entry.id, guard)) return;
        }
        if (entry.precondition_predicate) |*precondition| {
            if (!try self.matchesPredicate(table_metadata, namespace_id, entry.id, precondition)) return;
        }
        try self.checkReferenceNamespaces(table_metadata, namespace_id, entry.id, entry.columns);
    }

    /// Classify a zero-row write. Returns null for an idempotent no-op (an
    /// auth-only guard on a missing row), otherwise the rejection error.
    ///
    /// Auth is classified before the client precondition so a false
    /// precondition cannot reveal anything about an unreadable row.
    fn classifyRejectedWrite(
        self: *WriteWorker,
        table_index: usize,
        namespace_id: i64,
        id: DocId,
        guard_predicate: ?*const query_ast.FilterPredicate,
        precondition_predicate: ?*const query_ast.FilterPredicate,
        has_increments: bool,
    ) !?anyerror {
        const table_metadata = self.schema.tableByIndex(table_index) orelse return StorageError.UnknownTable;
        const existing = getDocumentHelper(self, table_index, namespace_id, id) catch |err| {
            const classified_err = errors.classifyError(err);
            std.log.err("Write rejection probe failed: {}", .{classified_err});
            return classified_err;
        };

        if (existing == null) {
            if (precondition_predicate != null or has_increments) return @as(?anyerror, error.PreconditionFailed);
            return null; // auth-only guard on a missing row is an idempotent no-op
        }
        existing.?.deinit(self.allocator);

        if (guard_predicate) |pred| {
            if (!try self.matchesPredicate(table_metadata, namespace_id, id, pred)) return @as(?anyerror, error.PermissionDenied);
        }
        if (precondition_predicate) |pred| {
            if (!try self.matchesPredicate(table_metadata, namespace_id, id, pred)) return @as(?anyerror, error.PreconditionFailed);
        }
        if (has_increments) return @as(?anyerror, error.PreconditionFailed);
        return @as(?anyerror, error.PermissionDenied);
    }

    /// Pre-write snapshot used only for insert-vs-update classification in the
    /// change-queue path. Guard conflicts are resolved post-write via
    /// checkGuardConflict, so no prefetch happens when change_queue is null.
    fn prefetchOldRecord(
        self: *WriteWorker,
        comptime op_label: []const u8,
        entry: anytype,
        namespace_id: i64,
    ) ?Record {
        if (self.change_queue != null) {
            if (getDocumentHelper(self, entry.table_index, namespace_id, entry.id)) |record| {
                return record;
            } else |err| {
                std.log.err("Failed to capture old state ({s}) for table index {d}: {}", .{ op_label, entry.table_index, err });
            }
        }
        return null;
    }

    fn operationForEndpoints(old_record: ?Record, new_record: ?Record) OwnedRecordChange.Operation {
        if (new_record == null) return .delete;
        if (old_record == null) return .insert;
        return .update;
    }

    fn accumulateOwnedChange(
        allocator: Allocator,
        index_allocator: Allocator,
        pending_changes: *std.ArrayList(OwnedRecordChange),
        pending_change_index: *std.AutoHashMapUnmanaged(write_queue.OpTarget, usize),
        namespace_id: i64,
        table_index: usize,
        doc_id: DocId,
        old_record: ?Record,
        new_record: ?Record,
    ) !void {
        const key: write_queue.OpTarget = .{
            .namespace_id = namespace_id,
            .table_index = table_index,
            .id = doc_id,
        };
        const index_entry = try pending_change_index.getOrPut(index_allocator, key);
        if (index_entry.found_existing) {
            const change = &pending_changes.items[index_entry.value_ptr.*];
            if (change.new_record) |record| record.deinit(allocator);
            if (old_record) |record| record.deinit(allocator);
            change.new_record = new_record;
            change.operation = operationForEndpoints(change.old_record, change.new_record);
            return;
        }

        errdefer _ = pending_change_index.remove(key);
        try pending_changes.append(allocator, .{
            .namespace_id = namespace_id,
            .table_index = table_index,
            .doc_id = doc_id,
            .operation = operationForEndpoints(old_record, new_record),
            .old_record = old_record,
            .new_record = new_record,
        });
        index_entry.value_ptr.* = pending_changes.items.len - 1;
    }

    fn flushPendingChanges(
        self: *WriteWorker,
        pending_changes: *std.ArrayList(OwnedRecordChange),
        fence: ?*OutcomeFence,
    ) void {
        var changes_pushed = false;
        for (pending_changes.items) |raw_change| {
            var change = raw_change;
            if (change.old_record == null and change.new_record == null) {
                change.deinit(self.allocator);
                continue;
            }
            if (self.change_queue) |cq| {
                if (fence) |f| f.retain();
                cq.push(change, self.allocator, fence);
                changes_pushed = true;
            } else {
                change.deinit(self.allocator);
            }
        }
        pending_changes.clearRetainingCapacity();

        if (changes_pushed) {
            self.notifyChanges();
        }
    }

    inline fn resolveEntryTarget(
        self: *WriteWorker,
        entry: anytype,
        op_idx: usize,
        fail_fast: bool,
        rejected: *std.ArrayList(Rejection),
    ) !EntryTarget {
        const table = self.schema.tableByIndex(entry.table_index) orelse {
            std.log.debug("Unknown table index {d} in op #{d}", .{ entry.table_index, op_idx });
            if (fail_fast) try rejected.append(self.allocator, .{ .index = op_idx, .err = StorageError.UnknownTable });
            return StorageError.UnknownTable;
        };
        return .{
            .table = table,
            .namespace_id = if (table.namespaced) entry.namespace_id else schema_system.global_namespace_id,
        };
    }

    /// `fence`, when set, rides on every change the commit pushes.
    fn runTransaction(
        self: *WriteWorker,
        ops: []const WriteOp,
        tx_started: *bool,
        rejected: *std.ArrayList(Rejection),
        fail_fast: bool,
        fence: ?*OutcomeFence,
    ) !void {
        var pending_changes = std.ArrayList(OwnedRecordChange).empty;
        defer {
            for (pending_changes.items) |*c| c.deinit(self.allocator);
            pending_changes.deinit(self.allocator);
        }
        const arena_allocator = self.batch_arena.allocator();
        var pending_change_index = std.AutoHashMapUnmanaged(write_queue.OpTarget, usize).empty;
        defer pending_change_index.deinit(arena_allocator);

        try execTransactionControlChecked(&self.conn, "BEGIN TRANSACTION", "runTransaction BEGIN");
        tx_started.* = true;
        errdefer {
            if (tx_started.*) {
                execTransactionControl(&self.conn, "ROLLBACK") catch |rollback_err| {
                    const classified_err = errors.classifyError(rollback_err);
                    errors.logDatabaseError("runTransaction ROLLBACK", classified_err, "");
                };
                tx_started.* = false;
            }
        }

        var ctx = BatchCtx{
            .self = self,
            .pending_changes = &pending_changes,
            .pending_change_index = &pending_change_index,
        };

        try self.runOps(&ctx, ops, fail_fast, rejected);

        try commitBatchAndApply(self, tx_started, &pending_changes, fence);
    }

    fn runOps(
        self: *WriteWorker,
        ctx: *BatchCtx,
        ops: []const WriteOp,
        fail_fast: bool,
        rejected: *std.ArrayList(Rejection),
    ) !void {
        for (ops, 0..) |op, op_idx| {
            const rejection = try executeOp(ctx, op, op_idx, fail_fast, rejected);
            if (rejection) |err| {
                try rejected.append(self.allocator, .{ .index = op_idx, .err = err });
                // (fail_fast=true) aborts on the first rejection; the flush
                // path continues so one rejected op doesn't stall a flush of N
                // writes.
                if (fail_fast) return err;
            }
        }
    }

    fn executeOp(
        ctx: *BatchCtx,
        op: WriteOp,
        op_idx: usize,
        fail_fast: bool,
        rejected: *std.ArrayList(Rejection),
    ) !?anyerror {
        const self = ctx.self;
        return switch (op) {
            .upsert => |iop| blk: {
                const target = try self.resolveEntryTarget(iop, op_idx, fail_fast, rejected);
                break :blk executeUpsertEntry(ctx, iop, target.namespace_id, target.table);
            },
            .update => |uop| blk: {
                const target = try self.resolveEntryTarget(uop, op_idx, fail_fast, rejected);
                break :blk executeUpdateEntry(ctx, uop, target.namespace_id, target.table);
            },
            .delete => |dop| blk: {
                const target = try self.resolveEntryTarget(dop, op_idx, fail_fast, rejected);
                break :blk executeDeleteEntry(ctx, dop, target.namespace_id, target.table);
            },
            else => {
                std.log.debug("Unsupported WriteOp variant at op #{d}", .{op_idx});
                if (fail_fast) try rejected.append(self.allocator, .{ .index = op_idx, .err = StorageError.InvalidOperation });
                return StorageError.InvalidOperation;
            },
        } catch |err| {
            if (fail_fast) {
                try rejected.append(self.allocator, .{ .index = op_idx, .err = err });
                return err;
            }
            // A constraint failure undoes only its own statement and records no
            // pending state, so the rest of the flush can still commit.
            if (isStatementLocalFailure(err) and sqlite.c.sqlite3_get_autocommit(self.conn.db) == 0) {
                return @as(?anyerror, err);
            }
            return err;
        };
    }

    fn isStatementLocalFailure(err: anyerror) bool {
        return err == StorageError.UniqueConstraintViolation or err == StorageError.ConstraintViolation;
    }

    /// Handles post-execute bookkeeping shared by all three write paths:
    /// change log push and guard-conflict detection.
    /// `old_record` / `new_record` ownership is consumed here: caller must
    /// not deinit them afterwards regardless of the return value.
    /// Returns true on success (row was affected or no guard conflict),
    /// false when a guard conflict was detected (caller tracks as rejected).
    fn applyWriteResult(
        self: *WriteWorker,
        ctx: *BatchCtx,
        table_metadata: *const schema_types.Table,
        namespace_id: i64,
        doc_id: typed_doc_id.DocId,
        has_guard: bool,
        is_delete: bool,
        old_record: ?Record,
        new_record: ?Record,
    ) !bool {
        if (new_record != null or (is_delete and old_record != null)) {
            // Row was affected: push change.
            errdefer {
                if (old_record) |r| r.deinit(self.allocator);
                if (new_record) |r| r.deinit(self.allocator);
            }
            try pushRowChange(ctx, namespace_id, table_metadata.index, doc_id, old_record, new_record);
            return true;
        } else {
            // Row was not affected: check for guard conflict.
            const guard_conflict = old_record != null and has_guard;
            if (old_record) |r| r.deinit(self.allocator);
            if (new_record) |r| r.deinit(self.allocator);
            return !guard_conflict;
        }
    }

    fn pushRowChange(
        ctx: *BatchCtx,
        namespace_id: i64,
        table_index: usize,
        doc_id: typed_doc_id.DocId,
        old_record: ?Record,
        new_record: ?Record,
    ) !void {
        const self = ctx.self;
        if (self.change_queue != null) {
            accumulateOwnedChange(
                self.allocator,
                self.batch_arena.allocator(),
                ctx.pending_changes,
                ctx.pending_change_index,
                namespace_id,
                table_index,
                doc_id,
                old_record,
                new_record,
            ) catch |err| {
                const classified_err = errors.classifyError(err);
                std.log.err("Failed to capture row change: {}", .{classified_err});
                return classified_err;
            };
        } else {
            if (old_record) |r| r.deinit(self.allocator);
            if (new_record) |r| r.deinit(self.allocator);
        }
    }

    /// Unified set handler shared by the flush-batched write path and the
    /// atomic batch-op path. The writer classifies create vs update here,
    /// inside the transaction, so earlier queued writes are always visible.
    /// Returns null on success, otherwise the rejection error.
    fn executeUpsertEntry(
        ctx: *BatchCtx,
        entry: anytype,
        namespace_id: i64,
        table_metadata: *const schema_types.Table,
    ) !?anyerror {
        const self = ctx.self;

        const old_record = self.getDocumentHelper(entry.table_index, namespace_id, entry.id) catch |err| {
            return mapAndLogError("upsertEntry read", err, table_metadata.name, self.allocator, null);
        };
        if (old_record) |record| {
            // UPDATE, not ON CONFLICT: SQLite checks NOT NULL on the INSERT
            // branch first, so a partial set on an existing row would fail.
            const update: @FieldType(WriteOp, "update") = .{
                .table_index = entry.table_index,
                .id = entry.id,
                .namespace_id = entry.namespace_id,
                .columns = entry.columns,
                .guard_predicate = entry.guard_predicate,
                .timestamp = entry.timestamp,
            };
            return finishUpdate(ctx, update, namespace_id, table_metadata, record);
        }

        if (entry.create_denial) |err| return @as(?anyerror, err);

        const owner_doc_id = if (table_metadata.is_users_table) entry.id else entry.owner_doc_id;
        const maybe_new_record = executeUpsert(self, entry, namespace_id, owner_doc_id, table_metadata) catch |err| {
            return mapAndLogError("upsertEntry", err, table_metadata.name, self.allocator, null);
        };
        // The INSERT branch always returns a row. None means ON CONFLICT hit
        // the id in another namespace: ids are unique per table.
        const new_record = maybe_new_record orelse return @as(?anyerror, StorageError.DocumentIdConflict);
        _ = try applyWriteResult(self, ctx, table_metadata, namespace_id, entry.id, false, false, null, new_record);
        return null;
    }

    /// Unified update handler shared by both write paths. See executeUpsertEntry.
    fn executeUpdateEntry(
        ctx: *BatchCtx,
        entry: anytype,
        namespace_id: i64,
        table_metadata: *const schema_types.Table,
    ) !?anyerror {
        const old_record = ctx.self.prefetchOldRecord("pre-UPDATE", entry, namespace_id);
        return finishUpdate(ctx, entry, namespace_id, table_metadata, old_record);
    }

    /// Runs the UPDATE for `entry`. Consumes `old_record`.
    fn finishUpdate(
        ctx: *BatchCtx,
        entry: anytype,
        namespace_id: i64,
        table_metadata: *const schema_types.Table,
        old_record: ?Record,
    ) !?anyerror {
        const self = ctx.self;

        self.checkReferenceNamespacesForUpdate(entry, namespace_id, table_metadata, old_record) catch |err| {
            return mapAndLogError("updateEntry", err, table_metadata.name, self.allocator, old_record);
        };

        const maybe_new_record = executeUpdate(self, entry, namespace_id, table_metadata) catch |err| {
            return mapAndLogError("updateEntry", err, table_metadata.name, self.allocator, old_record);
        };

        if (maybe_new_record == null and
            (entry.guard_predicate != null or entry.precondition_predicate != null or entry.increments.len > 0))
        {
            if (old_record) |r| r.deinit(self.allocator);
            const guard_ptr: ?*const query_ast.FilterPredicate = if (entry.guard_predicate) |*p| p else null;
            const precondition_ptr: ?*const query_ast.FilterPredicate = if (entry.precondition_predicate) |*p| p else null;
            return try self.classifyRejectedWrite(entry.table_index, namespace_id, entry.id, guard_ptr, precondition_ptr, entry.increments.len > 0);
        }

        const applied = try applyWriteResult(self, ctx, table_metadata, namespace_id, entry.id, entry.guard_predicate != null, false, old_record, maybe_new_record);
        if (!applied) return @as(?anyerror, error.PermissionDenied);
        return null;
    }

    fn recordIdentity(record: Record) !struct { id: DocId, namespace_id: i64 } {
        if (record.values.len < schema_system.leading_system_field_count) return StorageError.ColumnCountMismatch;
        const id = switch (record.values[schema_system.id_field_index]) {
            .scalar => |value| switch (value) {
                .doc_id => |doc_id| doc_id,
                else => return StorageError.TypeMismatch,
            },
            else => return StorageError.TypeMismatch,
        };
        const namespace_id = switch (record.values[schema_system.namespace_id_field_index]) {
            .scalar => |value| switch (value) {
                .integer => |ns| ns,
                else => return StorageError.TypeMismatch,
            },
            else => return StorageError.TypeMismatch,
        };
        return .{ .id = id, .namespace_id = namespace_id };
    }

    fn deinitReferentialChanges(allocator: Allocator, changes: *std.ArrayList(ReferentialChange)) void {
        for (changes.items) |*change| {
            if (change.old_record) |record| record.deinit(allocator);
            change.old_record = null;
        }
        changes.deinit(allocator);
    }

    fn referentialLookups(ctx: *BatchCtx) ![]const ReferentialLookup {
        if (ctx.referential_lookups) |lookups| return lookups;

        const self = ctx.self;
        const arena_allocator = self.batch_arena.allocator();
        var lookups = std.ArrayList(ReferentialLookup).empty;
        for (self.schema.tables) |*child_table| {
            for (child_table.userFields()) |field| {
                const reference = field.references orelse continue;
                const action: ReferentialAction = switch (field.on_delete orelse .restrict) {
                    .restrict => continue,
                    .cascade => .delete,
                    .set_null => .set_null,
                };
                const parent_table = self.schema.table(reference) orelse return StorageError.UnknownTable;
                const query = try std.fmt.allocPrint(
                    arena_allocator,
                    "{s} WHERE {s}=? ORDER BY {s}",
                    .{ child_table.select_from_sql, field.name_quoted, schema_system.quoted_id },
                );
                try lookups.append(arena_allocator, .{
                    .parent_table_index = parent_table.index,
                    .child_table_index = child_table.index,
                    .action = action,
                    .sql = query,
                    .cache_key = std.hash.Wyhash.hash(0, query),
                });
            }
        }

        ctx.referential_lookups = try lookups.toOwnedSlice(arena_allocator);
        return ctx.referential_lookups.?;
    }

    fn captureReferentialChanges(
        ctx: *BatchCtx,
        parent_table: *const schema_types.Table,
        parent_id: DocId,
    ) !std.ArrayList(ReferentialChange) {
        const self = ctx.self;
        const lookups = try referentialLookups(ctx);
        var changes = std.ArrayList(ReferentialChange).empty;
        errdefer deinitReferentialChanges(self.allocator, &changes);

        var affected_index = std.AutoHashMap(ReferentialKey, usize).init(self.allocator);
        defer affected_index.deinit();
        var cascade_seen = std.AutoHashMap(ReferentialKey, void).init(self.allocator);
        defer cascade_seen.deinit();
        var queue = std.ArrayList(ReferentialKey).empty;
        defer queue.deinit(self.allocator);

        const root = ReferentialKey{ .table_index = parent_table.index, .id = parent_id };
        try affected_index.put(root, std.math.maxInt(usize));
        try cascade_seen.put(root, {});
        try queue.append(self.allocator, root);

        var queue_index: usize = 0;
        while (queue_index < queue.items.len) : (queue_index += 1) {
            const parent = queue.items[queue_index];
            try scanLookupRows(self, lookups, parent, &changes, &affected_index, &cascade_seen, &queue);
        }

        return changes;
    }

    fn scanLookupRows(
        self: *WriteWorker,
        lookups: []const ReferentialLookup,
        parent: ReferentialKey,
        changes: *std.ArrayList(ReferentialChange),
        affected_index: *std.AutoHashMap(ReferentialKey, usize),
        cascade_seen: *std.AutoHashMap(ReferentialKey, void),
        queue: *std.ArrayList(ReferentialKey),
    ) !void {
        const parent_metadata = self.schema.tableByIndex(parent.table_index) orelse return StorageError.UnknownTable;

        for (lookups) |lookup| {
            if (lookup.parent_table_index != parent_metadata.index) continue;
            const child_table = self.schema.tableByIndex(lookup.child_table_index) orelse return StorageError.UnknownTable;
            const action = lookup.action;

            var mstmt = try self.stmt_cache.acquire(self.allocator, &self.conn, lookup.cache_key, lookup.sql);
            defer mstmt.release();
            const stmt = mstmt.stmt;
            const parent_id_bytes = typed_doc_id.toBytes(parent.id);
            if (sql.bindBlobTransient(stmt, 1, &parent_id_bytes) != sqlite.c.SQLITE_OK) {
                return errors.classifyStepError(&self.conn);
            }

            try collectLookupRows(self, stmt, child_table, action, changes, affected_index, cascade_seen, queue);
        }
    }

    fn collectLookupRows(
        self: *WriteWorker,
        stmt: *sqlite.c.sqlite3_stmt,
        child_table: *const schema_types.Table,
        action: ReferentialAction,
        changes: *std.ArrayList(ReferentialChange),
        affected_index: *std.AutoHashMap(ReferentialKey, usize),
        cascade_seen: *std.AutoHashMap(ReferentialKey, void),
        queue: *std.ArrayList(ReferentialKey),
    ) !void {
        while (try sql.fetchRecord(self.allocator, &self.conn, stmt, child_table)) |record| {
            var keep_record = false;
            defer if (!keep_record) record.deinit(self.allocator);
            const identity = try recordIdentity(record);
            const key = ReferentialKey{ .table_index = child_table.index, .id = identity.id };

            if (affected_index.get(key)) |change_index| {
                if (change_index != std.math.maxInt(usize) and action == .delete) {
                    changes.items[change_index].action = .delete;
                }
            } else {
                try changes.append(self.allocator, .{
                    .table_index = child_table.index,
                    .namespace_id = identity.namespace_id,
                    .id = identity.id,
                    .action = action,
                    .old_record = record,
                });
                keep_record = true;
                try affected_index.put(key, changes.items.len - 1);
            }

            try enqueueCascade(self.allocator, cascade_seen, queue, action, key);
        }
    }

    fn enqueueCascade(
        allocator: Allocator,
        cascade_seen: *std.AutoHashMap(ReferentialKey, void),
        queue: *std.ArrayList(ReferentialKey),
        action: ReferentialAction,
        key: ReferentialKey,
    ) !void {
        if (action == .delete and !cascade_seen.contains(key)) {
            try cascade_seen.put(key, {});
            try queue.append(allocator, key);
        }
    }

    fn applyReferentialChanges(
        self: *WriteWorker,
        ctx: *BatchCtx,
        changes: *std.ArrayList(ReferentialChange),
    ) !void {
        for (changes.items) |*change| {
            const table_metadata = self.schema.tableByIndex(change.table_index) orelse return StorageError.UnknownTable;
            const new_record = try self.getDocumentHelper(change.table_index, change.namespace_id, change.id);
            switch (change.action) {
                .delete => if (new_record) |record| {
                    record.deinit(self.allocator);
                    return error.ForeignKeyReconciliationFailed;
                },
                .set_null => if (new_record == null) return error.ForeignKeyReconciliationFailed,
            }

            const old_record = change.old_record;
            change.old_record = null;
            _ = try applyWriteResult(
                self,
                ctx,
                table_metadata,
                change.namespace_id,
                change.id,
                false,
                change.action == .delete,
                old_record,
                new_record,
            );
        }
    }

    /// Unified delete handler shared by both write paths. See executeUpsertEntry.
    fn executeDeleteEntry(
        ctx: *BatchCtx,
        entry: anytype,
        namespace_id: i64,
        table_metadata: *const schema_types.Table,
    ) !?anyerror {
        const self = ctx.self;

        // A missing parent finds no children: reference fields are indexed.
        const traverse_references = table_metadata.has_incoming_cascade_or_set_null;
        var referential_changes = if (traverse_references)
            try captureReferentialChanges(ctx, table_metadata, entry.id)
        else
            std.ArrayList(ReferentialChange).empty;
        defer if (traverse_references) deinitReferentialChanges(self.allocator, &referential_changes);

        // executeDelete returns the old row via RETURNING (or null if nothing
        // matched), so no pre-fetch is needed here.
        const maybe_old_record = executeDelete(self, entry, namespace_id, table_metadata) catch |err| {
            return mapAndLogError("deleteEntry", err, table_metadata.name, self.allocator, null);
        };

        if (maybe_old_record == null and
            (entry.guard_predicate != null or entry.precondition_predicate != null))
        {
            const guard_ptr: ?*const query_ast.FilterPredicate = if (entry.guard_predicate) |*p| p else null;
            const precondition_ptr: ?*const query_ast.FilterPredicate = if (entry.precondition_predicate) |*p| p else null;
            return try self.classifyRejectedWrite(entry.table_index, namespace_id, entry.id, guard_ptr, precondition_ptr, false);
        }

        const deleted = maybe_old_record != null;
        const applied = try applyWriteResult(self, ctx, table_metadata, namespace_id, entry.id, entry.guard_predicate != null, true, maybe_old_record, null);
        if (deleted and traverse_references) try applyReferentialChanges(self, ctx, &referential_changes);
        if (!applied) return @as(?anyerror, error.PermissionDenied);
        return null;
    }

    pub fn flushBatch(
        self: *WriteWorker,
        batch: *std.ArrayList(WriteOp),
        last_batch_time: *i64,
    ) void {
        _ = self.batch_arena.reset(.{ .retain_with_limit = MemoryStrategy.arena_retain_limit });
        const batch_len = batch.items.len;
        std.log.debug("flushBatch: flushing {} ops", .{batch_len});

        var rejected = std.ArrayList(Rejection).empty;

        const tracked = for (batch.items) |op| {
            if (op.ack() != null) break true;
        } else false;
        const fence = self.createFence(tracked);
        var tx_started = false;
        const result = runTransaction(self, batch.items, &tx_started, &rejected, false, self.orderedFence(fence));
        const batch_err: ?anyerror = if (result) |_| null else |err| errors.classifyError(err);
        if (batch_err) |err| std.log.debug("Failed to execute batch, transaction rolled back: {}", .{err});
        for (batch.items, 0..) |op, op_idx| {
            if (fence) |f| if (op.ack()) |ack| {
                f.add(ack, batch_err orelse rejectionFor(rejected.items, op_idx), null);
            };
            op.deinit(self.allocator);
        }
        if (fence) |f| f.release();
        batch.clearRetainingCapacity();
        rejected.deinit(self.allocator);
        last_batch_time.* = std.Io.Clock.real.now(self.io).toMilliseconds();
        // Signal completion only after all cleanup above finished.
        self.endOp(batch_len);
    }

    fn writeThreadLoop(self: *WriteWorker) void {
        writeThreadLoopImpl(self) catch |err| {
            std.log.err("writeThreadLoop fatal error: {}", .{err});
            {
                self.thread.lockWork();
                self.is_healthy.store(false, .release);
                self.thread.unlockWork();
            }

            while (self.queue.pop()) |op| {
                switch (op) {
                    .checkpoint => |cop| cop.latch.reject(StorageError.EngineUnhealthy),
                    else => {},
                }
                if (op.ack()) |ack| self.reportOutcome(ack, StorageError.EngineUnhealthy);
                op.deinit(self.allocator);
                self.flush_wg.done(1);
            }

            self.notifyChanges();
        };
    }

    fn waitForWriteSignal(self: *WriteWorker, timeout_ns: ?u64) void {
        self.thread.lockWork();
        defer self.thread.unlockWork();

        if (self.thread.isRequested() or self.queue.hasItems()) {
            return;
        }

        _ = if (timeout_ns) |ns|
            self.thread.waitForWorkTimed(ns)
        else blk: {
            self.thread.waitForWork();
            break :blk @TypeOf(self.thread).WaitResult.signaled;
        };
    }

    fn writeThreadLoopImpl(self: *WriteWorker) !void {
        const batch_size = if (self.performance_config.batch_writes)
            self.performance_config.batch_size
        else
            1;
        const batch_timeout_ms: i64 = if (self.performance_config.batch_writes)
            @intCast(self.performance_config.batch_timeout)
        else
            0;

        var batch = std.ArrayList(WriteOp).empty;
        try batch.ensureTotalCapacity(self.allocator, batch_size);
        defer {
            for (batch.items) |op| {
                op.deinit(self.allocator);
            }
            batch.deinit(self.allocator);
        }

        var resolves = std.ArrayList(WriteOp).empty;
        try resolves.ensureTotalCapacity(self.allocator, batch_size);
        defer {
            for (resolves.items) |op| {
                op.deinit(self.allocator);
            }
            resolves.deinit(self.allocator);
        }

        var last_batch_time = std.Io.Clock.real.now(self.io).toMilliseconds();

        while (!self.thread.isRequested()) {
            // Collect operations for both batches.
            while (batch.items.len < batch_size and resolves.items.len < batch_size) {
                if (self.queue.pop()) |op| {
                    if (tryEnqueueOp(self, op, &batch, &resolves, &last_batch_time) == .skipped) continue;
                } else {
                    break;
                }
            }

            const now = std.Io.Clock.real.now(self.io).toMilliseconds();
            const time_since_last = now - last_batch_time;

            const batch_ready = batch.items.len >= batch_size or
                (batch.items.len > 0 and time_since_last >= batch_timeout_ms);
            // Resolutions commit together; flush them as soon as the queue
            // drains instead of making a lone connect wait out the batch timeout.
            const resolves_ready = resolves.items.len > 0 and
                (resolves.items.len >= batch_size or !self.queue.hasItems() or batch_ready);

            if (resolves_ready) {
                flushResolutions(self, &resolves);
            }

            if (batch_ready) {
                flushBatch(self, &batch, &last_batch_time);
            } else if (resolves.items.len == 0) {
                const timeout_ns: ?u64 = if (batch.items.len > 0)
                    @as(u64, @intCast(batch_timeout_ms - time_since_last)) * std.time.ns_per_ms
                else
                    null;
                waitForWriteSignal(self, timeout_ns);
            }
        }

        // Drain
        while (self.queue.pop()) |op| {
            _ = tryEnqueueOp(self, op, &batch, &resolves, &last_batch_time);
        }

        if (resolves.items.len > 0) {
            flushResolutions(self, &resolves);
        }
        if (batch.items.len > 0) {
            flushBatch(self, &batch, &last_batch_time);
        }
    }

    const EnqueueResult = enum { appended, immediate, skipped };

    fn tryEnqueueOp(
        self: *WriteWorker,
        op: WriteOp,
        batch: *std.ArrayList(WriteOp),
        resolves: *std.ArrayList(WriteOp),
        last_batch_time: *i64,
    ) EnqueueResult {
        return switch (op) {
            // Flush the older op kind so writes and resolutions execute in
            // enqueue order. Consecutive resolutions still share one batch.
            .upsert, .update, .delete => blk: {
                if (resolves.items.len > 0) flushResolutions(self, resolves);
                batch.append(self.allocator, op) catch |err| {
                    std.log.err("Failed to append to batch: {}", .{err});
                    if (op.ack()) |ack| self.reportOutcome(ack, errors.classifyError(err));
                    op.deinit(self.allocator);
                    self.flush_wg.done(1);
                    break :blk .skipped;
                };
                break :blk .appended;
            },
            .resolve_session => blk: {
                if (batch.items.len > 0) flushBatch(self, batch, last_batch_time);
                resolves.append(self.allocator, op) catch |err| {
                    std.log.err("Failed to append session resolution to batch: {}", .{err});
                    op.deinit(self.allocator);
                    self.flush_wg.done(1);
                    break :blk .skipped;
                };
                break :blk .appended;
            },
            .batch, .checkpoint => blk: {
                if (resolves.items.len > 0) flushResolutions(self, resolves);
                self.executeImmediateOp(op, batch, last_batch_time);
                break :blk .immediate;
            },
        };
    }

    const ReferentialAction = enum { delete, set_null };
    const ReferentialKey = struct { table_index: usize, id: DocId };
    const ReferentialChange = struct {
        table_index: usize,
        namespace_id: i64,
        id: DocId,
        action: ReferentialAction,
        old_record: ?Record,
    };
    const ReferentialLookup = struct {
        parent_table_index: usize,
        child_table_index: usize,
        action: ReferentialAction,
        sql: []const u8,
        cache_key: u64,
    };

    const EntryTarget = struct {
        table: *const schema_types.Table,
        namespace_id: i64,
    };

    const BatchCtx = struct {
        self: *WriteWorker,
        pending_changes: *std.ArrayList(OwnedRecordChange),
        pending_change_index: *std.AutoHashMapUnmanaged(write_queue.OpTarget, usize),
        referential_lookups: ?[]const ReferentialLookup = null,
    };

    fn bindValueSlice(
        self: *WriteWorker,
        stmt: *sqlite.c.sqlite3_stmt,
        bind_idx: *c_int,
        values: []const typed.Value,
    ) !void {
        for (values) |val| {
            try sql.bindValue(val, &self.conn, stmt, bind_idx.*, &self.json_buf);
            bind_idx.* += 1;
        }
    }

    pub fn executeBatchOp(
        self: *WriteWorker,
        bop: @FieldType(WriteOp, "batch"),
        last_batch_time: *i64,
    ) void {
        _ = self.batch_arena.reset(.{ .retain_with_limit = MemoryStrategy.arena_retain_limit });
        const entries = bop.entries;
        var tx_started = false;
        var final_err: ?anyerror = null;
        var rejected = std.ArrayList(Rejection).empty;
        const fence = self.createFence(bop.ack != null);
        defer {
            if (tx_started) {
                execTransactionControl(&self.conn, "ROLLBACK") catch |rollback_err| {
                    errors.logDatabaseError("executeBatchOp ROLLBACK", errors.classifyError(rollback_err), "");
                };
            }

            // Free op-owned memory before signaling so the caller cannot
            // resume while these heap allocations are still live.
            for (entries) |entry| entry.deinit(self.allocator);
            self.allocator.free(entries);

            if (fence) |f| {
                const failed_batch_index: ?usize = if (rejected.items.len > 0) rejected.items[0].index else null;
                f.add(bop.ack.?, final_err, if (final_err != null) failed_batch_index else null);
                f.release();
            }

            rejected.deinit(self.allocator);
            last_batch_time.* = std.Io.Clock.real.now(self.io).toMilliseconds();
            self.flush_wg.done(1);
        }

        // Execute all entries in a single transaction
        // The deferred block reports final_err to the client.
        self.runTransaction(entries, &tx_started, &rejected, true, self.orderedFence(fence)) catch |err| { // zwanzig-disable-line: swallowed-error
            final_err = err;
        };
    }

    fn commitBatchAndApply(
        self: *WriteWorker,
        tx_started: *bool,
        pending_changes: *std.ArrayList(OwnedRecordChange),
        fence: ?*OutcomeFence,
    ) !void {
        try execTransactionControlChecked(&self.conn, "COMMIT", "executeBatchOp COMMIT");
        tx_started.* = false;
        flushPendingChanges(self, pending_changes, fence);
    }

    const ResolutionResult = struct {
        conn_id: u64,
        loop_id: u8,
        msg_id: u64,
        scope_seq: u64,
        namespace_id: i64,
        user_doc_id: DocId,
        err: ?anyerror,
        /// True when authorization failed; the pending scope clears on
        /// the connection.
        auth_failed: bool = false,
        is_presence: bool,
    };

    /// Ids resolved inside one transaction. Published to the shared caches
    /// only after COMMIT so a rollback cannot expose uncommitted rows.
    const LocalCaches = struct {
        namespaces: std.AutoHashMapUnmanaged(u64, i64) = .empty,
        identities: std.AutoHashMapUnmanaged(u64, DocId) = .empty,

        fn deinit(self: *LocalCaches, allocator: Allocator) void {
            self.namespaces.deinit(allocator);
            self.identities.deinit(allocator);
        }
    };

    fn resolveNamespaceIdInTx(
        self: *WriteWorker,
        sop: anytype,
        local: *LocalCaches,
        out_namespace_id: *i64,
    ) ?anyerror {
        const arena_alloc = self.batch_arena.allocator();
        const ns_key = storage_cache.namespaceCacheKey(sop.namespace);
        const ns_id = self.namespace_cache.get(ns_key) orelse local.namespaces.get(ns_key) orelse blk: {
            const ns_stmt = self.resolve_namespace_stmt orelse return error.StatementNotPrepared;
            const resolved = sql.resolveNamespaceId(&self.conn, ns_stmt, sop.namespace) catch |err| {
                return errors.classifyError(err);
            };
            local.namespaces.put(arena_alloc, ns_key, resolved) catch |err| {
                std.log.warn("Failed to buffer namespace cache update during session resolution: {}", .{err});
            };
            break :blk resolved;
        };
        out_namespace_id.* = ns_id;
        return null;
    }

    fn resolveSessionInTx(
        self: *WriteWorker,
        sop: anytype,
        users_table: *const schema_types.Table,
        local: *LocalCaches,
        out_namespace_id: *i64,
        out_user_doc_id: *DocId,
    ) ?anyerror {
        const ns_err = self.resolveNamespaceIdInTx(sop, local, out_namespace_id);
        if (ns_err) |err| return err;

        const arena_alloc = self.batch_arena.allocator();
        const ns_id = out_namespace_id.*;
        const identity_namespace_id = if (users_table.namespaced) ns_id else schema_system.global_namespace_id;
        const id_key = storage_cache.identityCacheKey(identity_namespace_id, sop.external_user_id);
        out_user_doc_id.* = self.identity_cache.get(id_key) orelse local.identities.get(id_key) orelse blk: {
            const user_stmt = self.resolve_user_stmt orelse return error.StatementNotPrepared;
            const created_at = self.claimCreatedAt(users_table.index, sop.timestamp) catch |err| return errors.classifyError(err);
            const resolved = sql.resolveUserId(
                self.io,
                &self.conn,
                user_stmt,
                identity_namespace_id,
                sop.external_user_id,
                created_at,
            ) catch |err| {
                return errors.classifyError(err);
            };
            local.identities.put(arena_alloc, id_key, resolved) catch |err| {
                std.log.warn("Failed to buffer identity cache update during session resolution: {}", .{err});
            };
            break :blk resolved;
        };
        return null;
    }

    const min_bulk_resolution = 16;

    /// Resolves a whole batch of sessions with one upsert and one select per
    /// chunk instead of one RETURNING statement per client. The individual
    /// path remains the fallback when anything fails.
    fn resolveSessionsBulkInTx(
        self: *WriteWorker,
        resolves: *const std.ArrayList(WriteOp),
        users_table: *const schema_types.Table,
        local: *LocalCaches,
        results: *std.ArrayList(ResolutionResult),
    ) ?anyerror {
        const BulkUser = struct {
            external_id: []const u8,
            timestamp: i64,
        };
        const BulkGroup = struct {
            identity_namespace_id: i64,
            users: std.ArrayList(BulkUser) = .empty,
            seen: std.StringHashMapUnmanaged(void) = .empty,
            resolved: std.StringHashMapUnmanaged(DocId) = .empty,
        };

        const arena_alloc = self.batch_arena.allocator();
        const count = resolves.items.len;
        self.bulk_resolution_batches += 1;
        const op_namespace_ids = arena_alloc.alloc(i64, count) catch |err| return errors.classifyError(err);
        const op_groups = arena_alloc.alloc(*BulkGroup, count) catch |err| return errors.classifyError(err);
        var groups = std.AutoHashMapUnmanaged(i64, *BulkGroup).empty;

        for (resolves.items, 0..) |op, i| {
            const sop = op.resolve_session;
            var namespace_id: i64 = 0;
            if (self.resolveNamespaceIdInTx(sop, local, &namespace_id)) |err| return err;
            op_namespace_ids[i] = namespace_id;

            const identity_namespace_id = if (users_table.namespaced) namespace_id else schema_system.global_namespace_id;
            const gop = groups.getOrPut(arena_alloc, identity_namespace_id) catch |err| return errors.classifyError(err);
            if (!gop.found_existing) {
                const group = arena_alloc.create(BulkGroup) catch |err| return errors.classifyError(err);
                group.* = .{ .identity_namespace_id = identity_namespace_id };
                gop.value_ptr.* = group;
            }
            const group = gop.value_ptr.*;
            op_groups[i] = group;

            if (group.seen.contains(sop.external_user_id)) continue;

            const cache_key = storage_cache.identityCacheKey(identity_namespace_id, sop.external_user_id);
            if (self.identity_cache.get(cache_key)) |cached_id| {
                group.seen.put(arena_alloc, sop.external_user_id, {}) catch |err| return errors.classifyError(err);
                group.resolved.put(arena_alloc, sop.external_user_id, cached_id) catch |err| return errors.classifyError(err);
                continue;
            }

            group.seen.put(arena_alloc, sop.external_user_id, {}) catch |err| return errors.classifyError(err);
            group.users.append(arena_alloc, .{
                .external_id = sop.external_user_id,
                .timestamp = sop.timestamp,
            }) catch |err| return errors.classifyError(err);
        }

        var group_it = groups.valueIterator();
        while (group_it.next()) |group_ptr| {
            const group = group_ptr.*;
            var start: usize = 0;
            while (start < group.users.items.len) {
                const end = @min(start + sql.max_bulk_user_resolution, group.users.items.len);
                const chunk = group.users.items[start..end];

                const insert_sql = sql.buildResolveUsersBulkSql(arena_alloc, users_table, chunk.len) catch |err| return errors.classifyError(err);
                {
                    var insert_stmt = self.stmt_cache.acquire(self.allocator, &self.conn, std.hash.Wyhash.hash(0, insert_sql), insert_sql) catch |err| return errors.classifyError(err);
                    defer insert_stmt.release();
                    const stmt = insert_stmt.stmt;

                    var bind_idx: c_int = 1;
                    for (chunk) |user| {
                        const id = typed_doc_id.generateUuidV7(self.io) catch |err| return errors.classifyError(err);
                        const id_bytes = typed_doc_id.toBytes(id);
                        if (sql.bindBlobTransient(stmt, bind_idx, &id_bytes) != sqlite.c.SQLITE_OK) return errors.classifyStepError(&self.conn);
                        bind_idx += 1;
                        if (sqlite.c.sqlite3_bind_int64(stmt, bind_idx, group.identity_namespace_id) != sqlite.c.SQLITE_OK) return errors.classifyStepError(&self.conn);
                        bind_idx += 1;
                        if (sql.bindBlobTransient(stmt, bind_idx, &id_bytes) != sqlite.c.SQLITE_OK) return errors.classifyStepError(&self.conn);
                        bind_idx += 1;
                        if (sql.bindTextTransient(stmt, bind_idx, user.external_id) != sqlite.c.SQLITE_OK) return errors.classifyStepError(&self.conn);
                        bind_idx += 1;
                        const created_at = self.claimCreatedAt(users_table.index, user.timestamp) catch |err| return errors.classifyError(err);
                        if (sqlite.c.sqlite3_bind_int64(stmt, bind_idx, created_at) != sqlite.c.SQLITE_OK) return errors.classifyStepError(&self.conn);
                        bind_idx += 1;
                        if (sqlite.c.sqlite3_bind_int64(stmt, bind_idx, created_at) != sqlite.c.SQLITE_OK) return errors.classifyStepError(&self.conn);
                        bind_idx += 1;
                    }

                    const rc = sqlite.c.sqlite3_step(stmt);
                    if (rc != sqlite.c.SQLITE_DONE) return errors.classifyStepError(&self.conn);
                }

                const select_sql = sql.buildSelectUsersByExternalIdsSql(arena_alloc, users_table, chunk.len) catch |err| return errors.classifyError(err);
                {
                    var select_stmt = self.stmt_cache.acquire(self.allocator, &self.conn, std.hash.Wyhash.hash(0, select_sql), select_sql) catch |err| return errors.classifyError(err);
                    defer select_stmt.release();
                    const stmt = select_stmt.stmt;

                    var bind_idx: c_int = 1;
                    if (sqlite.c.sqlite3_bind_int64(stmt, bind_idx, group.identity_namespace_id) != sqlite.c.SQLITE_OK) return errors.classifyStepError(&self.conn);
                    bind_idx += 1;
                    for (chunk) |user| {
                        if (sql.bindTextTransient(stmt, bind_idx, user.external_id) != sqlite.c.SQLITE_OK) return errors.classifyStepError(&self.conn);
                        bind_idx += 1;
                    }

                    while (true) {
                        const rc = sqlite.c.sqlite3_step(stmt);
                        if (rc == sqlite.c.SQLITE_DONE) break;
                        if (rc != sqlite.c.SQLITE_ROW) return errors.classifyStepError(&self.conn);

                        const ext_ptr = sqlite.c.sqlite3_column_text(stmt, 0);
                        const ext_len: usize = @intCast(sqlite.c.sqlite3_column_bytes(stmt, 0));
                        const ext = if (ext_ptr) |ptr| @as([*]const u8, @ptrCast(ptr))[0..ext_len] else &[_]u8{};

                        var matched: ?[]const u8 = null;
                        for (chunk) |user| {
                            if (std.mem.eql(u8, user.external_id, ext)) {
                                matched = user.external_id;
                                break;
                            }
                        }
                        const key = matched orelse return error.InvalidOperation;

                        const id_ptr = sqlite.c.sqlite3_column_blob(stmt, 1);
                        const id_len: usize = @intCast(sqlite.c.sqlite3_column_bytes(stmt, 1));
                        const id_bytes = if (id_ptr) |ptr| @as([*]const u8, @ptrCast(ptr))[0..id_len] else &[_]u8{};
                        const id = typed_doc_id.fromBytes(id_bytes) catch return error.TypeMismatch;
                        group.resolved.put(arena_alloc, key, id) catch |err| return errors.classifyError(err);
                    }
                }

                for (chunk) |user| {
                    const id = group.resolved.get(user.external_id) orelse return error.InvalidOperation;
                    const cache_key = storage_cache.identityCacheKey(group.identity_namespace_id, user.external_id);
                    local.identities.put(arena_alloc, cache_key, id) catch |err| {
                        std.log.warn("Failed to buffer identity cache update during session resolution: {}", .{err});
                    };
                }

                start = end;
            }
        }

        for (resolves.items, 0..) |op, i| {
            const sop = op.resolve_session;
            const user_doc_id = op_groups[i].resolved.get(sop.external_user_id) orelse return error.InvalidOperation;
            results.appendAssumeCapacity(.{
                .conn_id = sop.conn_id,
                .loop_id = sop.loop_id,
                .msg_id = sop.msg_id,
                .scope_seq = sop.scope_seq,
                .namespace_id = op_namespace_ids[i],
                .user_doc_id = user_doc_id,
                .err = null,
                .is_presence = sop.is_presence,
            });
        }
        return null;
    }

    fn publishLocalCaches(self: *WriteWorker, local: *const LocalCaches) void {
        var ns_it = local.namespaces.iterator();
        while (ns_it.next()) |entry| {
            self.namespace_cache.put(self.allocator, entry.key_ptr.*, entry.value_ptr.*) catch |err| {
                std.log.warn("Failed to update namespace cache during session resolution: {}", .{err});
            };
        }
        var id_it = local.identities.iterator();
        while (id_it.next()) |entry| {
            self.identity_cache.put(self.allocator, entry.key_ptr.*, entry.value_ptr.*) catch |err| {
                std.log.warn("Failed to update identity cache during session resolution: {}", .{err});
            };
        }
    }

    /// Resolves and dispatches one session outside a batch. The caller owns
    /// `op`; this is the per-op fallback when a resolution batch rolls back.
    fn executeResolveSessionOp(self: *WriteWorker, sop: anytype) void {
        var namespace_id: i64 = 0;
        var user_doc_id = typed_doc_id.zero;
        var local = LocalCaches{};
        defer local.deinit(self.batch_arena.allocator());

        const users_table = self.schema.table("users") orelse {
            self.dispatchResolution(sop, namespace_id, user_doc_id, error.UnknownTable, false);
            return;
        };

        // Connections that no longer exist are refused before resolution.
        if (self.session_resolver) |sr| {
            if (!sr.hasConnection(sop.conn_id)) {
                self.dispatchResolution(sop, namespace_id, user_doc_id, error.NamespaceUnauthorized, true);
                return;
            }
        }

        // Resolve and authorize inside one transaction. A denial rolls
        // back the namespace/user inserts; local caches publish only
        // after a successful COMMIT.
        var tx_started = false;
        var final_err: ?anyerror = null;
        var auth_failed = false;
        execTransactionControlChecked(&self.conn, "BEGIN TRANSACTION", "executeResolveSessionOp BEGIN") catch |err| {
            final_err = err;
        };
        if (final_err == null) {
            tx_started = true;
            final_err = self.resolveSessionInTx(sop, users_table, &local, &namespace_id, &user_doc_id);
        }
        if (final_err == null) {
            if (self.session_resolver) |sr| {
                sr.authorizeResolved(self.batch_arena.allocator(), sop.conn_id, sop.namespace, user_doc_id, sop.external_user_id, sop.is_presence) catch |err| {
                    final_err = err;
                    auth_failed = true;
                };
            }
        }
        if (final_err == null) {
            execTransactionControlChecked(&self.conn, "COMMIT", "executeResolveSessionOp COMMIT") catch |err| {
                final_err = err;
            };
            if (final_err == null) tx_started = false;
        }
        if (final_err != null and tx_started) {
            execTransactionControl(&self.conn, "ROLLBACK") catch |rollback_err| {
                errors.logDatabaseError("executeResolveSessionOp ROLLBACK", errors.classifyError(rollback_err), "");
            };
            tx_started = false;
        }

        if (final_err == null) self.publishLocalCaches(&local);
        self.dispatchResolution(sop, namespace_id, user_doc_id, final_err, auth_failed);
    }

    /// Resolves a batch in one transaction with one savepoint per op.
    /// Per-op failures roll back to their savepoint; allowed ops commit
    /// together. `denied`, when aligned with `resolves`, holds results
    /// for ops whose authorization failed in the batch attempt; those
    /// dispatch as recorded. Caller owns `resolves`; each op is
    /// deinitialized here.
    fn resolveSessionsIndividuallyTx(
        self: *WriteWorker,
        resolves: *std.ArrayList(WriteOp),
        denied: []const ResolutionResult,
    ) void {
        self.individual_resolution_batches += 1;
        const arena_alloc = self.batch_arena.allocator();

        var results = std.ArrayList(ResolutionResult).empty;
        defer results.deinit(self.allocator);
        results.ensureTotalCapacity(self.allocator, resolves.items.len) catch {
            // If the results buffer cannot be allocated, resolve each op
            // in its own transaction.
            for (resolves.items) |op| {
                self.executeResolveSessionOp(op.resolve_session);
                op.deinit(self.allocator);
            }
            self.notifyChanges();
            return;
        };

        const users_table = self.schema.table("users") orelse {
            for (resolves.items) |op| {
                const sop = op.resolve_session;
                self.dispatchResolution(sop, 0, typed_doc_id.zero, error.UnknownTable, false);
            }
            for (resolves.items) |op| op.deinit(self.allocator);
            self.notifyChanges();
            return;
        };

        var aggregate = LocalCaches{};
        defer aggregate.deinit(arena_alloc);

        var tx_started = false;
        var begin_err: ?anyerror = null;
        var abort_err: ?anyerror = null;
        execTransactionControlChecked(&self.conn, "BEGIN TRANSACTION", "resolveSessionsIndividuallyTx BEGIN") catch |err| {
            begin_err = err;
        };

        if (begin_err) |err| {
            for (resolves.items) |op| {
                const sop = op.resolve_session;
                results.appendAssumeCapacity(.{
                    .conn_id = sop.conn_id,
                    .loop_id = sop.loop_id,
                    .msg_id = sop.msg_id,
                    .scope_seq = sop.scope_seq,
                    .namespace_id = 0,
                    .user_doc_id = typed_doc_id.zero,
                    .err = err,
                    .is_presence = sop.is_presence,
                });
            }
        } else {
            tx_started = true;
            for (resolves.items, 0..) |op, i| {
                const sop = op.resolve_session;
                if (denied.len == resolves.items.len and denied[i].auth_failed) {
                    results.appendAssumeCapacity(denied[i]);
                    continue;
                }

                var result = ResolutionResult{
                    .conn_id = sop.conn_id,
                    .loop_id = sop.loop_id,
                    .msg_id = sop.msg_id,
                    .scope_seq = sop.scope_seq,
                    .namespace_id = 0,
                    .user_doc_id = typed_doc_id.zero,
                    .err = null,
                    .is_presence = sop.is_presence,
                };
                var op_local = LocalCaches{};
                defer op_local.deinit(arena_alloc);

                execTransactionControlChecked(&self.conn, "SAVEPOINT resolve_op", "resolveSessionsIndividuallyTx SAVEPOINT") catch |err| {
                    result.err = err;
                    abort_err = err;
                    results.appendAssumeCapacity(result);
                    break;
                };
                result.err = self.resolveSessionInTx(sop, users_table, &op_local, &result.namespace_id, &result.user_doc_id);
                if (result.err == null) {
                    if (self.session_resolver) |sr| {
                        sr.authorizeResolved(arena_alloc, sop.conn_id, sop.namespace, result.user_doc_id, sop.external_user_id, sop.is_presence) catch |err| {
                            result.err = err;
                            result.auth_failed = true;
                        };
                    }
                }
                if (result.err == null) {
                    execTransactionControlChecked(&self.conn, "RELEASE resolve_op", "resolveSessionsIndividuallyTx RELEASE") catch |err| {
                        result.err = err;
                    };
                }
                if (result.err != null) {
                    // Recovery failure means the savepoint (and possibly
                    // the outer transaction) is gone: continuing would let
                    // a later op's RELEASE commit on its own. Abort the
                    // batch; the post-loop handling rolls back if a
                    // transaction is still active and errors every op
                    // whose work did not commit.
                    var recovery_err: ?anyerror = null;
                    execTransactionControl(&self.conn, "ROLLBACK TO resolve_op") catch |rollback_err| {
                        errors.logDatabaseError("resolveSessionsIndividuallyTx ROLLBACK TO", errors.classifyError(rollback_err), "");
                        recovery_err = rollback_err;
                    };
                    if (recovery_err == null) {
                        execTransactionControl(&self.conn, "RELEASE resolve_op") catch |release_err| {
                            errors.logDatabaseError("resolveSessionsIndividuallyTx RELEASE", errors.classifyError(release_err), "");
                            recovery_err = release_err;
                        };
                    }
                    if (recovery_err) |rerr| {
                        abort_err = rerr;
                        results.appendAssumeCapacity(result);
                        break;
                    }
                } else {
                    var ns_it = op_local.namespaces.iterator();
                    while (ns_it.next()) |entry| {
                        aggregate.namespaces.put(arena_alloc, entry.key_ptr.*, entry.value_ptr.*) catch |err| {
                            std.log.warn("Failed to buffer namespace cache update during session resolution: {}", .{err});
                        };
                    }
                    var id_it = op_local.identities.iterator();
                    while (id_it.next()) |entry| {
                        aggregate.identities.put(arena_alloc, entry.key_ptr.*, entry.value_ptr.*) catch |err| {
                            std.log.warn("Failed to buffer identity cache update during session resolution: {}", .{err});
                        };
                    }
                }
                results.appendAssumeCapacity(result);
            }
            if (abort_err) |aerr| {
                if (sqlite.c.sqlite3_get_autocommit(self.conn.db) == 0) {
                    execTransactionControl(&self.conn, "ROLLBACK") catch |rollback_err| {
                        errors.logDatabaseError("resolveSessionsIndividuallyTx ROLLBACK", errors.classifyError(rollback_err), "");
                    };
                    tx_started = false;
                }
                for (results.items) |*result| {
                    if (result.err == null) result.err = aerr;
                }
                while (results.items.len < resolves.items.len) {
                    const idx = results.items.len;
                    if (denied.len == resolves.items.len and denied[idx].auth_failed) {
                        results.appendAssumeCapacity(denied[idx]);
                    } else {
                        const sop = resolves.items[idx].resolve_session;
                        results.appendAssumeCapacity(.{
                            .conn_id = sop.conn_id,
                            .loop_id = sop.loop_id,
                            .msg_id = sop.msg_id,
                            .scope_seq = sop.scope_seq,
                            .namespace_id = 0,
                            .user_doc_id = typed_doc_id.zero,
                            .err = aerr,
                            .is_presence = sop.is_presence,
                        });
                    }
                }
            }
        }

        var commit_err: ?anyerror = null;
        if (begin_err == null and abort_err == null) {
            execTransactionControlChecked(&self.conn, "COMMIT", "resolveSessionsIndividuallyTx COMMIT") catch |err| {
                commit_err = err;
            };
            if (commit_err != null) {
                if (tx_started) {
                    execTransactionControl(&self.conn, "ROLLBACK") catch |rollback_err| {
                        errors.logDatabaseError("resolveSessionsIndividuallyTx ROLLBACK", errors.classifyError(rollback_err), "");
                    };
                }
                for (results.items) |*result| {
                    if (result.err == null) result.err = commit_err;
                }
            } else {
                self.publishLocalCaches(&aggregate);
            }
        }

        for (results.items, resolves.items) |result, op| {
            self.dispatchResolution(op.resolve_session, result.namespace_id, result.user_doc_id, result.err, result.auth_failed);
        }
        for (resolves.items) |op| op.deinit(self.allocator);
        self.notifyChanges();
    }

    /// Commits a group of session resolutions in one transaction. Each
    /// resolution used to commit on its own, so connecting N clients paid N
    /// namespace commits and N user commits.
    fn flushResolutions(self: *WriteWorker, resolves: *std.ArrayList(WriteOp)) void {
        const submitted = resolves.items.len;
        if (submitted == 0) return;
        std.log.debug("flushResolutions: flushing {} ops", .{submitted});
        // Registered first so it runs last: flush waiters must not resume
        // until the deferred cache/result cleanup below has finished.
        defer self.endOp(submitted);

        // Ops for connections that no longer exist are handled before
        // batching and persist no rows.
        if (self.session_resolver) |sr| {
            var i: usize = resolves.items.len;
            while (i > 0) {
                i -= 1;
                if (!sr.hasConnection(resolves.items[i].resolve_session.conn_id)) {
                    const op = resolves.orderedRemove(i);
                    self.executeResolveSessionOp(op.resolve_session);
                    op.deinit(self.allocator);
                }
            }
            if (resolves.items.len == 0) return;
        }
        const count = resolves.items.len;

        const arena_alloc = self.batch_arena.allocator();
        _ = self.batch_arena.reset(.{ .retain_with_limit = MemoryStrategy.arena_retain_limit });

        var local = LocalCaches{};
        defer local.deinit(arena_alloc);

        var results = std.ArrayList(ResolutionResult).empty;
        defer results.deinit(self.allocator);
        results.ensureTotalCapacity(self.allocator, count) catch {
            self.resolveSessionsIndividuallyTx(resolves, &.{});
            resolves.clearRetainingCapacity();
            return;
        };

        const users_table = self.schema.table("users") orelse {
            for (resolves.items) |op| {
                const sop = op.resolve_session;
                self.dispatchResolution(sop, 0, typed_doc_id.zero, error.UnknownTable, false);
            }
            self.finishResolutions(resolves);
            return;
        };

        var tx_started = false;
        var any_auth_failed = false;
        const outcome: ?anyerror = blk: {
            execTransactionControlChecked(&self.conn, "BEGIN TRANSACTION", "flushResolutions BEGIN") catch |err| {
                break :blk err;
            };
            tx_started = true;
            if (count >= min_bulk_resolution) {
                if (self.resolveSessionsBulkInTx(resolves, users_table, &local, &results)) |err| break :blk err;
            } else {
                for (resolves.items) |op| {
                    const sop = op.resolve_session;
                    var namespace_id: i64 = 0;
                    var user_doc_id = typed_doc_id.zero;
                    const resolution_err = self.resolveSessionInTx(sop, users_table, &local, &namespace_id, &user_doc_id);
                    results.appendAssumeCapacity(.{
                        .conn_id = sop.conn_id,
                        .loop_id = sop.loop_id,
                        .msg_id = sop.msg_id,
                        .scope_seq = sop.scope_seq,
                        .namespace_id = namespace_id,
                        .user_doc_id = user_doc_id,
                        .err = resolution_err,
                        .is_presence = sop.is_presence,
                    });
                    if (resolution_err) |err| break :blk err;
                }
            }
            // Authorize every resolved scope before COMMIT, recording
            // per-op outcomes. Any authorization failure rolls the batch
            // back to the savepoint fallback, which redoes only the
            // allowed ops. Without a resolver, scopes commit without
            // authorization.
            if (self.session_resolver) |sr| {
                var first_auth_err: ?anyerror = null;
                for (results.items, 0..) |*result, idx| {
                    const sop = resolves.items[idx].resolve_session;
                    sr.authorizeResolved(arena_alloc, result.conn_id, sop.namespace, result.user_doc_id, sop.external_user_id, result.is_presence) catch |err| {
                        if (first_auth_err == null) first_auth_err = err;
                        result.err = err;
                        result.auth_failed = true;
                        any_auth_failed = true;
                    };
                }
                if (any_auth_failed) break :blk first_auth_err.?;
            }
            execTransactionControlChecked(&self.conn, "COMMIT", "flushResolutions COMMIT") catch |err| {
                break :blk err;
            };
            tx_started = false;
            break :blk null;
        };

        if (outcome != null) {
            if (tx_started) {
                execTransactionControl(&self.conn, "ROLLBACK") catch |rollback_err| {
                    errors.logDatabaseError("flushResolutions ROLLBACK", errors.classifyError(rollback_err), "");
                };
            }
            self.resolveSessionsIndividuallyTx(resolves, if (any_auth_failed) results.items else &.{});
            resolves.clearRetainingCapacity();
            return;
        }

        self.publishLocalCaches(&local);
        // Results are appended in resolves order on both paths.
        for (results.items, resolves.items) |result, op| {
            self.dispatchResolution(op.resolve_session, result.namespace_id, result.user_doc_id, result.err, result.auth_failed);
        }
        self.finishResolutions(resolves);
    }

    fn finishResolutions(self: *WriteWorker, resolves: *std.ArrayList(WriteOp)) void {
        for (resolves.items) |op| op.deinit(self.allocator);
        resolves.clearRetainingCapacity();
        self.notifyChanges();
    }

    fn dispatchResolution(
        self: *WriteWorker,
        sop: anytype,
        namespace_id: i64,
        user_doc_id: typed_doc_id.DocId,
        resolution_err: ?anyerror,
        reset_on_error: bool,
    ) void {
        const sr = self.session_resolver orelse {
            std.log.warn("WriteWorker: session_resolver not set, dropping resolution for conn_id={d}", .{sop.conn_id});
            return;
        };
        const sq = self.send_queue orelse {
            std.log.warn("WriteWorker: send_queue not set, dropping resolution for conn_id={d}", .{sop.conn_id});
            return;
        };
        const outcome = sr.processResolution(
            sop.conn_id,
            sop.msg_id,
            sop.loop_id,
            sop.scope_seq,
            namespace_id,
            user_doc_id,
            resolution_err,
            reset_on_error,
            sop.is_presence,
        ) orelse return;
        sq.push(outcome.loop_id, .{ .conn_id = outcome.conn_id, .data = &.{}, .arena = outcome.arena, .resolution = outcome.apply }) catch |err| {
            std.log.err("WriteWorker: failed to push session resolution to send_queue: {}", .{err});
            outcome.arena.release();
        };
    }

    fn executeImmediateOp(
        self: *WriteWorker,
        op: WriteOp,
        batch: *std.ArrayList(WriteOp),
        last_batch_time: *i64,
    ) void {
        if (batch.items.len > 0) {
            flushBatch(self, batch, last_batch_time);
        }

        switch (op) {
            .batch => |bop| {
                executeBatchOp(self, bop, last_batch_time);
            },
            .resolve_session => |sop| {
                self.executeResolveSessionOp(sop);
                op.deinit(self.allocator);
                self.notifyChanges();
                self.flush_wg.done(1);
            },
            .checkpoint => |cop| {
                const ckpt_result = connection.internalExecuteCheckpoint(self.io, &self.conn, self.allocator, self.db_path, self.in_memory, cop.mode);
                op.deinit(self.allocator);
                if (ckpt_result) |stats| {
                    cop.latch.resolve(stats);
                } else |err| {
                    cop.latch.reject(errors.classifyError(err));
                }
                self.flush_wg.done(1);
            },
            .upsert, .update, .delete => unreachable,
        }
    }

    fn executeUpsert(
        self: *WriteWorker,
        op: anytype,
        namespace_id: i64,
        owner_id: DocId,
        table_metadata: *const schema_types.Table,
    ) !?Record {
        const arena_alloc = self.batch_arena.allocator();
        try self.checkReferenceNamespaces(table_metadata, namespace_id, op.id, op.columns);

        const guard_ptr: ?*const query_ast.FilterPredicate = if (op.guard_predicate) |*p| p else null;
        const rendered_guard = try filter_sql.renderAndClause(arena_alloc, table_metadata, guard_ptr);
        const guard_sql = if (rendered_guard) |*rg| rg.sql else null;
        const sql_str = try sql.buildUpsertDocumentSql(arena_alloc, table_metadata, op.columns, guard_sql);

        var mstmt = try self.stmt_cache.acquire(self.allocator, &self.conn, std.hash.Wyhash.hash(0, sql_str), sql_str);
        defer mstmt.release();
        const stmt = mstmt.stmt;

        var bind_idx: c_int = 1;
        try sql.bindDocIdNamespace(stmt, &self.conn, bind_idx, op.id, namespace_id);
        bind_idx += 2;
        const owner_id_bytes = typed_doc_id.toBytes(owner_id);
        if (sql.bindBlobTransient(stmt, bind_idx, &owner_id_bytes) != sqlite.c.SQLITE_OK) return errors.classifyStepError(&self.conn);
        bind_idx += 1;
        if (table_metadata.is_users_table) {
            var external_id_buf: [32]u8 = undefined;
            const external_id = typed_doc_id.hexSlice(op.id, &external_id_buf);
            if (sql.bindTextTransient(stmt, bind_idx, external_id) != sqlite.c.SQLITE_OK) return errors.classifyStepError(&self.conn);
            bind_idx += 1;
        }

        for (op.columns) |col| {
            try sql.bindValue(col.value, &self.conn, stmt, bind_idx, &self.json_buf);
            bind_idx += 1;
        }

        const created_at = try self.claimCreatedAt(op.table_index, op.timestamp);
        try self.bindInt(stmt, &bind_idx, created_at);
        try self.bindInt(stmt, &bind_idx, created_at);

        if (rendered_guard) |rg| {
            try self.bindValueSlice(stmt, &bind_idx, rg.values);
        }

        return try sql.fetchRecord(self.allocator, &self.conn, stmt, table_metadata);
    }

    fn executeUpdate(
        self: *WriteWorker,
        op: anytype,
        namespace_id: i64,
        table_metadata: *const schema_types.Table,
    ) !?Record {
        const arena_alloc = self.batch_arena.allocator();

        const guard_ptr: ?*const query_ast.FilterPredicate = if (op.guard_predicate) |*p| p else null;
        const rendered_guard = try filter_sql.renderAndClause(arena_alloc, table_metadata, guard_ptr);
        const guard_sql = if (rendered_guard) |*rg| rg.sql else null;

        const precondition_ptr: ?*const query_ast.FilterPredicate = if (op.precondition_predicate) |*p| p else null;
        const rendered_precondition = try filter_sql.renderAndClause(arena_alloc, table_metadata, precondition_ptr);
        const precondition_sql = if (rendered_precondition) |*rp| rp.sql else null;

        const sql_str = try sql.buildUpdateDocumentSql(arena_alloc, table_metadata, op.columns, op.increments, guard_sql, precondition_sql);

        var mstmt = try self.stmt_cache.acquire(self.allocator, &self.conn, std.hash.Wyhash.hash(0, sql_str), sql_str);
        defer mstmt.release();
        const stmt = mstmt.stmt;

        var bind_idx: c_int = 1;
        for (op.columns) |col| {
            try sql.bindValue(col.value, &self.conn, stmt, bind_idx, &self.json_buf);
            bind_idx += 1;
        }
        for (op.increments) |inc| {
            try self.bindInt(stmt, &bind_idx, inc.delta);
        }

        if (op.timestamp < 0 or op.timestamp > schema_system.max_safe_timestamp_us) return StorageError.InvalidOperation;
        try self.bindInt(stmt, &bind_idx, op.timestamp);

        try sql.bindDocIdNamespace(stmt, &self.conn, bind_idx, op.id, namespace_id);
        bind_idx += 2;

        if (rendered_guard) |rg| {
            try self.bindValueSlice(stmt, &bind_idx, rg.values);
        }
        if (rendered_precondition) |rp| {
            try self.bindValueSlice(stmt, &bind_idx, rp.values);
        }

        // Increment guards: typeof operand, then the range operand, min, max.
        for (op.increments) |inc| {
            if (inc.field_index >= table_metadata.fields.len) return StorageError.UnknownField;
            try self.bindInt(stmt, &bind_idx, inc.delta);

            const constraints = table_metadata.fields[inc.field_index].constraints orelse continue;
            try self.bindInt(stmt, &bind_idx, inc.delta);
            if (constraints.minimum) |bound| try self.bindBound(stmt, &bind_idx, bound);
            if (constraints.maximum) |bound| try self.bindBound(stmt, &bind_idx, bound);
        }

        return try sql.fetchRecord(self.allocator, &self.conn, stmt, table_metadata);
    }

    fn bindInt(
        self: *WriteWorker,
        stmt: *sqlite.c.sqlite3_stmt,
        bind_idx: *c_int,
        value: i64,
    ) !void {
        if (sqlite.c.sqlite3_bind_int64(stmt, bind_idx.*, value) != sqlite.c.SQLITE_OK) return errors.classifyStepError(&self.conn);
        bind_idx.* += 1;
    }

    fn bindBound(
        self: *WriteWorker,
        stmt: *sqlite.c.sqlite3_stmt,
        bind_idx: *c_int,
        bound: schema_types.Constraints.Bound,
    ) !void {
        switch (bound) {
            .integer => |value| {
                if (sqlite.c.sqlite3_bind_int64(stmt, bind_idx.*, value) != sqlite.c.SQLITE_OK) return errors.classifyStepError(&self.conn);
            },
            .real => |value| {
                if (sqlite.c.sqlite3_bind_double(stmt, bind_idx.*, value) != sqlite.c.SQLITE_OK) return errors.classifyStepError(&self.conn);
            },
        }
        bind_idx.* += 1;
    }

    fn executeDelete(
        self: *WriteWorker,
        op: anytype,
        namespace_id: i64,
        table_metadata: *const schema_types.Table,
    ) !?Record {
        const arena_alloc = self.batch_arena.allocator();

        const guard_ptr: ?*const query_ast.FilterPredicate = if (op.guard_predicate) |*p| p else null;
        const rendered_guard = try filter_sql.renderAndClause(arena_alloc, table_metadata, guard_ptr);

        const precondition_ptr: ?*const query_ast.FilterPredicate = if (op.precondition_predicate) |*p| p else null;
        const rendered_precondition = try filter_sql.renderAndClause(arena_alloc, table_metadata, precondition_ptr);

        const guard_fragment = if (rendered_guard) |*rg| rg.sql else "";
        const precondition_fragment = if (rendered_precondition) |*rp| rp.sql else "";
        const sql_str = try std.mem.concat(arena_alloc, u8, &.{
            table_metadata.delete_document_sql_prefix,
            guard_fragment,
            precondition_fragment,
            table_metadata.delete_document_sql_suffix,
        });

        var mstmt = try self.stmt_cache.acquire(self.allocator, &self.conn, std.hash.Wyhash.hash(0, sql_str), sql_str);
        defer mstmt.release();
        const stmt = mstmt.stmt;

        try sql.bindDocIdNamespace(stmt, &self.conn, 1, op.id, namespace_id);

        var bind_idx: c_int = 3;
        if (rendered_guard) |rg| {
            try self.bindValueSlice(stmt, &bind_idx, rg.values);
        }
        if (rendered_precondition) |rp| {
            try self.bindValueSlice(stmt, &bind_idx, rp.values);
        }

        return try sql.fetchRecord(self.allocator, &self.conn, stmt, table_metadata);
    }
};
