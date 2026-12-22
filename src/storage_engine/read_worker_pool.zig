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
const ReadResponse = read_buffer.ReadResponse;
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
            const response = self.executeRead(request);
            // executeRead freed the filter; the scalar fields read below are still valid.
            if (response.err != null) self.dropFailedSubscribe(request);

            const handle = self.memory_strategy.acquireArenaDeferred() catch |acq_err| {
                std.log.err("ReadWorker: failed to acquire arena: {}", .{acq_err});
                continue;
            };
            defer handle.release();

            if (response.err) |err| {
                const msg_id: ?u64 = response.msg_id;
                const encoded = (if (err == error.ResponseTooLarge)
                    wire_encode.encodeError(handle.allocator(), response.msg_id, wire_errors.response_too_large)
                else
                    wire_encode.encodeErrorWithStrings(handle.allocator(), msg_id, "STORE_QUERY", @errorName(err))) catch {
                    std.log.err("ReadWorker: failed to encode error", .{});
                    continue;
                };
                handle.retain();
                self.send_queue.push(response.loop_id, .{ .conn_id = response.conn_id, .data = encoded, .arena = handle }) catch {
                    std.log.err("ReadWorker: failed to push error to send queue", .{});
                    handle.release();
                    continue;
                };
                self.notifier.notify();
            } else {
                const encoded = wire_encode.encodeQuery(handle.allocator(), .{
                    .msg_id = response.msg_id,
                    .sub_id = response.sub_id,
                    .records = response.records,
                    .table = response.table,
                    .next_cursor = response.next_cursor_str,
                }) catch {
                    std.log.err("ReadWorker: failed to encode query", .{});
                    continue;
                };
                if (self.max_query_response_size != 0 and encoded.len > self.max_query_response_size) {
                    std.log.warn("ReadWorker: query response {} bytes exceeds {} byte limit for conn {}", .{
                        encoded.len,
                        self.max_query_response_size,
                        response.conn_id,
                    });
                    self.dropFailedSubscribe(request);
                    const too_large = wire_encode.encodeError(
                        handle.allocator(),
                        response.msg_id,
                        wire_errors.response_too_large,
                    ) catch {
                        std.log.err("ReadWorker: failed to encode response-too-large error", .{});
                        continue;
                    };
                    handle.retain();
                    self.send_queue.push(response.loop_id, .{ .conn_id = response.conn_id, .data = too_large, .arena = handle }) catch {
                        std.log.err("ReadWorker: failed to push response-too-large error to send queue", .{});
                        handle.release();
                        continue;
                    };
                    self.notifier.notify();
                    continue;
                }
                handle.retain();
                self.send_queue.push(response.loop_id, .{ .conn_id = response.conn_id, .data = encoded, .arena = handle }) catch {
                    std.log.err("ReadWorker: failed to push to send queue", .{});
                    handle.release();
                    continue;
                };
                self.notifier.notify();
            }
        }

        while (self.request_queue.popTimed(0)) |request| {
            const handle = self.memory_strategy.acquireArenaDeferred() catch |acq_err| {
                std.log.err("ReadWorker: failed to acquire arena for shutdown: {}", .{acq_err});
                cleanupRequest(request, self.allocator);
                self.notifier.notify();
                continue;
            };
            defer handle.release();

            const shutdown_encoded = wire_encode.encodeErrorWithStrings(handle.allocator(), request.msg_id, "STORE_QUERY", "shutdown") catch |err| {
                std.log.err("ReadWorker: failed to encode shutdown error: {}", .{err});
                cleanupRequest(request, self.allocator);
                self.notifier.notify();
                continue;
            };
            handle.retain();
            self.send_queue.push(request.loop_id, .{ .conn_id = request.conn_id, .data = shutdown_encoded, .arena = handle }) catch |err| {
                std.log.err("ReadWorker: failed to push shutdown error: {}", .{err});
                handle.release();
            };
            cleanupRequest(request, self.allocator);
            self.notifier.notify();
        }
    }

    /// A subscription whose initial snapshot failed is dead for the client, so
    /// drop its registration. Safe only because `(conn_id, sub_id)` is never
    /// reused: a later connection cannot own the same pair.
    /// shortcut: the reactor's conn.subscription_ids keeps the stale id until unsubscribe/teardown (counts toward the per-connection cap); prune if clients hit the cap
    fn dropFailedSubscribe(self: *ReadWorker, request: ReadRequest) void {
        if (!request.is_subscribe) return;
        const engine = self.subscription_engine orelse return;
        engine.unsubscribe(request.conn_id, request.sub_id orelse return);
    }

    fn executeRead(self: *ReadWorker, request: ReadRequest) ReadResponse {
        var req = request;

        const table_metadata = self.schema.tableByIndex(req.table_index) orelse {
            req.deinit(self.allocator);
            // SAFETY: Table metadata is undefined because the table index was not found.
            return .{
                .conn_id = req.conn_id,
                .loop_id = req.loop_id,
                .msg_id = req.msg_id,
                .table = undefined,
                .records = &[_]Record{},
                .next_cursor_str = null,
                .err = error.UnknownTable,
            };
        };

        const effective_namespace_id = if (table_metadata.namespaced)
            req.namespace_id
        else
            schema_system.global_namespace_id;

        if (isPointLookup(&req.filter, schema_system.id_field_index)) |id| {
            const record = self.executeSelectDocument(
                table_metadata,
                id,
                effective_namespace_id,
            ) catch |err| {
                req.deinit(self.allocator);
                return .{
                    .conn_id = req.conn_id,
                    .loop_id = req.loop_id,
                    .msg_id = req.msg_id,
                    .table = table_metadata,
                    .records = &[_]Record{},
                    .next_cursor_str = null,
                    .sub_id = req.sub_id,
                    .err = err,
                };
            };
            const response = self.buildResponse(req, table_metadata, record);
            req.deinit(self.allocator);
            return response;
        }

        const result = self.executeSelectQuery(
            table_metadata,
            effective_namespace_id,
            &req.filter,
        ) catch |err| {
            std.log.warn("ReadWorker: query on table {s} failed: {}", .{ table_metadata.name, err });
            req.deinit(self.allocator);
            return .{
                .conn_id = req.conn_id,
                .loop_id = req.loop_id,
                .msg_id = req.msg_id,
                .table = table_metadata,
                .records = &[_]Record{},
                .next_cursor_str = null,
                .sub_id = req.sub_id,
                .err = err,
            };
        };
        const response = ReadResponse{
            .conn_id = req.conn_id,
            .loop_id = req.loop_id,
            .msg_id = req.msg_id,
            .table = table_metadata,
            .records = result.records,
            .next_cursor_str = result.next_cursor_str,
            .sub_id = req.sub_id,
        };
        req.deinit(self.allocator);
        return response;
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

    const SelectQueryResult = struct {
        records: []Record,
        next_cursor_str: ?[]const u8,
    };

    fn executeSelectQuery(
        self: *ReadWorker,
        table_metadata: *const schema_types.Table,
        namespace_id: i64,
        filter: *const query_ast.QueryFilter,
    ) !SelectQueryResult {
        if (filter.predicate.isAlwaysFalse()) {
            return .{ .records = &[_]Record{}, .next_cursor_str = null };
        }

        // Arena-backed query build: bulk-freed at next request reset.
        // Values are bound as transient SQLite params; records allocated via arena.
        const query_res = try read_mod.buildSelectQuery(self.read_arena.allocator(), table_metadata, namespace_id, filter);

        // Execute DB read under the node mutex
        self.node.mutex.lockUncancelable(self.node.io);
        defer self.node.mutex.unlock(self.node.io);

        var mstmt = try self.node.stmt_cache.acquire(self.allocator, &self.node.conn, filter.structural_hash, query_res.sql);
        defer mstmt.release();
        const stmt = mstmt.stmt;

        const exec_res = try read_mod.execQuery(
            self.read_arena.allocator(),
            &self.node.conn,
            stmt,
            query_res.values,
            table_metadata.index,
            table_metadata,
            filter.limit,
            filter.order_by,
            &self.json_buf,
            self.max_query_response_size,
        );

        return .{
            .records = exec_res.records,
            .next_cursor_str = exec_res.next_cursor_str,
        };
    }

    fn buildResponse(
        self: *ReadWorker,
        request: ReadRequest,
        table_metadata: *const schema_types.Table,
        record_opt: ?Record,
    ) ReadResponse {
        if (record_opt) |record| {
            const records = self.read_arena.allocator().alloc(Record, 1) catch {
                return .{
                    .conn_id = request.conn_id,
                    .loop_id = request.loop_id,
                    .msg_id = request.msg_id,
                    .table = table_metadata,
                    .records = &[_]Record{},
                    .next_cursor_str = null,
                    .err = error.OutOfMemory,
                };
            };
            records[0] = record;
            return .{
                .conn_id = request.conn_id,
                .loop_id = request.loop_id,
                .msg_id = request.msg_id,
                .table = table_metadata,
                .records = records,
                .next_cursor_str = null,
                .sub_id = request.sub_id,
            };
        }
        return .{
            .conn_id = request.conn_id,
            .loop_id = request.loop_id,
            .msg_id = request.msg_id,
            .table = table_metadata,
            .records = &[_]Record{},
            .next_cursor_str = null,
            .sub_id = request.sub_id,
        };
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
