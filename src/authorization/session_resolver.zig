const std = @import("std");

const typed_doc_id = @import("../typed/doc_id.zig");
const authorization_evaluate = @import("evaluate.zig");
const ConnectionManager = @import("../connection/manager.zig").ConnectionManager;
const ResolutionApply = @import("../connection/send_queue.zig").ResolutionApply;
const ArenaHandle = @import("../memory/strategy.zig").ArenaHandle;
const MemoryStrategy = @import("../memory/strategy.zig").MemoryStrategy;

const Allocator = std.mem.Allocator;
const DocId = typed_doc_id.DocId;

pub const SessionResolver = struct {
    connection_manager: *ConnectionManager,
    memory_strategy: *MemoryStrategy,
    allocator: Allocator,

    pub const ResolutionOutcome = struct {
        conn_id: u64,
        loop_id: u8,
        apply: *ResolutionApply,
        arena: ArenaHandle,
    };

    pub fn init(
        self: *SessionResolver,
        allocator: Allocator,
        connection_manager: *ConnectionManager,
        memory_strategy: *MemoryStrategy,
    ) void {
        self.* = .{
            .connection_manager = connection_manager,
            .memory_strategy = memory_strategy,
            .allocator = allocator,
        };
    }

    pub fn hasConnection(self: *SessionResolver, conn_id: u64) bool {
        const conn = self.connection_manager.acquireConnection(conn_id) catch return false;
        if (conn.release()) self.memory_strategy.releaseConnection(conn);
        return true;
    }

    /// Runs on the write worker, inside the resolution transaction and
    /// before COMMIT (see `authorizeResolved`), so a denial rolls back the
    /// namespace/user inserts instead of leaving rows and cache entries
    /// behind. The connection is only read (claims, under `claims_lock`).
    pub fn authorizeResolved(
        self: *SessionResolver,
        allocator: Allocator,
        conn_id: u64,
        namespace: []const u8,
        user_doc_id: DocId,
        external_user_id: []const u8,
        is_presence: bool,
    ) !void {
        const conn = self.connection_manager.acquireConnection(conn_id) catch |err| {
            std.log.debug("Failed to acquire connection {} for session authorization: {}", .{ conn_id, err });
            // No connection to authorize against: refuse so the caller
            // rolls back instead of persisting an unauthenticated scope.
            return error.NamespaceUnauthorized;
        };
        defer if (conn.release()) self.memory_strategy.releaseConnection(conn);

        conn.lockClaims();
        defer conn.unlockClaims();
        try authorization_evaluate.authorizeNamespace(
            allocator,
            self.connection_manager.message_handler.auth_config,
            namespace,
            user_doc_id,
            external_user_id,
            conn.getSessionClaimsPtr(),
            is_presence,
        );
    }

    /// Runs on the write worker after DB resolution and authorization.
    /// Only packages the outcome; scope mutation and response encoding are
    /// deferred to the owning loop via the returned outcome.
    pub fn processResolution(
        self: *SessionResolver,
        conn_id: u64,
        msg_id: u64,
        loop_id: u8,
        scope_seq: u64,
        namespace_id: i64,
        user_doc_id: DocId,
        resolution_err: ?anyerror,
        is_presence: bool,
    ) ?ResolutionOutcome {
        const handle = self.memory_strategy.acquireArenaDeferred() catch |arena_err| {
            std.log.err("SessionResolver acquireArenaDeferred failed: {}", .{arena_err});
            return null;
        };
        // Always release the producer's reference unconditionally.
        // retain() before each return adds exactly one consumer reference.
        // Net: consumer holds refcount=1; entry.deinit() drops it to 0 → arena returned to pool.
        defer handle.release();

        const outcome_err = resolution_err;
        // Only authorization produces NamespaceUnauthorized; DB errors keep
        // the pending scope for the next attempt, as before.
        var reset_on_error = false;
        if (resolution_err) |err| {
            if (err == error.NamespaceUnauthorized) reset_on_error = true;
        }

        const apply = handle.allocator().create(ResolutionApply) catch |alloc_err| {
            std.log.err("SessionResolver failed to allocate resolution outcome: {}", .{alloc_err});
            return null;
        };
        apply.* = .{
            .msg_id = msg_id,
            .scope_seq = scope_seq,
            .namespace_id = namespace_id,
            .user_doc_id = user_doc_id,
            .is_presence = is_presence,
            .err = outcome_err,
            .reset_on_error = reset_on_error,
        };
        handle.retain();
        return .{
            .conn_id = conn_id,
            .loop_id = loop_id,
            .apply = apply,
            .arena = handle,
        };
    }
};
