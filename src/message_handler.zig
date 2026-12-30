const std = @import("std");

const actions_service_mod = @import("actions/service.zig");
const authentication_subject = @import("authentication/subject.zig");
const authorization_evaluate = @import("authorization/evaluate.zig");
const authorization_pattern = @import("authorization/pattern.zig");
const authorization_types = @import("authorization/types.zig");
const connection_mod = @import("connection/state.zig");
const msgpack = @import("msgpack_utils.zig");
const schema_system = @import("schema/system.zig");
const schema_types = @import("schema/types.zig");
const subscription_mod = @import("subscription/engine.zig");
const typed = @import("typed/types.zig");
const wire_decode = @import("wire/decode.zig");
const wire_encode = @import("wire/encode.zig");
const wire_errors = @import("wire/errors.zig");
const wire_message_type = @import("wire/message_type.zig");
const JwtValidator = @import("authentication/jwt_validator.zig").JwtValidator;
const SecurityConfig = @import("config/state.zig").Config.SecurityConfig;
const RequestContext = @import("connection/request_context.zig").RequestContext;
const ActionEvent = @import("connection/send_queue.zig").ActionEvent;
const ResolutionApply = @import("connection/send_queue.zig").ResolutionApply;
const ViolationTracker = @import("connection/violations.zig").ConnectionViolationTracker;
const MemoryStrategy = @import("memory/strategy.zig").MemoryStrategy;
const ServerMetrics = @import("observability/metrics.zig").ServerMetrics;
const PresenceService = @import("presence/service.zig").PresenceService;
const StoreService = @import("store_service.zig").StoreService;
const max_event_loop_count = @import("thread_budget.zig").max_event_loop_count;

const Allocator = std.mem.Allocator;
const Connection = connection_mod.Connection;
const SubscriptionEngine = subscription_mod.SubscriptionEngine;

/// Store subscriptions one connection may hold at once.
pub const max_subscriptions_per_connection: usize = 4096;

/// True when both session-claim maps carry the same keys and equal values.
fn claimsEqual(
    a: *const std.StringHashMapUnmanaged(typed.Value),
    b: *const std.StringHashMapUnmanaged(typed.Value),
) bool {
    if (a.count() != b.count()) return false;
    var it = a.iterator();
    while (it.next()) |entry| {
        const other = b.get(entry.key_ptr.*) orelse return false;
        if (!entry.value_ptr.eql(other)) return false;
    }
    return true;
}

/// Message handler for WebSocket events
/// Manages connection lifecycle, message parsing, routing, and response handling
pub const MessageHandler = struct {
    io: std.Io,
    allocator: Allocator,
    memory_strategy: *MemoryStrategy,
    violation_tracker: *ViolationTracker,
    store_service: *StoreService,
    presence_service: *PresenceService,
    actions_service: *actions_service_mod.ActionsService,
    subscription_engine: *SubscriptionEngine,
    security_config: SecurityConfig,
    auth_config: *const authorization_types.AuthConfig,
    schema: *const schema_types.Schema,
    jwt_validator: ?*JwtValidator,
    session_claims_mapping: *const std.StringHashMapUnmanaged([]const u8),
    metrics: ?*ServerMetrics = null,
    /// One reusable request arena per event loop. Each is touched only by its
    /// owning loop (indexed by `Connection.loop_id`), so no pool lock or
    /// cross-loop sharing is needed for synchronous request temporaries.
    request_arenas: [max_event_loop_count]std.heap.ArenaAllocator,

    pub fn setMetrics(self: *MessageHandler, metrics: ?*ServerMetrics) void {
        self.metrics = metrics;
    }

    /// Initialize message handler with all required components
    pub fn init(
        self: *MessageHandler,
        io: std.Io,
        allocator: Allocator,
        memory_strategy: *MemoryStrategy,
        violation_tracker: *ViolationTracker,
        store_service: *StoreService,
        presence_service: *PresenceService,
        actions_service: *actions_service_mod.ActionsService,
        subscription_engine: *SubscriptionEngine,
        security_config: SecurityConfig,
        auth_config: *const authorization_types.AuthConfig,
        schema: *const schema_types.Schema,
        jwt_validator: ?*JwtValidator,
        session_claims_mapping: *const std.StringHashMapUnmanaged([]const u8),
    ) void {
        self.* = .{
            .io = io,
            .allocator = allocator,
            .memory_strategy = memory_strategy,
            .violation_tracker = violation_tracker,
            .store_service = store_service,
            .presence_service = presence_service,
            .actions_service = actions_service,
            .subscription_engine = subscription_engine,
            .security_config = security_config,
            .auth_config = auth_config,
            .schema = schema,
            .jwt_validator = jwt_validator,
            .session_claims_mapping = session_claims_mapping,
            .metrics = null,
            // SAFETY: Every arena is initialized in the loop immediately below.
            .request_arenas = undefined,
        };
        for (&self.request_arenas) |*arena| {
            arena.* = std.heap.ArenaAllocator.init(allocator);
        }
        subscription_engine.max_subscriptions_per_connection = max_subscriptions_per_connection;
    }

    /// Clean up message handler resources
    pub fn deinit(self: *MessageHandler) void {
        for (&self.request_arenas) |*arena| arena.deinit();
    }

    /// Reset a synchronous request arena with the same retain/free policy as
    /// the pooled request arenas, so one outlier request cannot pin memory.
    fn resetRequestArena(arena: *std.heap.ArenaAllocator) void {
        MemoryStrategy.resetArena(arena);
    }

    fn closeForSecurityViolation(self: *MessageHandler, conn: *Connection, err: anyerror) !bool {
        if (!isSecurityError(err)) return false;
        if (!try self.violation_tracker.recordViolation(conn.id)) return false;
        std.log.warn("Closing connection {} due to repeated security violations", .{conn.id});
        conn.close();
        return true;
    }

    fn handleEnvelopeError(self: *MessageHandler, conn: *Connection, err: anyerror) !void {
        if (try self.closeForSecurityViolation(conn, err)) return;
        try self.sendError(self.allocator, conn, null, wire_errors.getWireError(err));
    }

    fn handleRouteError(
        self: *MessageHandler,
        arena_allocator: Allocator,
        conn: *Connection,
        message_id: u64,
        err: anyerror,
    ) !void {
        if (self.metrics) |m| m.recordRejection(conn.loop_id, err);
        if (try self.closeForSecurityViolation(conn, err)) return;
        const response = try wire_encode.encodeError(arena_allocator, message_id, wire_errors.getWireError(err));
        conn.send(response) catch {
            std.log.warn("Connection {}: dropped while sending error response, closing", .{conn.id});
            self.sendServerDisconnectAndClose(conn, "BACKPRESSURE_LIMIT", "Outbound buffer limit exceeded.", 4004);
            return;
        };
        if (self.metrics) |m| {
            m.recordErrorSent(conn.loop_id);
            m.recordMessageSent(conn.loop_id);
        }
    }

    /// Handle WebSocket message event
    /// Parses MessagePack, extracts message info, routes to handler, and sends response
    pub fn handleMessage(
        self: *MessageHandler,
        conn: *Connection,
        message: []const u8,
    ) !void {
        const conn_id = conn.id;

        if (wire_decode.extractMinimalPingEnvelopeFast(message)) |ping| {
            try self.handlePing(conn, ping.id);
            return;
        }

        // 1. Enforce rate limiting (integer token bucket)
        if (self.security_config.max_messages_per_second > 0) {
            const is_rate_limited = blk: {
                const now_us = std.Io.Clock.real.now(self.io).toMicroseconds();
                const rate: u64 = self.security_config.max_messages_per_second;
                const burst_capacity: u64 = rate * 2_000_000;

                if (conn.last_request_time == null) {
                    conn.request_tokens = burst_capacity;
                    conn.last_request_time = now_us;
                } else {
                    const elapsed_us: u64 = @intCast(@max(0, now_us - conn.last_request_time.?));
                    const capped_elapsed_us = @min(elapsed_us, 2_000_000);
                    const tokens_to_add = capped_elapsed_us * rate;
                    conn.request_tokens = @min(burst_capacity, conn.request_tokens + tokens_to_add);
                    conn.last_request_time = now_us;
                }

                if (conn.request_tokens < 1_000_000) break :blk true;
                conn.request_tokens -= 1_000_000;
                break :blk false;
            };

            if (is_rate_limited) {
                if (self.metrics) |m| m.recordRateLimitRejection(conn.loop_id);
                const rate: u64 = self.security_config.max_messages_per_second;
                const ms_until_token: u64 = (1000 + rate - 1) / rate;
                var err = wire_errors.getWireError(error.RateLimited);
                err.retry_after_ms = ms_until_token;
                // Correlate when the envelope parses so the request settles. A
                // malformed envelope stays uncorrelated; it is never routed.
                const msg_id: ?u64 = if (wire_decode.extractEnvelopeFast(message)) |envelope| envelope.id else |_| null;
                try self.sendError(self.allocator, conn, msg_id, err);
                return;
            }
        }

        // 2. Extract envelope from raw bytes (zero-alloc)
        const envelope = wire_decode.extractEnvelopeFast(message) catch |err| {
            std.log.debug("Failed to extract envelope from connection {}: {}", .{ conn_id, err });
            try self.handleEnvelopeError(conn, err);
            return;
        };

        // 3. Use this loop's reusable request arena. It is loop-owned, so no
        // pool acquire/release or cross-loop sharing is involved; reset with
        // the same retain policy after the synchronous request finishes.
        std.debug.assert(conn.loop_id < max_event_loop_count);
        const request_arena = &self.request_arenas[conn.loop_id];
        defer resetRequestArena(request_arena);
        const arena_allocator = request_arena.allocator();

        // 4. Route and handle errors
        const response = self.routeMessageFast(arena_allocator, conn, envelope, message) catch |err| {
            try self.handleRouteError(arena_allocator, conn, envelope.id, err);
            return;
        };

        // 5. Send immediate response when the route completed synchronously.
        if (response) |payload| {
            conn.send(payload) catch {
                std.log.warn("Connection {}: dropped while sending response, closing", .{conn_id});
                self.sendServerDisconnectAndClose(conn, "BACKPRESSURE_LIMIT", "Outbound buffer limit exceeded.", 4004);
                return;
            };
            if (self.metrics) |m| m.recordMessageSent(conn.loop_id);
        }
    }

    fn handlePing(self: *MessageHandler, conn: *Connection, msg_id: u64) !void {
        const now_us = std.Io.Clock.real.now(self.io).toMicroseconds();
        const is_rate_limited = blk: {
            if (conn.last_ping_time == null) {
                conn.ping_tokens = 2_000_000;
                conn.last_ping_time = now_us;
            } else {
                const elapsed_us: u64 = @intCast(@max(0, now_us - conn.last_ping_time.?));
                conn.ping_tokens = @min(2_000_000, conn.ping_tokens + @min(elapsed_us, 1_000_000) * 2);
                conn.last_ping_time = now_us;
            }

            if (conn.ping_tokens < 1_000_000) break :blk true;
            conn.ping_tokens -= 1_000_000;
            break :blk false;
        };

        if (is_rate_limited) {
            if (self.metrics) |m| m.recordRateLimitRejection(conn.loop_id);
            var wire_err = wire_errors.getWireError(error.RateLimited);
            wire_err.retry_after_ms = 500;
            try self.sendError(self.allocator, conn, msg_id, wire_err);
            return;
        }

        var response: [wire_encode.success_response_buffer_len]u8 = undefined;
        conn.send(wire_encode.encodeSuccessIntoBuffer(msg_id, &response)) catch |err| {
            std.log.warn("Connection {}: dropped Ping response ({}), closing", .{ conn.id, err });
            self.sendServerDisconnectAndClose(conn, "BACKPRESSURE_LIMIT", "Outbound buffer limit exceeded.", 4004);
            return;
        };
        if (self.metrics) |m| m.recordMessageSent(conn.loop_id);
    }

    pub fn routeMessageFast(
        self: *MessageHandler,
        arena_allocator: std.mem.Allocator,
        conn: *Connection,
        envelope: wire_decode.Envelope,
        message: []const u8,
    ) !?[]const u8 {
        const msg_type = std.enums.fromInt(wire_message_type.MessageType, envelope.type) orelse return error.UnknownMessageType;
        return switch (msg_type) {
            // Client request cases: exhaustive dispatch keeps newly added
            // enum members a compile-time routing decision.
            .store_set_namespace => try wrap(&MessageHandler.handleStoreSetNamespace)(self, arena_allocator, conn, envelope.id, message),
            .store_set => try wrap(&MessageHandler.handleStoreSet)(self, arena_allocator, conn, envelope.id, message),
            .store_remove => try wrap(&MessageHandler.handleStoreRemove)(self, arena_allocator, conn, envelope.id, message),
            .store_batch => try wrap(&MessageHandler.handleStoreBatch)(self, arena_allocator, conn, envelope.id, message),
            .store_query => try wrap(&MessageHandler.handleStoreQuery)(self, arena_allocator, conn, envelope.id, message),
            .store_subscribe => try wrap(&MessageHandler.handleStoreSubscribe)(self, arena_allocator, conn, envelope.id, message),
            .store_unsubscribe => try wrap(&MessageHandler.handleStoreUnsubscribe)(self, arena_allocator, conn, envelope.id, message),
            .store_load_more => try wrap(&MessageHandler.handleStoreLoadMore)(self, arena_allocator, conn, envelope.id, message),
            .auth_refresh => try wrap(&MessageHandler.handleAuthRefresh)(self, arena_allocator, conn, envelope.id, message),
            .ping => error.InvalidMessageFormat,
            .presence_set_namespace => try wrap(&MessageHandler.handlePresenceSetNamespace)(self, arena_allocator, conn, envelope.id, message),
            .presence_set => try wrap(&MessageHandler.handlePresenceSet)(self, arena_allocator, conn, envelope.id, message),
            .presence_set_shared => try wrap(&MessageHandler.handlePresenceSetShared)(self, arena_allocator, conn, envelope.id, message),
            .presence_subscribe => try wrap(&MessageHandler.handlePresenceSubscribe)(self, arena_allocator, conn, envelope.id, message),
            .presence_unsubscribe => try wrap(&MessageHandler.handlePresenceUnsubscribe)(self, arena_allocator, conn, envelope.id, message),
            .presence_subscribe_shared => try wrap(&MessageHandler.handlePresenceSubscribeShared)(self, arena_allocator, conn, envelope.id, message),
            .presence_unsubscribe_shared => try wrap(&MessageHandler.handlePresenceUnsubscribeShared)(self, arena_allocator, conn, envelope.id, message),
            .presence_remove => try wrap(&MessageHandler.handlePresenceRemove)(self, arena_allocator, conn, envelope.id, message),
            .action_call => try wrap(&MessageHandler.handleActionCall)(self, arena_allocator, conn, envelope.id, message),
            .action_register => try wrap(&MessageHandler.handleActionRegister)(self, arena_allocator, conn, envelope.id, message),
            .action_reply => try wrap(&MessageHandler.handleActionReply)(self, arena_allocator, conn, envelope.id, message),
            .action_unregister => try wrap(&MessageHandler.handleActionUnregister)(self, arena_allocator, conn, envelope.id, message),
            // Server response/push types must never be received as client requests.
            .ok,
            .@"error",
            .schema_sync,
            .server_disconnect,
            .store_delta,
            .write_committed,
            .write_error,
            .presence_broadcast,
            .shared_state_broadcast,
            .action_forward,
            => error.UnknownMessageType,
        };
    }

    pub fn teardownSession(self: *MessageHandler, conn: *Connection) void {
        self.violation_tracker.clearViolations(conn.id);

        // Capture presence state before resetSessionLocked clears it
        const presence_ns = conn.presence_namespace_id;
        const presence_user = conn.user_doc_id;

        conn.resetSessionLocked();
        self.subscription_engine.unsubscribeConnection(conn.id);
        self.actions_service.removeAllForConnection(conn.id);

        if (presence_ns != connection_mod.unset_namespace_id) {
            self.presence_service.removeAllForConnection(presence_ns, presence_user, conn.id);
        }
    }

    fn resetStoreScopeAndClearSubscriptions(self: *MessageHandler, conn: *Connection, namespace: []const u8) !u64 {
        const namespace_owned = try conn.allocator.dupe(u8, namespace);
        var transferred = false;
        errdefer if (!transferred) conn.allocator.free(namespace_owned);

        conn.beginStoreScopeResolutionLocked(namespace_owned);
        transferred = true;
        const scope_seq = conn.scope_seq;
        self.subscription_engine.unsubscribeConnection(conn.id);
        self.actions_service.invalidateScope(conn.id, .store);
        // Drain queued forwards and superseded errors before the response.
        self.actions_service.drainOwningLoop(conn.id);
        return scope_seq;
    }

    /// Apply a writer-computed namespace resolution outcome on the owning
    /// loop: stale-sequence and scope checks plus the response encode only.
    /// DB resolution and authorization already ran on the write worker.
    pub fn applyResolutionOutcome(self: *MessageHandler, conn: *Connection, apply: *const ResolutionApply, allocator: Allocator) ?[]const u8 {
        if (apply.err) |err| {
            // Capture before the reset below increments the scope sequence.
            const seq_current = conn.isScopeSeqCurrentFor(apply.scope_seq, apply.is_presence);
            if (apply.reset_on_error) _ = conn.resetScopeIfSeq(apply.scope_seq, apply.is_presence);
            const final_err = if (seq_current) err else error.RequestSuperseded;
            return encodeResolutionError(allocator, apply.msg_id, final_err);
        }
        if (!conn.setScopeIfSeq(apply.scope_seq, apply.namespace_id, apply.user_doc_id, apply.is_presence)) {
            return encodeResolutionError(allocator, apply.msg_id, error.RequestSuperseded);
        }
        // Async scope commit: build the same pre-bound match the cached path
        // builds synchronously, so subsequent operations skip rule matching.
        self.refreshScopeBinding(conn, apply.is_presence);
        return wire_encode.encodeScopeSuccess(allocator, apply.msg_id, apply.user_doc_id) catch |err| {
            std.log.err("applyResolutionOutcome: failed to encode scope success: {}", .{err});
            return null;
        };
    }

    /// Cross-loop worker action work applied on the owning loop during its drain.
    pub fn applyActionEvent(self: *MessageHandler, loop_id: u8, ev: *const ActionEvent, parse_alloc: Allocator) void {
        self.actions_service.applyEventOnLoop(loop_id, ev, parse_alloc);
    }

    pub fn sendError(self: *MessageHandler, allocator: std.mem.Allocator, conn: *Connection, msg_id: ?u64, wire_err: wire_errors.WireError) !void {
        const error_msg = try wire_encode.encodeError(allocator, msg_id, wire_err);
        defer allocator.free(error_msg);
        conn.send(error_msg) catch |err| {
            std.log.warn("Connection {}: dropped while sending error ({}), closing", .{ conn.id, err });
            self.sendServerDisconnectAndClose(conn, "BACKPRESSURE_LIMIT", "Outbound buffer limit exceeded.", 4004);
            return;
        };
        if (self.metrics) |m| {
            m.recordErrorSent(conn.loop_id);
            m.recordMessageSent(conn.loop_id);
        }
    }

    /// Snapshot the connection's identity and scope facts for one request.
    fn baseCtx(conn: *Connection) RequestContext {
        return .{
            .conn_id = conn.id,
            .loop_id = conn.loop_id,
            .user_doc_id = conn.user_doc_id,
            .external_user_id = conn.getExternalUserId(),
            .session_claims = conn.getSessionClaimsPtr(),
            .store_namespace = conn.store_namespace,
            .store_namespace_id = conn.namespace_id,
            .presence_namespace = conn.presence_namespace,
            .presence_namespace_id = conn.presence_namespace_id,
            .store_binding = &conn.store_binding,
            .presence_binding = &conn.presence_binding,
        };
    }

    /// Recompute one scope's pre-bound namespace match after a successful
    /// scope commit. Best-effort: an allocation failure leaves the binding
    /// unpopulated, and authorization then uses the legacy match path, so a
    /// cache-build failure never fails an already-authorized scope.
    fn refreshScopeBinding(self: *MessageHandler, conn: *Connection, is_presence: bool) void {
        const namespace = if (is_presence) conn.presence_namespace else conn.store_namespace;
        const binding = if (is_presence) &conn.presence_binding else &conn.store_binding;
        const ns = namespace orelse {
            binding.deinit(conn.allocator);
            return;
        };
        const fresh = authorization_pattern.bindNamespace(conn.allocator, self.auth_config, ns) catch |err| {
            std.log.warn("namespace binding build failed; using per-request match: {}", .{err});
            binding.deinit(conn.allocator);
            return;
        };
        binding.deinit(conn.allocator);
        binding.* = fresh;
    }

    fn requireStoreCtx(conn: *Connection) !RequestContext {
        if (!conn.store_ready) return error.SessionNotReady;
        const ctx = baseCtx(conn);
        if (ctx.store_namespace_id == connection_mod.unset_namespace_id) return error.SessionNotReady;
        _ = ctx.store_namespace orelse return error.SessionNotReady;
        return ctx;
    }

    fn requirePresenceCtx(conn: *Connection) !RequestContext {
        if (!conn.presence_ready) return error.SessionNotReady;
        const ctx = baseCtx(conn);
        if (ctx.presence_namespace_id == connection_mod.unset_namespace_id) return error.SessionNotReady;
        _ = ctx.presence_namespace orelse return error.SessionNotReady;
        _ = ctx.external_user_id orelse return error.SessionNotReady;
        return ctx;
    }

    fn requireActionCtx(conn: *Connection) !RequestContext {
        const ctx = baseCtx(conn);
        _ = ctx.external_user_id orelse return error.SessionNotReady;
        return ctx;
    }

    fn rejectNamespaceSwitch(schema: *const schema_types.Schema, conn: *Connection, req_namespace: []const u8) !void {
        if (schema.table("users")) |users_table| {
            if (users_table.namespaced) {
                if (conn.getStoreNamespace() orelse
                    conn.pending_store_namespace orelse
                    conn.getPresenceNamespace() orelse
                    conn.pending_presence_namespace) |current|
                {
                    if (!std.mem.eql(u8, current, req_namespace)) {
                        return error.NamespaceSwitchRejected;
                    }
                }
            }
        }
    }

    // ---- Group A: Scalar-only fast decoders (no Payload tree) ----

    fn handleStoreSetNamespace(
        self: *MessageHandler,
        arena_allocator: std.mem.Allocator,
        conn: *Connection,
        msg_id: u64,
        message: []const u8,
    ) !?[]const u8 {
        const req = try wire_decode.extractStoreSetNamespaceFast(message);

        try rejectNamespaceSwitch(self.schema, conn, req.namespace);

        const external_user_id = try conn.dupeExternalUserId(arena_allocator);

        const scope_seq = try self.resetStoreScopeAndClearSubscriptions(conn, req.namespace);
        errdefer _ = conn.resetScopeIfSeq(scope_seq, false);
        // The namespace change drains the queue, which can close this
        // connection; skip the success response in that case.
        if (!conn.isOpen()) return null;
        if (try self.store_service.tryResolveScopeCached(req.namespace, external_user_id)) |scope| {
            try authorization_evaluate.authorizeNamespace(arena_allocator, self.auth_config, req.namespace, scope.user_doc_id, external_user_id, conn.getSessionClaimsPtr(), false);
            if (conn.setScopeIfSeq(scope_seq, scope.namespace_id, scope.user_doc_id, false)) {
                self.refreshScopeBinding(conn, false);
                return try wire_encode.encodeScopeSuccess(arena_allocator, msg_id, scope.user_doc_id);
            }
            return error.RequestSuperseded;
        }

        try self.store_service.enqueueResolveScope(conn.id, msg_id, conn.loop_id, scope_seq, req.namespace, external_user_id, false);
        return null;
    }

    fn handleStoreUnsubscribe(
        self: *MessageHandler,
        arena_allocator: std.mem.Allocator,
        conn: *Connection,
        msg_id: u64,
        message: []const u8,
    ) ![]const u8 {
        const req = try wire_decode.extractStoreUnsubscribeFast(message);

        self.subscription_engine.unsubscribe(conn.id, req.subId);

        return try wire_encode.encodeSuccess(arena_allocator, msg_id);
    }

    fn handleStoreLoadMore(
        self: *MessageHandler,
        arena_allocator: std.mem.Allocator,
        conn: *Connection,
        msg_id: u64,
        message: []const u8,
    ) !?[]const u8 {
        const req = try wire_decode.extractStoreLoadMoreFast(message);

        const sub_key = subscription_mod.SubscriptionGroup.SubscriberKey{
            .connection_id = conn.id,
            .id = req.subId,
        };

        var sub_query = (try self.subscription_engine.getSubscriptionQuery(arena_allocator, sub_key)) orelse return error.SubscriptionNotFound;
        defer sub_query.deinit(arena_allocator);

        const ctx = try requireStoreCtx(conn);

        try self.store_service.loadMore(.{
            .request = ctx,
            .msg_id = msg_id,
            .allocator = self.allocator,
        }, sub_query.table_index, sub_query.namespace_id, sub_query.filter, req.subId, req.nextCursor);
        return null;
    }

    // ---- Group B: Payload-dependent handlers (keep Payload tree) ----

    fn handleStoreSet(
        self: *MessageHandler,
        arena_allocator: std.mem.Allocator,
        conn: *Connection,
        msg_id: u64,
        message: []const u8,
    ) !?[]const u8 {
        const payloads = try wire_decode.extractStoreSetPayloads(message, arena_allocator);
        const value = payloads.value orelse return error.MissingRequiredFields;
        const ctx = try requireStoreCtx(conn);

        // The writer answers with WriteCommitted or WriteError.
        try self.store_service.setPath(
            .{ .request = ctx, .msg_id = msg_id },
            payloads.path,
            value,
            payloads.if_predicate,
        );
        return null;
    }

    fn handleStoreRemove(
        self: *MessageHandler,
        arena_allocator: std.mem.Allocator,
        conn: *Connection,
        msg_id: u64,
        message: []const u8,
    ) !?[]const u8 {
        const payloads = try wire_decode.extractStoreRemovePayloads(message, arena_allocator);
        const ctx = try requireStoreCtx(conn);

        // The writer answers with WriteCommitted or WriteError.
        try self.store_service.removePath(
            .{ .request = ctx, .msg_id = msg_id },
            payloads.path,
            payloads.if_predicate,
        );
        return null;
    }

    fn handleStoreBatch(
        self: *MessageHandler,
        arena_allocator: std.mem.Allocator,
        conn: *Connection,
        msg_id: u64,
        message: []const u8,
    ) !?[]const u8 {
        const payloads = try wire_decode.extractStoreBatchPayloads(message, arena_allocator);
        const ctx = try requireStoreCtx(conn);

        // The writer answers an enqueued batch; an empty batch commits nothing.
        const enqueued = try self.store_service.batchWrite(
            .{ .request = ctx, .msg_id = msg_id },
            payloads.ops,
        );
        if (enqueued) return null;
        return try wire_encode.encodeWriteCommitted(arena_allocator, msg_id);
    }

    fn handleStoreSubscribe(
        self: *MessageHandler,
        arena_allocator: std.mem.Allocator,
        conn: *Connection,
        msg_id: u64,
        message: []const u8,
    ) !?[]const u8 {
        const req = try wire_decode.extractStoreSubscribeFast(message, arena_allocator);

        // Global cap is approximate across reactors; the exact per-connection cap is enforced inside subscribe().
        if (self.subscription_engine.active_count.load(.acquire) >= self.security_config.max_subscriptions) {
            return error.TooManySubscriptions;
        }

        const sub_id = conn.allocateSubscriptionId() catch return error.SubscriptionIdGenerationFailed;
        const ctx = try requireStoreCtx(conn);

        var read_req = try self.store_service.prepareQueryRead(.{
            .request = ctx,
            .msg_id = msg_id,
            .allocator = self.allocator,
        }, req.table_index, req.fields, sub_id);
        errdefer read_req.deinit(self.allocator);

        // Register subscription synchronously before async read so notifications are not missed.
        // subscribe() clones the filter internally; read_req retains ownership.
        // Global (namespaced: false) tables store and notify under the global namespace;
        // keying by the session namespace here would never match a delta.
        const table = self.schema.tableByIndex(req.table_index) orelse return error.UnknownTable;
        _ = try self.subscription_engine.subscribe(
            if (table.namespaced) ctx.store_namespace_id else schema_system.global_namespace_id,
            req.table_index,
            read_req.filter,
            conn.id,
            sub_id,
            conn.loop_id,
        );
        errdefer self.subscription_engine.unsubscribe(conn.id, sub_id);

        try self.store_service.enqueueRead(read_req);
        return null;
    }

    fn handleStoreQuery(
        self: *MessageHandler,
        arena_allocator: std.mem.Allocator,
        conn: *Connection,
        msg_id: u64,
        message: []const u8,
    ) !?[]const u8 {
        const req = try wire_decode.extractStoreQueryFast(message, arena_allocator);

        const ctx = try requireStoreCtx(conn);

        try self.store_service.query(.{
            .request = ctx,
            .msg_id = msg_id,
            .allocator = self.allocator,
        }, req.table_index, req.fields);
        return null;
    }

    fn handleAuthRefresh(
        self: *MessageHandler,
        arena_allocator: std.mem.Allocator,
        conn: *Connection,
        msg_id: u64,
        message: []const u8,
    ) !?[]const u8 {
        const token = wire_decode.extractAuthRefreshFast(message) catch {
            self.sendServerDisconnectAndClose(conn, "AUTH_FAILED", "Invalid AuthRefresh message", 4001);
            return null;
        };

        const validator = self.jwt_validator orelse {
            self.sendServerDisconnectAndClose(conn, "AUTH_FAILED", "JWT validation not configured", 4001);
            return null;
        };

        var validated = validator.validateWithClaims(conn.allocator, token, self.session_claims_mapping.*) catch {
            self.sendServerDisconnectAndClose(conn, "AUTH_FAILED", "JWT validation failed", 4001);
            return null;
        };

        const sess = conn.session orelse {
            validated.deinit(conn.allocator);
            self.sendServerDisconnectAndClose(conn, "AUTH_FAILED", "No active session", 4001);
            return null;
        };

        if (!std.mem.eql(u8, validated.subject, sess.external_id)) {
            validated.deinit(conn.allocator);
            self.sendServerDisconnectAndClose(conn, "AUTH_FAILED", "Subject mismatch", 4001);
            return null;
        }

        const claims = validated.claims;
        const expires_at = validated.expires_at;
        validated.claims = .{};
        validated.deinit(conn.allocator);

        // Equal claims are the normal token rotation: update in place and keep
        // the connection. Changed claims alter authorization, so the client
        // must reconnect; every registration is re-authorized through the
        // existing paths on the new connection.
        const changed = !claimsEqual(&sess.claims, &claims);
        conn.updateSessionClaims(claims, expires_at);

        if (!changed) {
            return try wire_encode.encodeOkWithSession(arena_allocator, msg_id, conn.getSessionClaimsPtr());
        }

        // Changed claims must always end in the 4007 close, even when the
        // informational `ok` cannot be encoded.
        const ok = wire_encode.encodeOkWithSession(arena_allocator, msg_id, conn.getSessionClaimsPtr()) catch |err| blk: {
            std.log.warn("Connection {}: failed to encode refresh ok: {}", .{ conn.id, err });
            break :blk null;
        };
        if (ok) |bytes| {
            if (conn.send(bytes)) {
                if (self.metrics) |m| m.recordMessageSent(conn.loop_id);
            } else |err| {
                std.log.warn("Connection {}: dropped while sending refresh ok: {}", .{ conn.id, err });
            }
        }
        self.sendServerDisconnectAndClose(conn, "SESSION_CLAIMS_CHANGED", "Session claims changed; reconnect to re-authorize.", 4007);
        return null;
    }

    // === Presence message handlers ===

    fn handlePresenceSetNamespace(
        self: *MessageHandler,
        arena_allocator: std.mem.Allocator,
        conn: *Connection,
        msg_id: u64,
        message: []const u8,
    ) !?[]const u8 {
        const req = wire_decode.extractPresenceSetNamespaceFast(message) catch {
            return error.InvalidMessageFormat;
        };

        try rejectNamespaceSwitch(self.schema, conn, req.namespace);

        const external_user_id = try conn.dupeExternalUserId(arena_allocator);
        const scope_seq = try self.resetPresenceScopeAndClearSubscriptions(conn, req.namespace);
        errdefer _ = conn.resetScopeIfSeq(scope_seq, true);
        // The namespace change drains the queue, which can close this
        // connection; skip the success response in that case.
        if (!conn.isOpen()) return null;

        if (try self.store_service.tryResolveScopeCached(req.namespace, external_user_id)) |scope| {
            try authorization_evaluate.authorizeNamespace(
                arena_allocator,
                self.auth_config,
                req.namespace,
                scope.user_doc_id,
                external_user_id,
                conn.getSessionClaimsPtr(),
                true,
            );
            if (conn.setScopeIfSeq(scope_seq, scope.namespace_id, scope.user_doc_id, true)) {
                self.refreshScopeBinding(conn, true);
                return try wire_encode.encodeScopeSuccess(arena_allocator, msg_id, scope.user_doc_id);
            }
            return error.RequestSuperseded;
        }

        try self.store_service.enqueueResolveScope(conn.id, msg_id, conn.loop_id, scope_seq, req.namespace, external_user_id, true);
        return null;
    }

    fn handlePresenceSet(
        self: *MessageHandler,
        arena_allocator: std.mem.Allocator,
        conn: *Connection,
        msg_id: u64,
        message: []const u8,
    ) !?[]const u8 {
        const req = wire_decode.extractPresenceSetFast(message, arena_allocator) catch {
            return error.InvalidMessageFormat;
        };

        const ctx = try requirePresenceCtx(conn);

        try self.presence_service.setUser(
            .{ .request = ctx, .arena = arena_allocator },
            req.data,
        );

        return try wire_encode.encodeSuccess(arena_allocator, msg_id);
    }

    fn handlePresenceSetShared(
        self: *MessageHandler,
        arena_allocator: std.mem.Allocator,
        conn: *Connection,
        msg_id: u64,
        message: []const u8,
    ) !?[]const u8 {
        const req = wire_decode.extractPresenceSetSharedFast(message, arena_allocator) catch {
            return error.InvalidMessageFormat;
        };

        const ctx = try requirePresenceCtx(conn);

        try self.presence_service.setShared(
            .{ .request = ctx, .arena = arena_allocator },
            req.data,
        );

        return try wire_encode.encodeSuccess(arena_allocator, msg_id);
    }

    fn handlePresenceSubscribe(
        self: *MessageHandler,
        _: std.mem.Allocator,
        conn: *Connection,
        msg_id: u64,
        message: []const u8,
    ) !?[]const u8 {
        wire_decode.extractPresenceSubscribeFast(message) catch {
            return error.InvalidMessageFormat;
        };

        const ctx = try requirePresenceCtx(conn);

        self.presence_service.subscribeUser(
            .{ .request = ctx, .arena = self.allocator },
            msg_id,
        );
        return null;
    }

    fn handlePresenceUnsubscribe(
        self: *MessageHandler,
        arena_allocator: std.mem.Allocator,
        conn: *Connection,
        msg_id: u64,
        message: []const u8,
    ) !?[]const u8 {
        wire_decode.extractPresenceUnsubscribeFast(message) catch {
            return error.InvalidMessageFormat;
        };

        const ctx = try requirePresenceCtx(conn);

        self.presence_service.unsubscribeUser(
            .{ .request = ctx, .arena = arena_allocator },
        );
        return try wire_encode.encodeSuccess(arena_allocator, msg_id);
    }

    fn handlePresenceSubscribeShared(
        self: *MessageHandler,
        _: std.mem.Allocator,
        conn: *Connection,
        msg_id: u64,
        message: []const u8,
    ) !?[]const u8 {
        wire_decode.extractPresenceSubscribeSharedFast(message) catch {
            return error.InvalidMessageFormat;
        };

        const ctx = try requirePresenceCtx(conn);

        self.presence_service.subscribeShared(
            .{ .request = ctx, .arena = self.allocator },
            msg_id,
        );
        return null;
    }

    fn handlePresenceUnsubscribeShared(
        self: *MessageHandler,
        arena_allocator: std.mem.Allocator,
        conn: *Connection,
        msg_id: u64,
        message: []const u8,
    ) !?[]const u8 {
        wire_decode.extractPresenceUnsubscribeSharedFast(message) catch {
            return error.InvalidMessageFormat;
        };

        const ctx = try requirePresenceCtx(conn);

        self.presence_service.unsubscribeShared(
            .{ .request = ctx, .arena = arena_allocator },
        );
        return try wire_encode.encodeSuccess(arena_allocator, msg_id);
    }

    fn handlePresenceRemove(
        self: *MessageHandler,
        arena_allocator: std.mem.Allocator,
        conn: *Connection,
        msg_id: u64,
        message: []const u8,
    ) !?[]const u8 {
        wire_decode.extractPresenceRemoveFast(message) catch {
            return error.InvalidMessageFormat;
        };

        const ctx = try requirePresenceCtx(conn);

        self.presence_service.removeUser(
            .{ .request = ctx, .arena = arena_allocator },
        );
        return try wire_encode.encodeSuccess(arena_allocator, msg_id);
    }

    fn resetPresenceScopeAndClearSubscriptions(self: *MessageHandler, conn: *Connection, namespace: []const u8) !u64 {
        const namespace_owned = try conn.allocator.dupe(u8, namespace);
        var transferred = false;
        errdefer if (!transferred) conn.allocator.free(namespace_owned);

        // Capture old presence state before beginPresenceScopeResolutionLocked resets it
        const old_ns = conn.presence_namespace_id;
        const old_user = conn.user_doc_id;

        conn.beginPresenceScopeResolutionLocked(namespace_owned);
        transferred = true;
        const scope_seq = conn.presence_scope_seq;

        // Enqueue cleanup of old namespace presence to the dispatcher thread
        if (old_ns != connection_mod.unset_namespace_id) {
            self.presence_service.removeAllForConnection(old_ns, old_user, conn.id);
        }
        self.actions_service.invalidateScope(conn.id, .presence);
        // Drain queued forwards and superseded errors before the response.
        self.actions_service.drainOwningLoop(conn.id);

        return scope_seq;
    }

    // === Action message handlers ===

    fn handleActionCall(
        self: *MessageHandler,
        arena_allocator: std.mem.Allocator,
        conn: *Connection,
        msg_id: u64,
        message: []const u8,
    ) !?[]const u8 {
        const req = try wire_decode.extractActionCallFast(message, arena_allocator);
        const ctx = try requireActionCtx(conn);

        const outcome = try self.actions_service.call(ctx, msg_id, req.action_id, &req.params, req.timeoutMs);
        return switch (outcome) {
            .accepted => try wire_encode.encodeSuccess(arena_allocator, msg_id),
            .pending => null,
        };
    }

    fn handleActionRegister(
        self: *MessageHandler,
        arena_allocator: std.mem.Allocator,
        conn: *Connection,
        msg_id: u64,
        message: []const u8,
    ) !?[]const u8 {
        const req = try wire_decode.extractActionRegisterFast(message, arena_allocator);
        const action_ids = try actionIdList(arena_allocator, req.action_ids);

        try self.actions_service.register(try requireActionCtx(conn), action_ids, req.pattern);
        return try wire_encode.encodeSuccess(arena_allocator, msg_id);
    }

    fn handleActionUnregister(
        self: *MessageHandler,
        arena_allocator: std.mem.Allocator,
        conn: *Connection,
        msg_id: u64,
        message: []const u8,
    ) !?[]const u8 {
        const subject = (try requireActionCtx(conn)).external_user_id orelse return error.SessionNotReady;
        if (!authentication_subject.isService(subject)) return error.PermissionDenied;
        const req = try wire_decode.extractActionUnregisterFast(message, arena_allocator);
        const action_ids = if (req.action_ids) |payload| try actionIdList(arena_allocator, payload) else null;
        try self.actions_service.unregisterActions(conn.id, action_ids);
        // Deliver forwards already queued for this worker ahead of the `ok`.
        self.actions_service.drainOwningLoop(conn.id);
        if (!conn.isOpen()) return null;
        return try wire_encode.encodeSuccess(arena_allocator, msg_id);
    }

    fn actionIdList(arena_allocator: std.mem.Allocator, payload: msgpack.Payload) ![]u64 {
        if (payload != .arr) return error.InvalidPayload;
        const action_ids = try arena_allocator.alloc(u64, payload.arr.len);
        for (payload.arr, 0..) |item, i| {
            action_ids[i] = msgpack.extractPayloadUsize(item) orelse return error.InvalidPayload;
        }
        return action_ids;
    }

    fn handleActionReply(
        self: *MessageHandler,
        arena_allocator: std.mem.Allocator,
        conn: *Connection,
        msg_id: u64,
        message: []const u8,
    ) !?[]const u8 {
        _ = msg_id;
        const req = try wire_decode.extractActionReplyFast(message, arena_allocator);
        self.actions_service.onWorkerReply(conn.id, req.execId, req.ok, &req.payload, message);
        return null;
    }

    pub fn sendServerDisconnectAndClose(self: *MessageHandler, conn: *Connection, code: []const u8, msg: []const u8, close_code: u16) void {
        if (!conn.isOpen()) return;
        defer conn.end(close_code);
        const disconnect_msg = wire_encode.encodeServerDisconnect(self.allocator, code, msg) catch return;
        defer self.allocator.free(disconnect_msg);
        if (conn.send(disconnect_msg)) {
            if (self.metrics) |m| m.recordMessageSent(conn.loop_id);
        } else |err| {
            std.log.warn("Failed to send ServerDisconnect to connection {}: {}", .{ conn.id, err });
        }
    }
};

const HandlerFn = *const fn (*MessageHandler, std.mem.Allocator, *Connection, u64, []const u8) anyerror!?[]const u8;

fn wrap(comptime f: anytype) HandlerFn { // zwanzig-disable-line: unused-parameter
    return struct {
        fn call(self: *MessageHandler, arena: std.mem.Allocator, conn: *Connection, id: u64, msg: []const u8) anyerror!?[]const u8 {
            return try f(self, arena, conn, id, msg);
        }
    }.call;
}

fn encodeResolutionError(allocator: Allocator, msg_id: u64, err: anyerror) ?[]const u8 {
    return wire_encode.encodeError(allocator, msg_id, wire_errors.getWireError(err)) catch |enc_err| {
        std.log.err("applyResolutionOutcome: failed to encode error response: {}", .{enc_err});
        return null;
    };
}

fn isSecurityError(err: anyerror) bool {
    return switch (err) {
        error.MaxDepthExceeded,
        error.ArrayTooLarge,
        error.MapTooLarge,
        error.StringTooLong,
        error.BinDataLengthTooLong,
        error.ExtDataTooLarge,
        => true,
        else => false,
    };
}
