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

    /// Runs on the write worker. DB resolution already happened; namespace
    /// authorization also runs here so the event loop never blocks on it.
    /// The connection is only read (claims, under `claims_lock`); scope
    /// mutation and response encoding are deferred to the owning loop via
    /// the returned outcome.
    pub fn processResolution(
        self: *SessionResolver,
        conn_id: u64,
        msg_id: u64,
        loop_id: u8,
        scope_seq: u64,
        namespace: []const u8,
        external_user_id: []const u8,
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

        var outcome_err = resolution_err;
        var reset_on_error = false;
        if (resolution_err == null) {
            const conn = self.connection_manager.acquireConnection(conn_id) catch |err| {
                std.log.debug("Failed to acquire connection {} for session resolution: {}", .{ conn_id, err });
                return null;
            };
            defer if (conn.release()) self.memory_strategy.releaseConnection(conn);

            conn.lockClaims();
            const auth_result = authorization_evaluate.authorizeNamespace(
                handle.allocator(),
                self.connection_manager.message_handler.auth_config,
                namespace,
                user_doc_id,
                external_user_id,
                conn.getSessionClaimsPtr(),
                is_presence,
            );
            conn.unlockClaims();
            if (auth_result) |_| {} else |err| {
                outcome_err = err;
                reset_on_error = true;
            }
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
