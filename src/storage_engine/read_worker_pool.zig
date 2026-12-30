const std = @import("std");

const query_ast = @import("../query/ast.zig");
const schema_system = @import("../schema/system.zig");
const schema_types = @import("../schema/types.zig");
const typed_doc_id = @import("../typed/doc_id.zig");
const typed = @import("../typed/types.zig");
const wire_encode = @import("../wire/encode.zig");
const wire_errors = @import("../wire/errors.zig");
const connection = @import("connection.zig");
const read_buffer = @import("read_buffer.zig");
const read_mod = @import("reader.zig");
const sql = @import("sql.zig");
const SendQueueType = @import("../connection/send_queue.zig").SendQueue;
const MemoryStrategy = @import("../memory/strategy.zig").MemoryStrategy;
const SubscriptionEngine = @import("../subscription/engine.zig").SubscriptionEngine;
const managedThread = @import("../threading/managed_thread.zig").managedThread;
const Notifier = @import("../threading/notifier.zig").Notifier;
const workerPool = @import("../threading/worker_pool.zig").workerPool;

const Allocator = std.mem.Allocator;
const DocId = typed_doc_id.DocId;
const Record = typed.Record;
const ReaderNode = connection.ReaderNode;
const ReadRequest = read_buffer.ReadRequest;
const req_queue_type = read_buffer.read_request_queue;

fn cleanupRequest(req: ReadRequest, alloc: Allocator) void {
    var mutable_req = req;
    mutable_req.deinit(alloc);
}

fn isPointLookup(filter: *const query_ast.QueryFilter, id_index: usize) ?DocId {
    if (filter.order_by.len != 1) return null;
    const only = filter.order_by[0];
    if (only.field_index != id_index or only.desc) return null;
    const conds = filter.predicate.conditions orelse return null;
    if (conds.len != 1) return null;
    if (filter.predicate.or_clauses != null) return null;
    if (filter.after != null) return null;
    const cond = conds[0];
    if (cond.op != .eq) return null;
    if (cond.field_index != id_index) return null;
    const val = cond.value orelse return null;
    if (val != .scalar or val.scalar != .doc_id) return null;
    return val.scalar.doc_id;
}

pub const ReadWorker = struct {
    thread: managedThread(ReadWorker),
    node: *ReaderNode,
    request_queue: *req_queue_type,
    send_queue: *SendQueueType,
    schema: *const schema_types.Schema,
    allocator: Allocator,
    notifier: Notifier,
    memory_strategy: *MemoryStrategy,
    read_arena: *std.heap.ArenaAllocator,
    json_buf: sql.JsonBuf,
    max_query_response_size: usize,
    /// Unregisters subscriptions whose initial snapshot failed. Null when no
    /// subscriptions exist (storage-only setups).
    subscription_engine: ?*SubscriptionEngine,

    pub fn init(
        allocator: Allocator,
        memory_strategy: *MemoryStrategy,
        node: *ReaderNode,
        request_queue: *req_queue_type,
        send_queue: *SendQueueType,
        schema: *const schema_types.Schema,
        notifier_fn: ?*const fn (?*anyopaque) void,
        notifier_ctx: ?*anyopaque,
        max_query_response_size: usize,
        subscription_engine: ?*SubscriptionEngine,
    ) !ReadWorker {
        return .{
            .thread = managedThread(ReadWorker).init(node.io),
            .node = node,
            .request_queue = request_queue,
            .send_queue = send_queue,
            .schema = schema,
            .allocator = allocator,
            .notifier = Notifier.init(notifier_fn, notifier_ctx),
            .memory_strategy = memory_strategy,
            .read_arena = try memory_strategy.acquireArena(),
            .json_buf = sql.JsonBuf.init(allocator),
            .max_query_response_size = max_query_response_size,
            .subscription_engine = subscription_engine,
        };
    }

    pub fn spawn(self: *ReadWorker) !void {
        try self.thread.spawn(threadLoop, self, "reader");
    }

    pub fn stop(self: *ReadWorker) void {
        self.thread.stop();
    }

    fn threadLoop(self: *ReadWorker) void {
        while (!self.thread.isRequested()) {
            // Bulk-free all record/value allocations from the previous request.
            _ = self.read_arena.reset(.{ .retain_with_limit = MemoryStrategy.arena_retain_limit });

            const request = self.request_queue.pop() orelse break;
            self.serve(request);
        }

        // Connections were already sent SERVER_SHUTDOWN and closed before the
        // reader pool stopped, so leftover requests only need to be freed.
        while (self.request_queue.popTimed(0)) |request| {
            cleanupRequest(request, self.allocator);
        }
    }

    fn serve(self: *ReadWorker, request: ReadRequest) void {
        var req = request;
        defer req.deinit(self.allocator);

        const handle = self.memory_strategy.acquireArenaDeferred() catch |acq_err| {
            std.log.err("ReadWorker: failed to acquire arena: {}", .{acq_err});
            return;
        };
        defer handle.release();

        var failed = false;
        const encoded = self.executeRequest(&req, handle.allocator()) catch |err| blk: {
            failed = true;
            std.log.warn("ReadWorker: query failed on table index {}: {}", .{ req.table_index, err });
            break :blk wire_encode.encodeError(handle.allocator(), req.msg_id, wire_errors.getWireError(err)) catch |enc_err| {
                std.log.err("ReadWorker: failed to encode error: {}", .{enc_err});
                return;
            };
        };
        if (failed) self.dropFailedSubscribe(req);

        handle.retain();
        self.send_queue.push(req.loop_id, .{ .conn_id = req.conn_id, .data = encoded, .arena = handle }) catch |err| {
            std.log.err("ReadWorker: failed to push to send queue: {}", .{err});
            handle.release();
            return;
        };
        self.notifier.notify();
    }

    /// A subscription whose initial snapshot failed is dead for the client, so
    /// drop its registration. Safe only because `(conn_id, sub_id)` is never
    /// reused: a later connection cannot own the same pair.
    fn dropFailedSubscribe(self: *ReadWorker, request: ReadRequest) void {
        if (!request.is_subscribe) return;
        const engine = self.subscription_engine orelse return;
        engine.unsubscribe(request.conn_id, request.sub_id orelse return);
    }

    pub fn executeSelectDocument(
        self: *ReadWorker,
        table_metadata: *const schema_types.Table,
        id: DocId,
        namespace_id: i64,
    ) !?Record {
        self.node.mutex.lockUncancelable(self.node.io);
        defer self.node.mutex.unlock(self.node.io);

        // Stmts are prepared before the pool starts; null means an invariant violation.
        const stmt = self.node.select_document_stmts[table_metadata.index] orelse unreachable;
        var mstmt = sql.acquireStaticStmt(stmt) catch @panic("select_document_stmt not prepared");
        defer mstmt.release();

        return try read_mod.execSelectDocument(
            self.read_arena.allocator(),
            &self.node.conn,
            mstmt.stmt,
            id,
            namespace_id,
            table_metadata,
            null,
            &self.json_buf,
        );
    }

    fn executeRequest(self: *ReadWorker, req: *const ReadRequest, arena_alloc: Allocator) ![]const u8 {
        const QueryOut = struct { records: []const Record, next_cursor: ?[]const u8 };
        const table_metadata = self.schema.tableByIndex(req.table_index) orelse return error.UnknownTable;
        const namespace_id = if (table_metadata.namespaced)
            req.namespace_id
        else
            schema_system.global_namespace_id;

        var one: [1]Record = undefined;
        const out: QueryOut = out_blk: {
            if (isPointLookup(&req.filter, schema_system.id_field_index)) |id| {
                const rec = try self.executeSelectDocument(table_metadata, id, namespace_id);
                if (rec) |r| {
                    one[0] = r;
                    break :out_blk .{ .records = one[0..1], .next_cursor = null };
                }
                break :out_blk .{ .records = &[_]Record{}, .next_cursor = null };
            }

            if (req.filter.predicate.isAlwaysFalse()) {
                break :out_blk .{ .records = &[_]Record{}, .next_cursor = null };
            }

            const exec_res = exec_blk: {
                self.node.mutex.lockUncancelable(self.node.io);
                defer self.node.mutex.unlock(self.node.io);

                const query_res = try read_mod.buildSelectQuery(self.read_arena.allocator(), table_metadata, namespace_id, &req.filter);
                var mstmt = try self.node.stmt_cache.acquire(self.allocator, &self.node.conn, req.filter.structural_hash, query_res.sql);
                defer mstmt.release();

                break :exec_blk try read_mod.execQuery(
                    self.read_arena.allocator(),
                    &self.node.conn,
                    mstmt.stmt,
                    query_res.values,
                    table_metadata.index,
                    table_metadata,
                    req.filter.limit,
                    req.filter.order_by,
                    &self.json_buf,
                    self.max_query_response_size,
                );
            };
            break :out_blk .{ .records = exec_res.records, .next_cursor = exec_res.next_cursor_str };
        };

        const encoded = try wire_encode.encodeQuery(arena_alloc, .{
            .msg_id = req.msg_id,
            .sub_id = req.sub_id,
            .records = out.records,
            .table = table_metadata,
            .next_cursor = out.next_cursor,
        });
        if (self.max_query_response_size != 0 and encoded.len > self.max_query_response_size) {
            return error.ResponseTooLarge;
        }
        return encoded;
    }
};

pub const ReadWorkerPool = struct {
    pool: workerPool(ReadWorker),
    request_queue: *req_queue_type,
    allocator: Allocator,

    pub fn init(
        allocator: Allocator,
        memory_strategy: *MemoryStrategy,
        reader_nodes: []ReaderNode,
        request_queue: *req_queue_type,
        send_queue: *SendQueueType,
        schema: *const schema_types.Schema,
        notifier_fn: ?*const fn (?*anyopaque) void,
        notifier_ctx: ?*anyopaque,
        max_query_response_size: usize,
        subscription_engine: ?*SubscriptionEngine,
    ) !ReadWorkerPool {
        var pool = try workerPool(ReadWorker).init(allocator, reader_nodes.len);
        var initialized: usize = 0;
        errdefer {
            for (pool.workers[0..initialized]) |*w| {
                w.memory_strategy.releaseArena(w.read_arena);
            }
            pool.deinit();
        }

        for (reader_nodes, 0..) |*node, i| {
            pool.workers[i] = try ReadWorker.init(
                allocator,
                memory_strategy,
                node,
                request_queue,
                send_queue,
                schema,
                notifier_fn,
                notifier_ctx,
                max_query_response_size,
                subscription_engine,
            );
            initialized += 1;
        }

        return .{
            .pool = pool,
            .request_queue = request_queue,
            .allocator = allocator,
        };
    }

    pub fn start(self: *ReadWorkerPool) !void {
        try self.pool.start();
    }

    /// SHUTDOWN ORDER: The request_queue MUST be shut down (via `request_queue.shutdown()`)
    /// BEFORE calling this method. ReadWorkers block inside the SPMC queue's own condvar
    /// (not managedThread's) for new work. Calling shutdown() on the queue unblocks all
    /// waiting workers, allowing isRequested() to be seen and the thread loop to exit cleanly.
    ///
    /// The managedThread inside each ReadWorker is used only for spawn/stop/isRequested -
    /// it does not participate in the per-request wait cycle.
    pub fn stop(self: *ReadWorkerPool) void {
        self.request_queue.shutdown();
        self.pool.stop();
    }

    pub fn deinit(self: *ReadWorkerPool) void {
        for (self.pool.workers) |*w| {
            w.json_buf.deinit();
            w.memory_strategy.releaseArena(w.read_arena);
        }
        self.pool.deinit();
    }
};
