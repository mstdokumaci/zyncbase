const std = @import("std");

const msgpack = @import("../msgpack_utils.zig");
const schema_types = @import("../schema/types.zig");
const typed_doc_id = @import("../typed/doc_id.zig");
const PresenceRecord = @import("record.zig").PresenceRecord;

const Allocator = std.mem.Allocator;

pub const Subscriber = struct {
    conn_id: u64,
    loop_id: u8,
};

pub const UserPresence = struct {
    record: PresenceRecord,
    joined_at: i64,
    conns: std.AutoHashMapUnmanaged(u64, void) = .{},

    fn deinit(self: *UserPresence, allocator: Allocator) void {
        self.record.deinit(allocator);
        self.conns.deinit(allocator);
    }
};

pub const Namespace = struct {
    users: std.AutoHashMapUnmanaged(typed_doc_id.DocId, UserPresence) = .{},
    shared: ?PresenceRecord = null,
    user_subs: std.AutoArrayHashMapUnmanaged(u64, Subscriber) = .{},
    shared_subs: std.AutoArrayHashMapUnmanaged(u64, Subscriber) = .{},
    shared_conns: std.AutoHashMapUnmanaged(u64, void) = .{},
    empty_at: ?i64 = null,

    pub fn isOccupied(self: *const Namespace) bool {
        return self.users.count() > 0 or
            self.user_subs.count() > 0 or
            self.shared_subs.count() > 0 or
            self.shared_conns.count() > 0;
    }

    fn deinit(self: *Namespace, allocator: Allocator) void {
        var it = self.users.iterator();
        while (it.next()) |entry| entry.value_ptr.deinit(allocator);
        self.users.deinit(allocator);
        if (self.shared) |*rec| rec.deinit(allocator);
        self.user_subs.deinit(allocator);
        self.shared_subs.deinit(allocator);
        self.shared_conns.deinit(allocator);
    }
};

/// Owns presence state, pending batches, and subscription tracking.
/// Thread-safe; does not know about networking.
pub const PresenceManager = struct {
    io: std.Io,
    allocator: Allocator,

    data_mutex: std.Io.Mutex,

    // Typed schema built at startup (names + declared types)
    user_fields: []const schema_types.PresenceField,
    shared_fields: []const schema_types.PresenceField,

    namespaces: std.AutoHashMapUnmanaged(i64, Namespace),

    // Batch pending: presence updates queued for the next broadcast flush
    pending_user_updates: std.ArrayList(PendingUserUpdate),
    pending_shared_updates: std.ArrayList(PendingSharedUpdate),

    pub const PendingUserUpdate = struct {
        namespace_id: i64,
        user_id: typed_doc_id.DocId,
        patch: msgpack.Payload, // .nil = leave (or transferred to batch)
        is_new_user: bool, // true = join event, false = update event
        joined_at: i64, // actual join timestamp (0 for non-join)
        is_leave: bool = false, // true = explicit leave event (not a transferred update)
    };

    pub const PendingSharedUpdate = struct {
        namespace_id: i64,
        patch: msgpack.Payload,
    };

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
            .data_mutex = .init,
            .user_fields = user_fields,
            .shared_fields = shared_fields,
            .namespaces = .{},
            .pending_user_updates = .empty,
            .pending_shared_updates = .empty,
        };
    }

    pub fn deinit(self: *PresenceManager) void {
        var ns_it = self.namespaces.iterator();
        while (ns_it.next()) |entry| entry.value_ptr.deinit(self.allocator);
        self.namespaces.deinit(self.allocator);

        for (self.pending_user_updates.items) |*update| update.patch.free(self.allocator);
        self.pending_user_updates.deinit(self.allocator);

        for (self.pending_shared_updates.items) |*update| update.patch.free(self.allocator);
        self.pending_shared_updates.deinit(self.allocator);
    }

    fn getOrCreateNamespace(self: *PresenceManager, namespace_id: i64) !*Namespace {
        const result = try self.namespaces.getOrPut(self.allocator, namespace_id);
        if (!result.found_existing) result.value_ptr.* = .{};
        return result.value_ptr;
    }

    fn syncNamespace(self: *PresenceManager, namespace_id: i64, ns: *Namespace) void {
        if (ns.isOccupied()) {
            ns.empty_at = null;
            return;
        }
        if (ns.shared == null) {
            if (self.namespaces.fetchRemove(namespace_id)) |removed| {
                var copy = removed.value;
                copy.deinit(self.allocator);
            }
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
        self.data_mutex.lockUncancelable(self.io);
        defer self.data_mutex.unlock(self.io);

        try PresenceRecord.validatePayload(self.user_fields, patch, self.allocator);

        const ns = try self.getOrCreateNamespace(namespace_id);
        errdefer self.syncNamespace(namespace_id, ns);

        const now = std.Io.Clock.real.now(self.io).toMilliseconds();

        if (ns.users.getPtr(user_id)) |user| {
            const was_tracked = user.conns.contains(conn_id);
            try user.conns.put(self.allocator, conn_id, {});
            errdefer if (!was_tracked) {
                _ = user.conns.remove(conn_id);
            };
            try user.record.mergeFromPayload(self.allocator, self.user_fields, patch);
            try self.queueUserUpdate(namespace_id, user_id, patch, false, 0);
        } else {
            var user = UserPresence{
                .record = try PresenceRecord.init(self.allocator, self.user_fields.len),
                .joined_at = now,
            };
            errdefer user.deinit(self.allocator);
            try user.record.mergeFromPayload(self.allocator, self.user_fields, patch);
            try user.conns.put(self.allocator, conn_id, {});
            try ns.users.ensureUnusedCapacity(self.allocator, 1);
            try self.queueUserUpdate(namespace_id, user_id, patch, true, now);
            ns.users.putAssumeCapacityNoClobber(user_id, user);
        }

        self.syncNamespace(namespace_id, ns);
    }

    fn queueUserUpdate(
        self: *PresenceManager,
        namespace_id: i64,
        user_id: typed_doc_id.DocId,
        patch: msgpack.Payload,
        is_new_user: bool,
        now: i64,
    ) !void {
        if (self.findPendingUserUpdateIndex(namespace_id, user_id)) |idx| {
            try self.coalescePendingUpdate(&self.pending_user_updates.items[idx], patch, is_new_user, now);
            return;
        }
        const cloned_patch = try patch.deepClone(self.allocator);
        errdefer cloned_patch.free(self.allocator);
        try self.pending_user_updates.append(self.allocator, .{
            .namespace_id = namespace_id,
            .user_id = user_id,
            .patch = cloned_patch,
            .is_new_user = is_new_user,
            .joined_at = if (is_new_user) now else 0,
        });
    }

    fn coalescePendingUpdate(
        self: *PresenceManager,
        existing: *PendingUserUpdate,
        patch: msgpack.Payload,
        is_new_user: bool,
        now: i64,
    ) !void {
        if (existing.patch != .nil) {
            try self.mergePayloadArrays(&existing.patch, patch);
        } else {
            existing.patch = try patch.deepClone(self.allocator);
        }
        existing.is_leave = false;
        if (!existing.is_new_user) {
            existing.is_new_user = is_new_user;
            if (is_new_user) existing.joined_at = now;
        }
    }

    /// Set shared presence data. Merges the patch into the namespace record.
    pub fn setShared(
        self: *PresenceManager,
        namespace_id: i64,
        patch: msgpack.Payload,
        source_conn: u64,
    ) !void {
        self.data_mutex.lockUncancelable(self.io);
        defer self.data_mutex.unlock(self.io);

        try PresenceRecord.validatePayload(self.shared_fields, patch, self.allocator);

        const ns = try self.getOrCreateNamespace(namespace_id);
        errdefer self.syncNamespace(namespace_id, ns);

        try ns.shared_conns.ensureUnusedCapacity(self.allocator, 1);

        if (ns.shared) |*rec| {
            try rec.mergeFromPayload(self.allocator, self.shared_fields, patch);
            try self.queueSharedUpdate(namespace_id, patch);
        } else {
            var rec = try PresenceRecord.init(self.allocator, self.shared_fields.len);
            errdefer rec.deinit(self.allocator);
            try rec.mergeFromPayload(self.allocator, self.shared_fields, patch);
            try self.queueSharedUpdate(namespace_id, patch);
            ns.shared = rec;
        }

        ns.shared_conns.putAssumeCapacity(source_conn, {});
        self.syncNamespace(namespace_id, ns);
    }

    fn queueSharedUpdate(
        self: *PresenceManager,
        namespace_id: i64,
        patch: msgpack.Payload,
    ) !void {
        if (self.findPendingSharedUpdate(namespace_id)) |existing| {
            try self.mergePayloadArrays(&existing.patch, patch);
            return;
        }
        const cloned_patch = try patch.deepClone(self.allocator);
        errdefer cloned_patch.free(self.allocator);
        try self.pending_shared_updates.append(self.allocator, .{
            .namespace_id = namespace_id,
            .patch = cloned_patch,
        });
    }

    /// Remove one connection's contribution. The user record and leave
    /// broadcast are produced only when no other connection remains.
    pub fn removeConnection(
        self: *PresenceManager,
        namespace_id: i64,
        user_id: typed_doc_id.DocId,
        conn_id: u64,
    ) !void {
        self.data_mutex.lockUncancelable(self.io);
        defer self.data_mutex.unlock(self.io);

        const ns = self.namespaces.getPtr(namespace_id) orelse return;
        defer self.syncNamespace(namespace_id, ns);

        try self.removeUserConnLocked(namespace_id, ns, user_id, conn_id);
    }

    fn removeUserConnLocked(
        self: *PresenceManager,
        namespace_id: i64,
        ns: *Namespace,
        user_id: typed_doc_id.DocId,
        conn_id: u64,
    ) !void {
        const user = ns.users.getPtr(user_id) orelse return;
        if (!user.conns.remove(conn_id)) return;
        if (user.conns.count() > 0) return;

        if (ns.users.fetchRemove(user_id)) |removed| {
            var u = removed.value;
            u.deinit(self.allocator);
        }

        if (self.findPendingUserUpdateIndex(namespace_id, user_id)) |idx| {
            var existing = &self.pending_user_updates.items[idx];
            if (existing.patch == .nil and existing.is_leave) return;
            if (existing.is_new_user) {
                existing.patch.free(self.allocator);
                _ = self.pending_user_updates.orderedRemove(idx);
                return;
            }
            existing.patch.free(self.allocator);
            existing.patch = .nil;
            existing.is_new_user = false;
            existing.is_leave = true;
            return;
        }

        try self.pending_user_updates.append(self.allocator, .{
            .namespace_id = namespace_id,
            .user_id = user_id,
            .patch = .nil,
            .is_new_user = false,
            .joined_at = 0,
            .is_leave = true,
        });
    }

    fn findPendingUserUpdateIndex(
        self: *PresenceManager,
        namespace_id: i64,
        user_id: typed_doc_id.DocId,
    ) ?usize {
        for (self.pending_user_updates.items, 0..) |item, i| {
            if (item.namespace_id == namespace_id and item.user_id == user_id) return i;
        }
        return null;
    }

    fn findPendingSharedUpdate(
        self: *PresenceManager,
        namespace_id: i64,
    ) ?*PendingSharedUpdate {
        for (self.pending_shared_updates.items) |*update| {
            if (update.namespace_id == namespace_id) return update;
        }
        return null;
    }

    inline fn findPayloadValue(
        pairs: []msgpack.Payload,
        index: msgpack.Payload,
    ) ?*msgpack.Payload {
        if (pairs.len % 2 != 0) return null;
        var i: usize = 0;
        while (i < pairs.len) : (i += 2) {
            if (payloadUintEqual(index, pairs[i])) return &pairs[i + 1];
        }
        return null;
    }

    fn mergePayloadArrays(
        self: *PresenceManager,
        target: *msgpack.Payload,
        source: msgpack.Payload,
    ) !void {
        if (target.* != .arr or source != .arr) return;
        if (target.*.arr.len % 2 != 0 or source.arr.len % 2 != 0) return error.InvalidPayload;

        var new_items = std.ArrayList(msgpack.Payload).empty;
        defer {
            for (new_items.items) |item| item.free(self.allocator);
            new_items.deinit(self.allocator);
        }

        var i: usize = 0;
        while (i < source.arr.len) : (i += 2) {
            const source_idx = source.arr[i];

            if (findPayloadValue(target.*.arr, source_idx)) |target_value| {
                const cloned_val = try source.arr[i + 1].deepClone(self.allocator);
                target_value.free(self.allocator);
                target_value.* = cloned_val;
            } else {
                const cloned_idx = try source.arr[i].deepClone(self.allocator);
                const cloned_val = source.arr[i + 1].deepClone(self.allocator) catch |err| {
                    cloned_idx.free(self.allocator);
                    return err;
                };
                new_items.append(self.allocator, cloned_idx) catch |err| {
                    cloned_idx.free(self.allocator);
                    cloned_val.free(self.allocator);
                    return err;
                };
                new_items.append(self.allocator, cloned_val) catch |err| {
                    cloned_val.free(self.allocator);
                    return err;
                };
            }
        }

        if (new_items.items.len > 0) {
            const old_len = target.*.arr.len;
            const new_slice = try self.allocator.realloc(target.*.arr, old_len + new_items.items.len);
            @memcpy(new_slice[old_len..], new_items.items);
            target.*.arr = new_slice;
            new_items.clearRetainingCapacity();
        }
    }

    fn payloadUintEqual(a: msgpack.Payload, b: msgpack.Payload) bool {
        const a_uint = msgpack.extractPayloadUsize(a) orelse return false;
        const b_uint = msgpack.extractPayloadUsize(b) orelse return false;
        return a_uint == b_uint;
    }

    /// Subscribe to user presence updates in a namespace (idempotent per connection).
    /// Returns a snapshot of current users.
    pub fn onSubscribeUser(
        self: *PresenceManager,
        namespace_id: i64,
        conn_id: u64,
        loop_id: u8,
    ) !UserSnapshot {
        return self.onSubscribeUserTracked(namespace_id, conn_id, loop_id, null);
    }

    /// Same as `onSubscribeUser`, additionally reporting whether the connection
    /// was already subscribed before this call.
    pub fn onSubscribeUserTracked(
        self: *PresenceManager,
        namespace_id: i64,
        conn_id: u64,
        loop_id: u8,
        was_subscribed: ?*bool,
    ) !UserSnapshot {
        self.data_mutex.lockUncancelable(self.io);
        defer self.data_mutex.unlock(self.io);

        var snapshot = UserSnapshot{ .users = std.ArrayList(UserEntry).empty };
        errdefer snapshot.deinit(self.allocator);

        if (self.namespaces.getPtr(namespace_id)) |existing_ns| {
            var iter = existing_ns.users.iterator();
            while (iter.next()) |entry| {
                var cloned = try entry.value_ptr.record.clone(self.allocator);
                errdefer cloned.deinit(self.allocator);

                try snapshot.users.append(self.allocator, .{
                    .user_id = entry.key_ptr.*,
                    .data = cloned,
                    .joined_at = entry.value_ptr.joined_at,
                });
            }
        }

        const ns = try self.getOrCreateNamespace(namespace_id);
        errdefer self.syncNamespace(namespace_id, ns);
        const entry = try ns.user_subs.getOrPut(self.allocator, conn_id);
        entry.value_ptr.* = .{ .conn_id = conn_id, .loop_id = loop_id };
        if (was_subscribed) |w| w.* = entry.found_existing;
        self.syncNamespace(namespace_id, ns);

        return snapshot;
    }

    /// Subscribe to shared state updates in a namespace (idempotent per connection).
    /// Returns the current shared state (may be null).
    pub fn onSubscribeShared(
        self: *PresenceManager,
        namespace_id: i64,
        conn_id: u64,
        loop_id: u8,
    ) !?PresenceRecord {
        return self.onSubscribeSharedTracked(namespace_id, conn_id, loop_id, null);
    }

    /// Same as `onSubscribeShared`, additionally reporting whether the connection
    /// was already subscribed before this call.
    pub fn onSubscribeSharedTracked(
        self: *PresenceManager,
        namespace_id: i64,
        conn_id: u64,
        loop_id: u8,
        was_subscribed: ?*bool,
    ) !?PresenceRecord {
        self.data_mutex.lockUncancelable(self.io);
        defer self.data_mutex.unlock(self.io);

        var cloned_record = if (self.namespaces.get(namespace_id)) |existing_ns|
            if (existing_ns.shared) |record| try record.clone(self.allocator) else null
        else
            null;
        errdefer if (cloned_record) |*r| r.deinit(self.allocator);

        const ns = try self.getOrCreateNamespace(namespace_id);
        errdefer self.syncNamespace(namespace_id, ns);
        const entry = try ns.shared_subs.getOrPut(self.allocator, conn_id);
        entry.value_ptr.* = .{ .conn_id = conn_id, .loop_id = loop_id };
        if (was_subscribed) |w| w.* = entry.found_existing;
        self.syncNamespace(namespace_id, ns);

        return cloned_record;
    }

    /// Unsubscribe from user presence updates.
    pub fn onUnsubscribeUser(
        self: *PresenceManager,
        namespace_id: i64,
        conn_id: u64,
    ) void {
        self.data_mutex.lockUncancelable(self.io);
        defer self.data_mutex.unlock(self.io);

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
        self.data_mutex.lockUncancelable(self.io);
        defer self.data_mutex.unlock(self.io);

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
        self.data_mutex.lockUncancelable(self.io);
        defer self.data_mutex.unlock(self.io);

        const ns = self.namespaces.getPtr(namespace_id) orelse return;
        _ = ns.user_subs.swapRemove(conn_id);
        _ = ns.shared_subs.swapRemove(conn_id);
        _ = ns.shared_conns.remove(conn_id);
        defer self.syncNamespace(namespace_id, ns);

        try self.removeUserConnLocked(namespace_id, ns, user_id, conn_id);
    }

    // --- Public API for Dispatcher ---

    /// Batch of user presence updates for a single namespace.
    pub const UserUpdateBatch = struct {
        namespace_id: i64,
        updates: std.ArrayList(PendingUserUpdate),
        subscribers: std.ArrayList(Subscriber),
    };

    /// Batch of shared state updates for a single namespace.
    pub const SharedUpdateBatch = struct {
        namespace_id: i64,
        updates: std.ArrayList(PendingSharedUpdate),
        subscribers: std.ArrayList(Subscriber),
    };

    /// Number of user + shared updates awaiting the next broadcast.
    /// The pending lists are owned exclusively by the presence worker thread,
    /// so this must only be called from there (no lock taken).
    pub fn pendingUpdateCount(self: *const PresenceManager) usize {
        return self.pending_user_updates.items.len + self.pending_shared_updates.items.len;
    }

    /// Drains pending updates and returns them grouped by namespace with their subscribers.
    /// Caller owns the returned batches and must deinit them.
    pub fn drainPendingBatches(
        self: *PresenceManager,
        user_batches: *std.ArrayList(UserUpdateBatch),
        shared_batches: *std.ArrayList(SharedUpdateBatch),
    ) !void {
        self.data_mutex.lockUncancelable(self.io);
        defer self.data_mutex.unlock(self.io);

        compactPending(PendingUserUpdate, &self.pending_user_updates, isDroppableUser);
        compactPending(PendingSharedUpdate, &self.pending_shared_updates, isDroppableShared);

        var success = false;
        defer if (success) {
            for (self.pending_user_updates.items) |*update| update.patch.free(self.allocator);
            for (self.pending_shared_updates.items) |*update| update.patch.free(self.allocator);
            self.pending_user_updates.clearRetainingCapacity();
            self.pending_shared_updates.clearRetainingCapacity();
        };

        std.mem.sort(PendingUserUpdate, self.pending_user_updates.items, {}, lessNamespace(PendingUserUpdate));
        std.mem.sort(PendingSharedUpdate, self.pending_shared_updates.items, {}, lessNamespace(PendingSharedUpdate));

        try self.groupIntoBatches(PendingUserUpdate, UserUpdateBatch, false, &self.pending_user_updates, user_batches);
        try self.groupIntoBatches(PendingSharedUpdate, SharedUpdateBatch, true, &self.pending_shared_updates, shared_batches);

        success = true;
    }

    fn isDroppableUser(u: *const PresenceManager.PendingUserUpdate) bool {
        return u.patch == .nil and !u.is_leave;
    }

    fn isDroppableShared(u: *const PresenceManager.PendingSharedUpdate) bool {
        return u.patch == .nil;
    }

    fn compactPending(comptime T: type, items: *std.ArrayList(T), comptime is_drop: fn (*const T) bool) void {
        var write: usize = 0;
        for (items.items, 0..) |_, read_idx| {
            if (is_drop(&items.items[read_idx])) continue;
            if (write != read_idx) items.items[write] = items.items[read_idx];
            write += 1;
        }
        items.shrinkRetainingCapacity(write);
    }

    fn groupIntoBatches(
        self: *const PresenceManager,
        comptime T: type,
        comptime BatchT: type,
        comptime is_shared: bool,
        pending: *std.ArrayList(T),
        out: *std.ArrayList(BatchT),
    ) !void {
        var i: usize = 0;
        while (i < pending.items.len) {
            const namespace_id = pending.items[i].namespace_id;
            const range_start = i;

            while (i < pending.items.len and pending.items[i].namespace_id == namespace_id) : (i += 1) {}

            var batch = BatchT{
                .namespace_id = namespace_id,
                .updates = std.ArrayList(T).empty,
                .subscribers = std.ArrayList(Subscriber).empty,
            };
            errdefer {
                batch.updates.deinit(self.allocator);
                batch.subscribers.deinit(self.allocator);
            }

            try batch.updates.appendSlice(self.allocator, pending.items[range_start..i]);
            if (self.namespaces.getPtr(namespace_id)) |ns| {
                const subs = if (is_shared) ns.shared_subs.values() else ns.user_subs.values();
                try batch.subscribers.appendSlice(self.allocator, subs);
            }
            try out.append(self.allocator, batch);
            for (pending.items[range_start..i]) |*update| update.patch = .nil;
        }
    }

    pub fn evictExpiredGracePeriods(self: *PresenceManager) void {
        self.data_mutex.lockUncancelable(self.io);
        defer self.data_mutex.unlock(self.io);

        const now = std.Io.Clock.real.now(self.io).toMilliseconds();
        const grace_ms: i64 = 5_000;

        var to_remove = std.ArrayList(i64).empty;
        defer to_remove.deinit(self.allocator);
        to_remove.ensureTotalCapacity(self.allocator, self.namespaces.count()) catch return;

        var it = self.namespaces.iterator();
        while (it.next()) |entry| {
            const ns = entry.value_ptr;
            if (!ns.isOccupied()) {
                if (ns.empty_at) |empty_at| {
                    if (now - empty_at >= grace_ms) {
                        to_remove.appendAssumeCapacity(entry.key_ptr.*);
                    }
                }
            }
        }

        for (to_remove.items) |ns_id| {
            if (self.namespaces.fetchRemove(ns_id)) |removed| {
                var ns = removed.value;
                ns.deinit(self.allocator);
            }
        }
    }
};

fn lessNamespace(comptime T: type) fn (void, T, T) bool { // zwanzig-disable-line: unused-parameter
    return struct {
        pub fn inner(_: void, a: T, b: T) bool {
            return a.namespace_id < b.namespace_id;
        }
    }.inner;
}

pub const UserSnapshot = struct {
    users: std.ArrayList(UserEntry),

    pub fn deinit(self: *UserSnapshot, allocator: Allocator) void {
        for (self.users.items) |*entry| entry.data.deinit(allocator);
        self.users.deinit(allocator);
    }
};

pub const UserEntry = struct {
    user_id: typed_doc_id.DocId,
    data: PresenceRecord,
    joined_at: i64,
};
