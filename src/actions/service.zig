const std = @import("std");

const authentication_subject = @import("../authentication/subject.zig");
const authorization_actions = @import("../authorization/actions.zig");
const authorization_pattern = @import("../authorization/pattern.zig");
const auth_types = @import("../authorization/types.zig");
const connection_manager_mod = @import("../connection/manager.zig");
const msgpack = @import("../msgpack_utils.zig");
const schema_constraints = @import("../schema/constraints.zig");
const schema_types = @import("../schema/types.zig");
const typed_codec = @import("../typed/codec.zig");
const uws_timer = @import("../uws_timer.zig");
const wire_encode = @import("../wire/encode.zig");
const wire_errors = @import("../wire/errors.zig");
const RequestContext = @import("../connection/request_context.zig").RequestContext;
const c = @import("../uwebsockets_wrapper.zig").c;

const Allocator = std.mem.Allocator;
const ConnectionManager = connection_manager_mod.ConnectionManager;
const Payload = msgpack.Payload;
const ActionField = schema_types.ActionField;
const ActionScope = schema_types.ActionScope;
const Schema = schema_types.Schema;

/// Default server-owned deadline for synchronous action replies (wire-protocol.md).
pub const default_timeout_ms: u64 = 10_000;
/// Client `timeoutMs` may only shorten the deadline; values above this clamp.
const max_pending_per_connection: usize = 256;
/// Staged bursts at or below this capacity keep their buffer across flushes;
/// larger buffers are released after the frame is sent.
const max_retained_staging_capacity: usize = 64 * 1024;
const sweep_interval_ms: u32 = 500;
/// Distinct namespace patterns one connection may register.
const max_patterns_per_connection: usize = 64;

pub const CallOutcome = enum {
    /// Async action admitted to the forward path; caller already got `ok`.
    accepted,
    /// Sync action forwarded; caller response is deferred to `resolveReply`.
    pending,
};

pub const RegistryKey = struct {
    scope: ActionScope,
    namespace_id: i64,
    action_id: u32,
};

const Bucket = struct {
    workers: std.ArrayList(u64) = .empty,
    next: usize = 0,
};

/// One connection's registration of an action for a namespace pattern.
const PatternWorker = struct {
    conn_id: u64,
    pattern: []u8,
    segments: []auth_types.PatternSegment,

    fn deinit(self: PatternWorker, allocator: Allocator) void {
        allocator.free(self.pattern);
        for (self.segments) |seg| seg.deinit(allocator);
        allocator.free(self.segments);
    }
};

/// Event-loop-staged async forwards for one worker connection. Bytes are
/// complete msgpack messages concatenated in call order; one flush sends the
/// whole buffer as a single frame.
const StagedForwards = struct {
    bytes: std.ArrayList(u8) = .empty,
};

const PendingCall = struct {
    caller_conn_id: u64,
    worker_conn_id: u64,
    req_id: u64,
    action_id: u32,
    scope: ActionScope,
    deadline_ns: i96,
};

const ScopeInfo = struct {
    namespace: []const u8,
    namespace_id: i64,
};

/// Event-loop-only worker registry, round-robin router, and sync-call pending table.
/// No mutex: every entry point runs on the uWS event loop (ADR-022).
pub const ActionsService = struct {
    allocator: Allocator,
    io: std.Io,
    schema: *const Schema,
    auth_config: *const auth_types.AuthConfig,
    connection_manager: ?*ConnectionManager = null,
    registry: std.AutoHashMapUnmanaged(RegistryKey, Bucket) = .{},
    /// Pattern registrations by action id; consulted only when `registry`
    /// has no worker for the call's exact key.
    pattern_registry: std.AutoHashMapUnmanaged(u32, std.ArrayList(PatternWorker)) = .{},
    pending: std.AutoHashMapUnmanaged(u64, PendingCall) = .{},
    pending_counts: std.AutoHashMapUnmanaged(u64, usize) = .{},
    outbox: std.AutoHashMapUnmanaged(u64, StagedForwards) = .{},
    next_exec_id: u64 = 1,
    sweep_timer: ?*c.struct_us_timer_t = null,
    /// Fast check for notifyPostHandler: false means the outbox is definitely empty.
    has_staged: std.atomic.Value(bool) = .init(false),
    /// Serializes access from the reactors. The service is low-rate; all
    /// external entry points take this lock at the call site.
    mutex: std.Io.Mutex = .init,

    pub fn init(
        allocator: Allocator,
        io: std.Io,
        schema: *const Schema,
        auth_config: *const auth_types.AuthConfig,
    ) ActionsService {
        return .{
            .allocator = allocator,
            .io = io,
            .schema = schema,
            .auth_config = auth_config,
        };
    }

    pub fn setConnectionManager(self: *ActionsService, connection_manager: *ConnectionManager) void {
        self.connection_manager = connection_manager;
    }
    pub fn lock(self: *ActionsService) void {
        self.mutex.lockUncancelable(self.io);
    }
    pub fn unlock(self: *ActionsService) void {
        self.mutex.unlock(self.io);
    }
    pub fn hasStaged(self: *const ActionsService) bool {
        return self.has_staged.load(.acquire);
    }

    pub fn deinit(self: *ActionsService) void {
        self.stopSweepTimer();
        var out_it = self.outbox.valueIterator();
        while (out_it.next()) |staged| staged.bytes.deinit(self.allocator);
        self.outbox.deinit(self.allocator);
        var it = self.registry.valueIterator();
        while (it.next()) |bucket| bucket.workers.deinit(self.allocator);
        self.registry.deinit(self.allocator);
        var pattern_it = self.pattern_registry.valueIterator();
        while (pattern_it.next()) |list| {
            for (list.items) |entry| entry.deinit(self.allocator);
            list.deinit(self.allocator);
        }
        self.pattern_registry.deinit(self.allocator);
        self.pending.deinit(self.allocator);
        self.pending_counts.deinit(self.allocator);
    }

    pub fn startSweepTimer(self: *ActionsService, loop: *c.struct_us_loop_t) !void {
        self.sweep_timer = try uws_timer.startTimer(
            ActionsService,
            self,
            loop,
            sweepTimerCallback,
            sweep_interval_ms,
            sweep_interval_ms,
        );
    }

    pub fn stopSweepTimer(self: *ActionsService) void {
        uws_timer.stopTimer(&self.sweep_timer);
    }

    fn sweepTimerCallback(t: ?*c.struct_us_timer_t) callconv(.c) void {
        const timer = t orelse return;
        const self = uws_timer.extractPtr(ActionsService, timer);
        self.lock();
        defer self.unlock();
        self.sweepDeadlines();
    }

    // === Registration ===

    /// Register action ids for the connection's bound namespace, or for every
    /// namespace matching `pattern`. Only service sessions may register, and
    /// the whole message is validated before any registration changes.
    pub fn register(self: *ActionsService, ctx: RequestContext, action_ids: []const u64, pattern: ?[]const u8) !void {
        const subject = ctx.external_user_id orelse return error.SessionNotReady;
        if (!authentication_subject.isService(subject)) return error.PermissionDenied;
        if (pattern) |value| return self.registerPattern(ctx.conn_id, action_ids, value);

        var keys = std.ArrayList(RegistryKey).empty;
        defer keys.deinit(self.allocator);

        for (action_ids) |action_id_raw| {
            const action_id = try self.knownActionId(action_id_raw);
            const action = self.schema.actionByIndex(action_id) orelse return error.UnknownAction;
            const info = scopeInfo(ctx, action.scope) orelse return error.SessionNotReady;
            try keys.append(self.allocator, .{
                .scope = action.scope,
                .namespace_id = info.namespace_id,
                .action_id = action_id,
            });
        }

        for (keys.items) |key| {
            const gop = try self.registry.getOrPut(self.allocator, key);
            if (!gop.found_existing) gop.value_ptr.* = .{};
            if (std.mem.indexOfScalar(u64, gop.value_ptr.workers.items, ctx.conn_id) == null) {
                try gop.value_ptr.workers.append(self.allocator, ctx.conn_id);
            }
        }
    }

    fn registerPattern(self: *ActionsService, conn_id: u64, action_ids: []const u64, pattern: []const u8) !void {
        const ids = try self.allocator.alloc(u32, action_ids.len);
        defer self.allocator.free(ids);
        for (action_ids, ids) |raw, *id| id.* = try self.knownActionId(raw);

        const probe = authorization_pattern.parsePattern(self.allocator, pattern) catch |err| {
            return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidMessageFormat;
        };
        freeSegments(self.allocator, probe);

        var patterns = std.StringHashMapUnmanaged(void){};
        defer patterns.deinit(self.allocator);
        var it = self.pattern_registry.valueIterator();
        while (it.next()) |list| {
            for (list.items) |entry| {
                if (entry.conn_id == conn_id) try patterns.put(self.allocator, entry.pattern, {});
            }
        }
        if (!patterns.contains(pattern) and patterns.count() >= max_patterns_per_connection) return error.TooManyPatterns;

        for (ids) |action_id| {
            const gop = try self.pattern_registry.getOrPut(self.allocator, action_id);
            if (!gop.found_existing) gop.value_ptr.* = .empty;
            const exists = for (gop.value_ptr.items) |entry| {
                if (entry.conn_id == conn_id and std.mem.eql(u8, entry.pattern, pattern)) break true;
            } else false;
            if (exists) continue;

            const pattern_copy = try self.allocator.dupe(u8, pattern);
            errdefer self.allocator.free(pattern_copy);
            const segments = try authorization_pattern.parsePattern(self.allocator, pattern);
            errdefer freeSegments(self.allocator, segments);
            try gop.value_ptr.append(self.allocator, .{ .conn_id = conn_id, .pattern = pattern_copy, .segments = segments });
        }
    }

    fn knownActionId(self: *ActionsService, raw: u64) !u32 {
        if (raw > std.math.maxInt(u32)) return error.UnknownAction;
        const action_id: u32 = @intCast(raw);
        _ = self.schema.actionByIndex(action_id) orelse return error.UnknownAction;
        return action_id;
    }

    /// Stop forwards for the listed actions, exact and pattern, or for every
    /// action when `null`. Staged async forwards were admitted while
    /// registered, so they are flushed first; the caller drains the owning
    /// loop before answering so no forward follows the `ok`.
    pub fn unregisterActions(self: *ActionsService, conn_id: u64, action_ids: ?[]const u64) !void {
        if (action_ids) |ids| {
            for (ids) |raw| _ = try self.knownActionId(raw);
        }
        self.flushWorker(conn_id);
        var it = self.registry.iterator();
        while (it.next()) |entry| {
            if (!listsAction(action_ids, entry.key_ptr.action_id)) continue;
            removeWorker(entry.value_ptr, conn_id);
        }
        self.pruneEmptyBuckets();
        self.removePatternWorkers(conn_id, action_ids);
    }

    fn removePatternWorkers(self: *ActionsService, conn_id: u64, action_ids: ?[]const u64) void {
        var it = self.pattern_registry.iterator();
        while (it.next()) |entry| {
            if (!listsAction(action_ids, entry.key_ptr.*)) continue;
            const list = entry.value_ptr;
            var i: usize = 0;
            while (i < list.items.len) {
                if (list.items[i].conn_id == conn_id) {
                    list.swapRemove(i).deinit(self.allocator);
                } else {
                    i += 1;
                }
            }
        }
    }

    /// Remove all of a connection's registrations, optionally scoped.
    pub fn unregister(self: *ActionsService, conn_id: u64, scope_filter: ?ActionScope) void {
        var it = self.registry.iterator();
        while (it.next()) |entry| {
            if (scope_filter) |scope| {
                if (entry.key_ptr.scope != scope) continue;
            }
            removeWorker(entry.value_ptr, conn_id);
        }
        self.pruneEmptyBuckets();
    }

    fn pruneEmptyBuckets(self: *ActionsService) void {
        var empty_keys = std.ArrayList(RegistryKey).empty;
        defer empty_keys.deinit(self.allocator);

        var it = self.registry.iterator();
        while (it.next()) |entry| {
            if (entry.value_ptr.workers.items.len == 0) {
                empty_keys.append(self.allocator, entry.key_ptr.*) catch return;
            }
        }
        for (empty_keys.items) |key| {
            if (self.registry.fetchRemove(key)) |kv| {
                var bucket = kv.value;
                bucket.workers.deinit(self.allocator);
            }
        }
    }

    // === Calls ===

    /// Authorize, validate, and forward one `ActionCall`.
    /// `params` is the decoded sparse field array payload from the caller frame.
    pub fn call(
        self: *ActionsService,
        ctx: RequestContext,
        req_id: u64,
        action_id: u64,
        params: *const Payload,
        client_timeout_ms: ?u64,
    ) !CallOutcome {
        if (action_id > std.math.maxInt(u32)) return error.UnknownAction;
        const action = self.schema.actionByIndex(@intCast(action_id)) orelse return error.UnknownAction;
        const info = scopeInfo(ctx, action.scope) orelse return error.SessionNotReady;

        try authorization_actions.authorizeActionInvoke(
            self.allocator,
            self.auth_config,
            action,
            info.namespace,
            ctx.user_doc_id,
            ctx.external_user_id,
            ctx.session_claims,
            params,
        );
        try validatePayload(self.allocator, action.params, params);

        const key = RegistryKey{
            .scope = action.scope,
            .namespace_id = info.namespace_id,
            .action_id = @intCast(action_id),
        };
        const worker_conn_id = self.pickWorker(key) orelse
            self.pickPatternWorker(key.action_id, info.namespace) orelse
            return error.NoActionWorker;

        const exec_id = self.next_exec_id;
        self.next_exec_id +%= 1;

        const forward = try wire_encode.encodeActionForward(
            self.allocator,
            exec_id,
            ctx.user_doc_id,
            action_id,
            params,
            action.claims,
            ctx.session_claims,
            info.namespace,
        );
        defer self.allocator.free(forward);

        if (!action.isSync()) {
            try self.stageForward(worker_conn_id, forward);
            return .accepted;
        }

        const deadline_ms = if (client_timeout_ms) |t| @min(t, default_timeout_ms) else default_timeout_ms;
        try self.addPending(exec_id, .{
            .caller_conn_id = ctx.conn_id,
            .worker_conn_id = worker_conn_id,
            .req_id = req_id,
            .action_id = @intCast(action_id),
            .scope = action.scope,
            .deadline_ns = nowNs(self.io) + @as(i96, deadline_ms) * std.time.ns_per_ms,
        });
        // Preserve per-worker admission order: staged async forwards reach the
        // worker before this direct sync forward.
        self.flushWorker(worker_conn_id);
        self.sendTo(worker_conn_id, forward);
        return .pending;
    }

    // === Staged async forwards ===

    /// Append a complete forward to the worker's staging buffer. The buffer is
    /// flushed as one concatenated frame at the end of the event-loop iteration.
    fn stageForward(self: *ActionsService, worker_conn_id: u64, bytes: []const u8) !void {
        const gop = try self.outbox.getOrPut(self.allocator, worker_conn_id);
        if (!gop.found_existing) gop.value_ptr.* = .{};
        try gop.value_ptr.bytes.appendSlice(self.allocator, bytes);
        self.has_staged.store(true, .release);
    }

    /// Send one concatenated frame per worker that has staged async forwards.
    /// Event-loop only. Per-worker order is preserved; cross-worker order is not
    /// defined.
    pub fn flushOutbox(self: *ActionsService) void {
        var it = self.outbox.iterator();
        while (it.next()) |entry| self.flushStaged(entry.key_ptr.*, entry.value_ptr);
        self.has_staged.store(false, .release);
    }

    /// Flush one worker's staged forwards. Used before a scope-change response
    /// and before a direct sync forward so accepted forwards precede them.
    pub fn flushWorker(self: *ActionsService, conn_id: u64) void {
        const staged = self.outbox.getPtr(conn_id) orelse return;
        self.flushStaged(conn_id, staged);
    }

    fn flushStaged(self: *ActionsService, conn_id: u64, staged: *StagedForwards) void {
        if (staged.bytes.items.len == 0) return;
        self.sendTo(conn_id, staged.bytes.items);
        staged.bytes.clearRetainingCapacity();
        // Normal bursts retain their buffer; a pathological burst releases
        // capacity after the frame is on the wire.
        if (staged.bytes.capacity > max_retained_staging_capacity) {
            staged.bytes.deinit(self.allocator);
            staged.bytes = .empty;
        }
    }

    /// Discard a worker's staged forwards. At-most-once delivery makes dropping
    /// on disconnect correct: nothing is retried or persisted.
    fn dropStaged(self: *ActionsService, conn_id: u64) void {
        const kv = self.outbox.fetchRemove(conn_id) orelse return;
        var staged = kv.value;
        staged.bytes.deinit(self.allocator);
    }

    /// Round-robin worker selection. Returns null when no worker is registered.
    pub fn pickWorker(self: *ActionsService, key: RegistryKey) ?u64 {
        const bucket = self.registry.getPtr(key) orelse return null;
        if (bucket.workers.items.len == 0) return null;
        const idx = bucket.next % bucket.workers.items.len;
        bucket.next = (idx + 1) % bucket.workers.items.len;
        return bucket.workers.items[idx];
    }

    /// Rendezvous choice among pattern registrations matching `namespace`:
    /// the highest hash of (connection, namespace) wins, so a namespace stays
    /// on one connection and a membership change moves only that share.
    pub fn pickPatternWorker(self: *ActionsService, action_id: u32, namespace: []const u8) ?u64 {
        const list = self.pattern_registry.get(action_id) orelse return null;
        var best: ?u64 = null;
        var best_weight: u64 = 0;
        for (list.items) |entry| {
            if (!authorization_pattern.matchesNamespace(entry.segments, namespace)) continue;
            const weight = std.hash.Wyhash.hash(entry.conn_id, namespace);
            const wins = if (best) |current|
                weight > best_weight or (weight == best_weight and entry.conn_id < current)
            else
                true;
            if (wins) {
                best = entry.conn_id;
                best_weight = weight;
            }
        }
        return best;
    }

    fn addPending(self: *ActionsService, exec_id: u64, call_state: PendingCall) !void {
        const count = try self.pending_counts.getOrPut(self.allocator, call_state.caller_conn_id);
        if (!count.found_existing) count.value_ptr.* = 0;
        if (count.value_ptr.* >= max_pending_per_connection) {
            if (!count.found_existing) _ = self.pending_counts.remove(call_state.caller_conn_id);
            return error.RateLimited;
        }
        try self.pending.put(self.allocator, exec_id, call_state);
        count.value_ptr.* += 1;
    }

    fn removePending(self: *ActionsService, exec_id: u64) ?PendingCall {
        const kv = self.pending.fetchRemove(exec_id) orelse return null;
        if (self.pending_counts.getPtr(kv.value.caller_conn_id)) |count| {
            if (count.* > 0) count.* -= 1;
            if (count.* == 0) _ = self.pending_counts.remove(kv.value.caller_conn_id);
        }
        return kv.value;
    }

    // === Replies ===

    /// Resolve a worker reply. Unknown, foreign, or async exec ids are discarded.
    pub fn resolveReply(self: *ActionsService, worker_conn_id: u64, exec_id: u64, ok: bool, payload: *const Payload) void {
        const pending = self.pending.get(exec_id) orelse return;
        if (pending.worker_conn_id != worker_conn_id) return;
        if (pending.deadline_ns <= nowNs(self.io)) {
            _ = self.removePending(exec_id);
            self.sendError(pending.caller_conn_id, pending.req_id, wire_errors.getWireError(error.ActionTimeout));
            return;
        }
        const action = self.schema.actionByIndex(pending.action_id) orelse {
            _ = self.removePending(exec_id);
            return;
        };

        if (ok) {
            const returns = action.returns orelse {
                _ = self.removePending(exec_id);
                return;
            };
            validatePayload(self.allocator, returns, payload) catch {
                _ = self.removePending(exec_id);
                self.sendError(pending.caller_conn_id, pending.req_id, wire_errors.getWireError(error.SchemaValidationFailed));
                return;
            };
            _ = self.removePending(exec_id);
            const bytes = wire_encode.encodeActionOkWithValue(self.allocator, pending.req_id, payload) catch |err| {
                std.log.err("actions: failed to encode sync reply: {}", .{err});
                return;
            };
            defer self.allocator.free(bytes);
            self.sendTo(pending.caller_conn_id, bytes);
            return;
        }

        _ = self.removePending(exec_id);
        const err_pair = errorPair(payload) orelse {
            self.sendError(pending.caller_conn_id, pending.req_id, wire_errors.getWireError(error.InternalError));
            return;
        };
        self.sendErrorStrings(pending.caller_conn_id, pending.req_id, err_pair.code, err_pair.message);
    }

    // === Lifecycle ===

    /// Caller disconnect drops its pending calls; worker disconnect fails the
    /// calls it was processing and removes its registrations.
    pub fn removeAllForConnection(self: *ActionsService, conn_id: u64) void {
        self.dropStaged(conn_id);
        self.unregister(conn_id, null);
        self.removePatternWorkers(conn_id, null);

        var caller_exec_ids = std.ArrayList(u64).empty;
        defer caller_exec_ids.deinit(self.allocator);
        var worker_exec_ids = std.ArrayList(u64).empty;
        defer worker_exec_ids.deinit(self.allocator);

        var it = self.pending.iterator();
        while (it.next()) |entry| {
            if (entry.value_ptr.caller_conn_id == conn_id) {
                caller_exec_ids.append(self.allocator, entry.key_ptr.*) catch return;
            } else if (entry.value_ptr.worker_conn_id == conn_id) {
                worker_exec_ids.append(self.allocator, entry.key_ptr.*) catch return;
            }
        }

        for (caller_exec_ids.items) |exec_id| _ = self.removePending(exec_id);
        const now = nowNs(self.io);
        for (worker_exec_ids.items) |exec_id| {
            const pending = self.removePending(exec_id) orelse continue;
            // Past its deadline the call already timed out; the sweep just has not run.
            const err = if (pending.deadline_ns <= now) error.ActionTimeout else error.WorkerDisconnected;
            self.sendError(pending.caller_conn_id, pending.req_id, wire_errors.getWireError(err));
        }
    }

    /// Bound-scope namespace change: drop registrations for that scope and
    /// reject the connection's pending calls in that scope.
    pub fn invalidateScope(self: *ActionsService, conn_id: u64, scope: ActionScope) void {
        // Staged forwards were accepted under the old scope; deliver them
        // before the scope-change response for this connection.
        self.flushWorker(conn_id);
        self.unregister(conn_id, scope);

        var exec_ids = std.ArrayList(u64).empty;
        defer exec_ids.deinit(self.allocator);
        var it = self.pending.iterator();
        while (it.next()) |entry| {
            if (entry.value_ptr.caller_conn_id == conn_id and entry.value_ptr.scope == scope) {
                exec_ids.append(self.allocator, entry.key_ptr.*) catch return;
            }
        }

        for (exec_ids.items) |exec_id| {
            const pending = self.removePending(exec_id) orelse continue;
            self.sendError(pending.caller_conn_id, pending.req_id, wire_errors.getWireError(error.RequestSuperseded));
        }
    }

    /// Deliver frames already queued for the connection's reactor. Must be
    /// called without this service's mutex held; used after invalidateScope so
    /// the flushed forwards and superseded errors it queued precede the
    /// scope-change response the handler sends.
    pub fn drainOwningLoop(self: *ActionsService, conn_id: u64) void {
        if (self.connection_manager) |cm| cm.drainOwningLoop(conn_id);
    }

    /// Reject sync calls whose deadline expired. The worker may still execute.
    pub fn sweepDeadlines(self: *ActionsService) void {
        self.sweepDeadlinesAt(nowNs(self.io));
    }

    pub fn sweepDeadlinesAt(self: *ActionsService, now_ns: i96) void {
        var expired = std.ArrayList(u64).empty;
        defer expired.deinit(self.allocator);

        var it = self.pending.iterator();
        while (it.next()) |entry| {
            if (entry.value_ptr.deadline_ns <= now_ns) {
                expired.append(self.allocator, entry.key_ptr.*) catch return;
            }
        }

        for (expired.items) |exec_id| {
            const pending = self.removePending(exec_id) orelse continue;
            self.sendError(pending.caller_conn_id, pending.req_id, wire_errors.getWireError(error.ActionTimeout));
        }
    }

    // === Helpers ===

    fn sendTo(self: *ActionsService, conn_id: u64, bytes: []const u8) void {
        const cm = self.connection_manager orelse return;
        cm.sendToConnection(conn_id, bytes);
    }

    fn sendError(self: *ActionsService, conn_id: u64, req_id: u64, wire_err: wire_errors.WireError) void {
        const bytes = wire_encode.encodeError(self.allocator, req_id, wire_err) catch |err| {
            std.log.err("actions: failed to encode error response: {}", .{err});
            return;
        };
        defer self.allocator.free(bytes);
        self.sendTo(conn_id, bytes);
    }

    fn sendErrorStrings(self: *ActionsService, conn_id: u64, req_id: u64, code: []const u8, message: []const u8) void {
        const bytes = wire_encode.encodeErrorWithStrings(self.allocator, req_id, code, message) catch |err| {
            std.log.err("actions: failed to encode worker error response: {}", .{err});
            return;
        };
        defer self.allocator.free(bytes);
        self.sendTo(conn_id, bytes);
    }
};

fn nowNs(io: std.Io) i96 {
    return std.Io.Clock.awake.now(io).toNanoseconds();
}

fn scopeInfo(ctx: RequestContext, scope: ActionScope) ?ScopeInfo {
    return switch (scope) {
        .store => if (ctx.store_namespace) |namespace|
            .{ .namespace = namespace, .namespace_id = ctx.store_namespace_id }
        else
            null,
        .presence => if (ctx.presence_namespace) |namespace|
            .{ .namespace = namespace, .namespace_id = ctx.presence_namespace_id }
        else
            null,
    };
}

fn freeSegments(allocator: Allocator, segments: []auth_types.PatternSegment) void {
    for (segments) |seg| seg.deinit(allocator);
    allocator.free(segments);
}

/// `null` lists every action.
fn listsAction(action_ids: ?[]const u64, action_id: u32) bool {
    const ids = action_ids orelse return true;
    return std.mem.indexOfScalar(u64, ids, action_id) != null;
}

fn removeWorker(bucket: *Bucket, conn_id: u64) void {
    var i: usize = 0;
    while (i < bucket.workers.items.len) {
        if (bucket.workers.items[i] == conn_id) {
            _ = bucket.workers.swapRemove(i);
        } else {
            i += 1;
        }
    }
    if (bucket.workers.items.len == 0) bucket.next = 0;
}

const ErrorPair = struct {
    code: []const u8,
    message: []const u8,
};

fn errorPair(payload: *const Payload) ?ErrorPair {
    if (payload.* != .arr or payload.arr.len != 2) return null;
    if (payload.arr[0] != .str or payload.arr[1] != .str) return null;
    return .{ .code = payload.arr[0].str.value(), .message = payload.arr[1].str.value() };
}

/// Validate a params/returns sparse field array against flattened action fields.
/// Every field flagged `required` must be present and non-nil.
pub fn validatePayload(allocator: Allocator, fields: []const ActionField, payload: *const Payload) !void {
    if (payload.* != .arr) return error.SchemaValidationFailed;
    if (payload.arr.len % 2 != 0) return error.SchemaValidationFailed;

    const seen = try allocator.alloc(bool, fields.len);
    defer allocator.free(seen);
    @memset(seen, false);

    var i: usize = 0;
    while (i < payload.arr.len) : (i += 2) {
        const field_index = msgpack.extractPayloadUsize(payload.arr[i]) orelse return error.SchemaValidationFailed;
        if (field_index >= fields.len) return error.SchemaValidationFailed;

        const field = fields[field_index];
        const value = payload.arr[i + 1];
        if (value == .nil) {
            if (field.required) return error.SchemaValidationFailed;
            seen[field_index] = true;
            continue;
        }
        try validateField(allocator, field, value);
        seen[field_index] = true;
    }

    for (fields, seen) |field, was_seen| {
        if (field.required and !was_seen) return error.SchemaValidationFailed;
    }
}

fn validateField(allocator: Allocator, field: ActionField, value: Payload) !void {
    try typed_codec.validateValue(field.declared_type, value);
    if (field.declared_type == .array) {
        const items_type = field.items_type orelse return error.TypeMismatch;
        for (value.arr) |item| {
            // Actions reject nested arrays/objects as array elements.
            if (item == .arr or item == .map) return error.InvalidArrayElement;
            try typed_codec.validateValue(items_type, item);
        }
    }
    if (field.constraints) |constraints| {
        try schema_constraints.validate(constraints, field.declared_type, value, allocator);
    }
}
