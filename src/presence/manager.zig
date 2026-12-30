const std = @import("std");

const msgpack = @import("../msgpack_utils.zig");
const schema_types = @import("../schema/types.zig");
const typed_doc_id = @import("../typed/doc_id.zig");
const PresenceRecord = @import("record.zig").PresenceRecord;

const Allocator = std.mem.Allocator;

pub const UserMap = std.AutoHashMapUnmanaged(typed_doc_id.DocId, UserPresence);
const not_dirty_pos = std.math.maxInt(u32);

pub const Subscriber = struct {
    conn_id: u64,
    loop_id: u8,
};

/// Per-user window event kind; leave is represented by membership in `Namespace.leaves`.
pub const WindowEvent = enum { none, join, update };

pub const SubscribeInfo = struct {
    ns: *const Namespace, // borrowed; valid until any PresenceManager call that mutates namespaces
    was_subscribed: bool,
};

pub const UserPresence = struct {
    record: PresenceRecord,
    joined_at: i64,
    conns: std.AutoHashMapUnmanaged(u64, void) = .{},
    broadcast: WindowEvent = .none,
    dirty_pos: u32 = not_dirty_pos, // index of user_id in Namespace.dirty_users, or not_dirty_pos

    fn deinit(self: *UserPresence, allocator: Allocator) void {
        self.record.deinit(allocator);
        self.conns.deinit(allocator);
    }
};

pub const Namespace = struct {
    users: UserMap = .{},
    shared: ?PresenceRecord = null,
    user_subs: std.AutoArrayHashMapUnmanaged(u64, Subscriber) = .{},
    shared_subs: std.AutoArrayHashMapUnmanaged(u64, Subscriber) = .{},
    shared_conns: std.AutoHashMapUnmanaged(u64, void) = .{},
    empty_at: ?i64 = null,
    /// EXACTLY the user_ids in `users` with `broadcast != .none`, each once,
    /// in sync with `UserPresence.dirty_pos`.
    dirty_users: std.ArrayList(typed_doc_id.DocId) = .empty,
    /// user_ids removed from `users` that emit `.leave` at flush; disjoint from `users` keys.
    leaves: std.ArrayList(typed_doc_id.DocId) = .empty,
    /// true if setShared ran since last flush (true even for empty `{}` patches).
    shared_pending: bool = false,

    pub fn isOccupied(self: *const Namespace) bool {
        return self.users.count() > 0 or
            self.user_subs.count() > 0 or
            self.shared_subs.count() > 0 or
            self.shared_conns.count() > 0;
    }

    fn pendingEntryCount(self: *const Namespace) usize {
        return self.leaves.items.len + self.dirty_users.items.len + @intFromBool(self.shared_pending);
    }

    fn deinit(self: *Namespace, allocator: Allocator) void {
        var it = self.users.iterator();
        while (it.next()) |entry| entry.value_ptr.deinit(allocator);
        self.users.deinit(allocator);
        if (self.shared) |*rec| rec.deinit(allocator);
        self.user_subs.deinit(allocator);
        self.shared_subs.deinit(allocator);
        self.shared_conns.deinit(allocator);
        self.dirty_users.deinit(allocator);
        self.leaves.deinit(allocator);
    }
};

/// Owned exclusively by the PresenceWorker thread (not thread-safe).
/// Owns presence state; does not know about networking.
///
/// Window bookkeeping invariants (hold after every public operation):
/// 1. `pending_count == sum(ns.pendingEntryCount())` over all namespaces.
/// 2. `ns.dirty_users` contains each `users` key with `broadcast != .none`
///    exactly once, and `user.dirty_pos` is its index (or `not_dirty_pos`).
/// 3. `ns.leaves` has no duplicates and is disjoint from `ns.users` keys.
/// 4. `user.record.dirty[i]` is true only if `user.record.values[i] != null`.
/// 5. `ns.leaves.capacity >= ns.users.count() + ns.leaves.len`, so leave
///    appends during removal are infallible.
pub const PresenceManager = struct {
    io: std.Io,
    allocator: Allocator,

    // Typed schema built at startup (names + declared types)
    user_fields: []const schema_types.PresenceField,
    shared_fields: []const schema_types.PresenceField,

    namespaces: std.AutoHashMapUnmanaged(i64, Namespace),

    pending_count: usize = 0,
    evict_scratch: std.ArrayList(i64) = .empty,

    pub fn init(
        self: *PresenceManager,
        io: std.Io,
        allocator: Allocator,
        user_fields: []const schema_types.PresenceField,
        shared_fields: []const schema_types.PresenceField,
    ) void {
        self.* = .{
            .io = io,
            .allocator = allocator,
            .user_fields = user_fields,
            .shared_fields = shared_fields,
            .namespaces = .{},
            .pending_count = 0,
            .evict_scratch = .empty,
        };
    }

    pub fn deinit(self: *PresenceManager) void {
        var ns_it = self.namespaces.iterator();
        while (ns_it.next()) |entry| entry.value_ptr.deinit(self.allocator);
        self.namespaces.deinit(self.allocator);
        self.evict_scratch.deinit(self.allocator);
    }

    fn getOrCreateNamespace(self: *PresenceManager, namespace_id: i64) !*Namespace {
        const result = try self.namespaces.getOrPut(self.allocator, namespace_id);
        if (!result.found_existing) result.value_ptr.* = .{};
        return result.value_ptr;
    }

    fn removeNamespace(self: *PresenceManager, namespace_id: i64) void {
        if (self.namespaces.fetchRemove(namespace_id)) |removed| {
            var copy = removed.value;
            self.pending_count -= copy.pendingEntryCount();
            copy.deinit(self.allocator);
        }
    }

    fn syncNamespace(self: *PresenceManager, namespace_id: i64, ns: *Namespace) void {
        if (ns.isOccupied()) {
            ns.empty_at = null;
            return;
        }
        if (ns.shared == null) {
            self.removeNamespace(namespace_id);
            return;
        }
        if (ns.empty_at == null) {
            ns.empty_at = std.Io.Clock.real.now(self.io).toMilliseconds();
        }
    }

    /// Set user presence data. Merges the patch into the existing record.
    /// The connection is tracked so the record survives until the last one leaves.
    pub fn setUser(
        self: *PresenceManager,
        namespace_id: i64,
        user_id: typed_doc_id.DocId,
        conn_id: u64,
        patch: msgpack.Payload,
    ) !void {
        const ns = try self.getOrCreateNamespace(namespace_id);
        errdefer self.syncNamespace(namespace_id, ns);
        const now = std.Io.Clock.real.now(self.io).toMilliseconds();

        if (ns.users.getPtr(user_id)) |user| {
            const was_tracked = user.conns.contains(conn_id);
            try user.conns.put(self.allocator, conn_id, {});
            errdefer if (!was_tracked) {
                _ = user.conns.remove(conn_id);
            };
            if (user.broadcast == .none) try ns.dirty_users.ensureUnusedCapacity(self.allocator, 1);
            try user.record.mergeFromPayload(self.allocator, self.user_fields, patch);

            // Infallible commit.
            if (user.broadcast == .none) {
                user.dirty_pos = @intCast(ns.dirty_users.items.len);
                ns.dirty_users.appendAssumeCapacity(user_id);
                user.broadcast = .update;
                self.pending_count += 1;
            }
        } else {
            var new_user = UserPresence{
                .record = try PresenceRecord.init(self.allocator, self.user_fields.len),
                .joined_at = now,
            };
            var moved = false;
            errdefer if (!moved) new_user.deinit(self.allocator);
            try new_user.record.mergeFromPayload(self.allocator, self.user_fields, patch);
            try new_user.conns.put(self.allocator, conn_id, {});
            try ns.users.ensureUnusedCapacity(self.allocator, 1);
            try ns.dirty_users.ensureUnusedCapacity(self.allocator, 1);
            // Removal must stay infallible: reserve leave capacity for every
            // user while the operation can still report OOM.
            try ns.leaves.ensureTotalCapacity(
                self.allocator,
                ns.users.count() + ns.leaves.items.len + 1,
            );

            // Infallible commit.
            if (std.mem.indexOfScalar(typed_doc_id.DocId, ns.leaves.items, user_id)) |idx| {
                _ = ns.leaves.swapRemove(idx);
                self.pending_count -= 1;
            }
            new_user.broadcast = .join;
            new_user.dirty_pos = @intCast(ns.dirty_users.items.len);
            ns.users.putAssumeCapacityNoClobber(user_id, new_user);
            moved = true;
            ns.dirty_users.appendAssumeCapacity(user_id);
            self.pending_count += 1;
        }

        self.syncNamespace(namespace_id, ns);
    }

    /// Set shared presence data. Merges the patch into the namespace record.
    pub fn setShared(
        self: *PresenceManager,
        namespace_id: i64,
        patch: msgpack.Payload,
        source_conn: u64,
    ) !void {
        const ns = try self.getOrCreateNamespace(namespace_id);
        errdefer self.syncNamespace(namespace_id, ns);
        try ns.shared_conns.ensureUnusedCapacity(self.allocator, 1);

        if (ns.shared) |*rec| {
            try rec.mergeFromPayload(self.allocator, self.shared_fields, patch);
        } else {
            var rec = try PresenceRecord.init(self.allocator, self.shared_fields.len);
            var moved = false;
            errdefer if (!moved) rec.deinit(self.allocator);
            try rec.mergeFromPayload(self.allocator, self.shared_fields, patch);
            ns.shared = rec;
            moved = true;
        }

        if (!ns.shared_pending) {
            ns.shared_pending = true;
            self.pending_count += 1;
        }
        ns.shared_conns.putAssumeCapacity(source_conn, {});
        self.syncNamespace(namespace_id, ns);
    }

    /// Remove one connection's contribution. The user record and leave
    /// broadcast are produced only when no other connection remains.
    pub fn removeConnection(
        self: *PresenceManager,
        namespace_id: i64,
        user_id: typed_doc_id.DocId,
        conn_id: u64,
    ) !void {
        const ns = self.namespaces.getPtr(namespace_id) orelse return;
        defer self.syncNamespace(namespace_id, ns);

        self.removeUserConnLocked(ns, user_id, conn_id);
    }

    fn removeUserConnLocked(
        self: *PresenceManager,
        ns: *Namespace,
        user_id: typed_doc_id.DocId,
        conn_id: u64,
    ) void {
        const user = ns.users.getPtr(user_id) orelse return;
        if (!user.conns.contains(conn_id)) return;
        const prev_broadcast = user.broadcast;
        const prev_pos = user.dirty_pos;

        // Leave capacity was reserved when the user was added, so this append
        // cannot fail.
        _ = user.conns.remove(conn_id);
        if (user.conns.count() > 0) return;
        const removed = ns.users.fetchRemove(user_id) orelse return;
        var u = removed.value;
        u.deinit(self.allocator);

        // O(1) compact dirty_users.
        if (prev_pos != not_dirty_pos) {
            const items = ns.dirty_users.items;
            const last_idx = items.len - 1;
            items[prev_pos] = items[last_idx];
            _ = ns.dirty_users.pop();
            if (prev_pos < ns.dirty_users.items.len) {
                if (ns.users.getPtr(ns.dirty_users.items[prev_pos])) |moved_user| {
                    moved_user.dirty_pos = @intCast(prev_pos);
                }
            }
        }

        switch (prev_broadcast) {
            .join => self.pending_count -= 1, // cancelled join; no leave broadcast
            .update => ns.leaves.appendAssumeCapacity(user_id),
            .none => {
                ns.leaves.appendAssumeCapacity(user_id);
                self.pending_count += 1;
            },
        }
    }

    /// Subscribe to user presence updates in a namespace (idempotent per connection).
    /// Returns a borrowed namespace pointer (valid until the next mutating
    /// manager call) and whether the connection was already subscribed.
    pub fn onSubscribeUser(
        self: *PresenceManager,
        namespace_id: i64,
        conn_id: u64,
        loop_id: u8,
    ) !SubscribeInfo {
        const ns = try self.getOrCreateNamespace(namespace_id);
        errdefer self.syncNamespace(namespace_id, ns);
        const entry = try ns.user_subs.getOrPut(self.allocator, conn_id);
        entry.value_ptr.* = .{ .conn_id = conn_id, .loop_id = loop_id };
        const was_subscribed = entry.found_existing;
        self.syncNamespace(namespace_id, ns);
        return .{ .ns = ns, .was_subscribed = was_subscribed };
    }

    /// Subscribe to shared state updates in a namespace (idempotent per connection).
    pub fn onSubscribeShared(
        self: *PresenceManager,
        namespace_id: i64,
        conn_id: u64,
        loop_id: u8,
    ) !SubscribeInfo {
        const ns = try self.getOrCreateNamespace(namespace_id);
        errdefer self.syncNamespace(namespace_id, ns);
        const entry = try ns.shared_subs.getOrPut(self.allocator, conn_id);
        entry.value_ptr.* = .{ .conn_id = conn_id, .loop_id = loop_id };
        const was_subscribed = entry.found_existing;
        self.syncNamespace(namespace_id, ns);
        return .{ .ns = ns, .was_subscribed = was_subscribed };
    }

    /// Unsubscribe from user presence updates.
    pub fn onUnsubscribeUser(
        self: *PresenceManager,
        namespace_id: i64,
        conn_id: u64,
    ) void {
        const ns = self.namespaces.getPtr(namespace_id) orelse return;
        _ = ns.user_subs.swapRemove(conn_id);
        self.syncNamespace(namespace_id, ns);
    }

    /// Unsubscribe from shared state updates.
    pub fn onUnsubscribeShared(
        self: *PresenceManager,
        namespace_id: i64,
        conn_id: u64,
    ) void {
        const ns = self.namespaces.getPtr(namespace_id) orelse return;
        _ = ns.shared_subs.swapRemove(conn_id);
        self.syncNamespace(namespace_id, ns);
    }

    /// Remove all presence data for a connection (called on disconnect or scope switch).
    pub fn removeAllForConnection(
        self: *PresenceManager,
        namespace_id: i64,
        user_id: typed_doc_id.DocId,
        conn_id: u64,
    ) !void {
        const ns = self.namespaces.getPtr(namespace_id) orelse return;
        _ = ns.user_subs.swapRemove(conn_id);
        _ = ns.shared_subs.swapRemove(conn_id);
        _ = ns.shared_conns.remove(conn_id);
        defer self.syncNamespace(namespace_id, ns);

        self.removeUserConnLocked(ns, user_id, conn_id);
    }

    // --- Public API for PresenceWorker ---

    /// Number of user + shared pending entries awaiting the next broadcast.
    /// Called only from the PresenceWorker thread.
    pub fn pendingUpdateCount(self: *const PresenceManager) usize {
        return self.pending_count;
    }

    pub fn clearUserPending(self: *PresenceManager, namespace_id: i64) void {
        const ns = self.namespaces.getPtr(namespace_id) orelse return;
        const count = ns.leaves.items.len + ns.dirty_users.items.len;
        for (ns.dirty_users.items) |uid| {
            if (ns.users.getPtr(uid)) |u| {
                u.broadcast = .none;
                u.dirty_pos = not_dirty_pos;
                u.record.clearDirty();
            }
        }
        self.pending_count -= count;
        ns.dirty_users.clearRetainingCapacity();
        ns.leaves.clearRetainingCapacity();
        self.syncNamespace(namespace_id, ns);
    }

    pub fn clearSharedPending(self: *PresenceManager, namespace_id: i64) void {
        const ns = self.namespaces.getPtr(namespace_id) orelse return;
        if (ns.shared_pending) self.pending_count -= 1;
        ns.shared_pending = false;
        if (ns.shared) |*rec| rec.clearDirty();
        self.syncNamespace(namespace_id, ns);
    }

    pub fn evictExpiredGracePeriods(self: *PresenceManager) void {
        const now = std.Io.Clock.real.now(self.io).toMilliseconds();
        const grace_ms: i64 = 5_000;

        self.evict_scratch.clearRetainingCapacity();
        self.evict_scratch.ensureTotalCapacity(self.allocator, self.namespaces.count()) catch return;

        var it = self.namespaces.iterator();
        while (it.next()) |entry| {
            const ns = entry.value_ptr;
            if (!ns.isOccupied()) {
                if (ns.empty_at) |empty_at| {
                    if (now - empty_at >= grace_ms) {
                        self.evict_scratch.appendAssumeCapacity(entry.key_ptr.*);
                    }
                }
            }
        }

        for (self.evict_scratch.items) |ns_id| self.removeNamespace(ns_id);
    }
};
