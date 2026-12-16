const builtin = @import("builtin");
const std = @import("std");

const typed_doc_id = @import("../typed/doc_id.zig");
const typed = @import("../typed/types.zig");
const uws = @import("../uwebsockets_wrapper.zig");
const request_context = @import("request_context.zig");
const Session = @import("../authentication/session.zig").Session;

const Allocator = std.mem.Allocator;
const WebSocket = uws.WebSocket;
pub const unset_namespace_id: i64 = request_context.unset_namespace_id;

const empty_claims: std.StringHashMapUnmanaged(typed.Value) = .{};

pub const Connection = struct {
    allocator: Allocator,
    id: u64,
    /// Owning event loop. Immutable after activate().
    loop_id: u8,
    session: ?Session,
    /// Guards wholesale `session` replacement (set/refresh/teardown on the
    /// owning loop) against the write worker borrowing its claims map during
    /// namespace authorization. Held only for the µs-long authorization;
    /// hot request paths never take it.
    claims_lock: std.atomic.Value(bool) = .init(false),
    namespace_id: i64,
    store_namespace: ?[]const u8,
    pending_store_namespace: ?[]const u8,
    user_doc_id: typed_doc_id.DocId,
    store_ready: bool,
    scope_seq: u64,
    presence_namespace: ?[]const u8,
    pending_presence_namespace: ?[]const u8,
    presence_namespace_id: i64,
    presence_ready: bool,
    presence_scope_seq: u64,
    subscription_ids: std.ArrayList(u64),
    next_subscription_id: u64,
    ws: WebSocket,
    ref_count: std.atomic.Value(usize),
    created_at: i64,
    request_tokens: u64,
    last_request_time: ?i64,
    ping_tokens: u64,
    last_ping_time: ?i64,
    token_expiry_notified: bool,

    pub fn initPool(self: *Connection, allocator: Allocator) void {
        self.allocator = allocator;
        self.session = null;
        self.claims_lock.store(false, .release);
        self.namespace_id = unset_namespace_id;
        self.store_namespace = null;
        self.pending_store_namespace = null;
        self.user_doc_id = typed_doc_id.zero;
        self.store_ready = false;
        self.scope_seq = 0;
        self.presence_namespace = null;
        self.pending_presence_namespace = null;
        self.presence_namespace_id = unset_namespace_id;
        self.presence_ready = false;
        self.presence_scope_seq = 0;
        self.subscription_ids = .empty;
        self.next_subscription_id = 1;
        self.loop_id = 0;
        self.ref_count = std.atomic.Value(usize).init(0);
    }

    /// Activate a pooled connection for a new client session.
    pub fn activate(self: *Connection, io: std.Io, id: u64, ws: WebSocket) void {
        self.resetSessionLocked();
        self.id = id;
        self.loop_id = ws.loop_id;
        self.ws = ws;
        self.ref_count.store(1, .release);
        self.created_at = std.Io.Clock.real.now(io).toSeconds();
        self.request_tokens = 0;
        self.last_request_time = null;
        self.ping_tokens = 0;
        self.last_ping_time = null;
        self.token_expiry_notified = false;
    }

    pub fn lockClaims(self: *Connection) void {
        while (self.claims_lock.cmpxchgWeak(false, true, .acquire, .monotonic) != null) {
            std.atomic.spinLoopHint();
        }
    }

    pub fn unlockClaims(self: *Connection) void {
        self.claims_lock.store(false, .release);
    }

    pub fn resetSessionLocked(self: *Connection) void {
        self.lockClaims();
        defer self.unlockClaims();
        if (self.session) |*sess| sess.deinit(self.allocator);
        self.session = null;
        self.token_expiry_notified = false;
        self.resetStoreScopeLocked();
        self.resetPresenceScopeLocked();
        self.user_doc_id = typed_doc_id.zero;
        self.subscription_ids.clearRetainingCapacity();
        self.next_subscription_id = 1;
    }

    pub fn setSession(self: *Connection, sess: Session) void {
        self.lockClaims();
        defer self.unlockClaims();
        if (self.session) |*old| {
            old.deinit(self.allocator);
        }
        self.session = sess;
        self.token_expiry_notified = false;
        self.resetStoreScopeLocked();
        self.resetPresenceScopeLocked();
        self.user_doc_id = typed_doc_id.zero;
    }

    pub fn updateSessionClaims(self: *Connection, new_claims: std.StringHashMapUnmanaged(typed.Value), token_expires_at: i64) void {
        self.lockClaims();
        defer self.unlockClaims();
        std.debug.assert(self.session != null);
        const sess = &self.session.?;
        var it = sess.claims.iterator();
        while (it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            entry.value_ptr.deinit(self.allocator);
        }
        sess.claims.deinit(self.allocator);
        sess.claims = new_claims;
        sess.token_expires_at = token_expires_at;
        self.token_expiry_notified = false;
    }

    pub fn dupeExternalUserId(self: *Connection, allocator: Allocator) ![]const u8 {
        const sess = self.session orelse return error.MissingExternalIdentity;
        return allocator.dupe(u8, sess.external_id);
    }

    pub fn getExternalUserId(self: *Connection) ?[]const u8 {
        if (self.session) |sess| return sess.external_id;
        return null;
    }

    pub fn getSessionClaimsPtr(self: *Connection) *const std.StringHashMapUnmanaged(typed.Value) {
        if (self.session) |*sess| return &sess.claims;
        return &empty_claims;
    }

    pub fn resetStoreScopeLocked(self: *Connection) void {
        if (self.store_namespace) |ns| self.allocator.free(ns);
        if (self.pending_store_namespace) |ns| self.allocator.free(ns);
        self.namespace_id = unset_namespace_id;
        self.store_namespace = null;
        self.pending_store_namespace = null;
        self.store_ready = false;
        self.scope_seq +%= 1;
    }

    pub fn resetPresenceScopeLocked(self: *Connection) void {
        if (self.presence_namespace) |ns| self.allocator.free(ns);
        if (self.pending_presence_namespace) |ns| self.allocator.free(ns);
        self.presence_namespace_id = unset_namespace_id;
        self.presence_namespace = null;
        self.pending_presence_namespace = null;
        self.presence_ready = false;
        self.presence_scope_seq +%= 1;
    }

    pub fn beginStoreScopeResolutionLocked(self: *Connection, namespace: []const u8) void {
        self.resetStoreScopeLocked();
        self.pending_store_namespace = namespace;
    }

    pub fn beginPresenceScopeResolutionLocked(self: *Connection, namespace: []const u8) void {
        self.resetPresenceScopeLocked();
        self.pending_presence_namespace = namespace;
    }

    pub fn setScopeIfSeq(self: *Connection, expected_scope_seq: u64, namespace_id: i64, user_doc_id: typed_doc_id.DocId, is_presence: bool) bool {
        if (is_presence) {
            if (self.presence_scope_seq != expected_scope_seq) return false;
            if (self.presence_namespace) |ns| self.allocator.free(ns);
            self.presence_namespace = self.pending_presence_namespace;
            self.pending_presence_namespace = null;
            self.presence_namespace_id = namespace_id;
            self.user_doc_id = user_doc_id;
            self.presence_ready = true;
        } else {
            if (self.scope_seq != expected_scope_seq) return false;
            if (self.store_namespace) |ns| self.allocator.free(ns);
            self.store_namespace = self.pending_store_namespace;
            self.pending_store_namespace = null;
            self.namespace_id = namespace_id;
            self.user_doc_id = user_doc_id;
            self.store_ready = true;
        }
        return true;
    }

    pub fn resetScopeIfSeq(self: *Connection, expected_scope_seq: u64, is_presence: bool) bool {
        if (is_presence) {
            if (self.presence_scope_seq != expected_scope_seq) return false;
            self.resetPresenceScopeLocked();
        } else {
            if (self.scope_seq != expected_scope_seq) return false;
            self.resetStoreScopeLocked();
        }
        return true;
    }

    pub fn isScopeSeqCurrentFor(self: *Connection, expected_scope_seq: u64, is_presence: bool) bool {
        if (is_presence) return self.presence_scope_seq == expected_scope_seq;
        return self.scope_seq == expected_scope_seq;
    }

    pub fn getStoreNamespace(self: *Connection) ?[]const u8 {
        return self.store_namespace;
    }

    pub fn getPresenceNamespace(self: *Connection) ?[]const u8 {
        return self.presence_namespace;
    }

    /// Allocate the next subscription ID in O(1) time.
    pub fn allocateSubscriptionId(self: *Connection) !u64 {
        if (self.next_subscription_id == 0) return error.SubscriptionIdExhausted;

        const id = self.next_subscription_id;
        self.next_subscription_id +%= 1;
        return id;
    }

    /// Append a subscription ID.
    pub fn addSubscription(self: *Connection, sub_id: u64) !void {
        try self.subscription_ids.append(self.allocator, sub_id);
    }

    /// Remove a subscription ID.
    pub fn removeSubscription(self: *Connection, sub_id: u64) void {
        for (self.subscription_ids.items, 0..) |tracked_id, i| {
            if (tracked_id == sub_id) {
                _ = self.subscription_ids.swapRemove(i);
                break;
            }
        }
    }

    pub const DetachedSubscriptions = struct {
        ids: []u64,
        allocated: []u64,

        pub fn deinit(self: DetachedSubscriptions, allocator: Allocator) void {
            allocator.free(self.allocated);
        }
    };

    /// Transfer ownership of the subscription IDs buffer to the caller. Caller must hold mutex.
    pub fn detachSubscriptionsLocked(self: *Connection) DetachedSubscriptions {
        const result = DetachedSubscriptions{
            .ids = self.subscription_ids.items,
            .allocated = self.subscription_ids.allocatedSlice(),
        };
        self.subscription_ids = .empty;
        return result;
    }

    /// Increment the reference count.
    pub fn acquire(self: *Connection) void {
        _ = self.ref_count.fetchAdd(1, .monotonic);
    }

    /// Decrement the reference count. Returns true if it reached zero.
    pub fn release(self: *Connection) bool {
        if (self.ref_count.fetchSub(1, .release) == 1) {
            _ = self.ref_count.load(.acquire);
            return true;
        }
        return false;
    }

    pub fn deinit(self: *Connection) void {
        self.lockClaims();
        if (self.session) |*sess| sess.deinit(self.allocator);
        self.unlockClaims();
        if (self.store_namespace) |ns| self.allocator.free(ns);
        if (self.pending_store_namespace) |ns| self.allocator.free(ns);
        if (self.presence_namespace) |ns| self.allocator.free(ns);
        if (self.pending_presence_namespace) |ns| self.allocator.free(ns);
        self.subscription_ids.deinit(self.allocator);
    }

    /// Send a message to the client. Must be called from the event loop thread.
    /// After end()/close() the stored handle is null and this returns Dropped.
    pub fn send(self: *Connection, data: []const u8) !void {
        switch (self.ws.send(data, .binary)) {
            .success, .backpressure => {},
            .dropped => return error.Dropped,
        }
    }

    /// Close with a WebSocket close code. Clears the socket handle so later
    /// sends are refused by WebSocket.send instead of writing after the close
    /// frame.
    pub fn end(self: *Connection, code: u16) void {
        self.ws.end(code);
        self.ws.ws = null;
    }

    /// Raw transport close. Same handle clearing as end().
    pub fn close(self: *Connection) void {
        self.ws.close();
        self.ws.ws = null;
    }

    /// Whether the connection can still send. Mock sockets start without a
    /// handle, so test builds treat every connection as open and let the send
    /// observer/status decide the outcome.
    pub fn isOpen(self: *const Connection) bool {
        return builtin.is_test or self.ws.ws != null;
    }
};
