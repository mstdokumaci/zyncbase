const std = @import("std");

const query_ast = @import("../query/ast.zig");
const hash_context = @import("../query/hash_context.zig");
const typed = @import("../typed/types.zig");
const predicate_trie = @import("predicate_trie.zig");

const Allocator = std.mem.Allocator;
const Condition = query_ast.Condition;
const OrClause = query_ast.OrClause;
const QueryFilter = query_ast.QueryFilter;
const Record = typed.Record;
const PredicateTrie = predicate_trie.PredicateTrie;

/// Unique identifier for a subscription as seen by the client
pub const SubscriptionId = u64;

/// Internal representation of a group of subscribers sharing the same Filter AST
pub const SubscriptionGroup = struct {
    namespace_id: i64,
    table_index: usize,
    filter: QueryFilter,
    /// Set of (connection_id, client_subscription_id)
    subscribers: std.AutoHashMapUnmanaged(SubscriberKey, SubscriberInfo) = .empty,

    pub const SubscriberKey = struct {
        connection_id: u64,
        id: SubscriptionId,
    };
    pub const SubscriberInfo = struct {
        loop_id: u8,
    };

    pub fn deinit(self: *SubscriptionGroup, allocator: Allocator) void {
        self.filter.deinit(allocator);
        self.subscribers.deinit(allocator);
    }
};

/// Represents a change to a record, emitted by the storage engine or handler
pub const RecordChange = struct {
    namespace_id: i64,
    table_index: usize,
    /// The full record after the change. Null only for delete.
    new_record: ?Record,
    /// The full record before the change. Null only for insert.
    old_record: ?Record,

    pub fn deinit(self: *const RecordChange, allocator: Allocator) void {
        if (self.new_record) |r| r.deinit(allocator);
        if (self.old_record) |r| r.deinit(allocator);
    }
};

pub const CollectionKey = struct {
    namespace_id: i64,
    table_index: usize,
};

pub const CanonicalFilterContext = struct {
    pub fn hash(_: CanonicalFilterContext, f: QueryFilter) u64 {
        var hasher = std.hash.Wyhash.init(0);
        std.hash.autoHash(&hasher, f.predicate.state);
        if (f.predicate.conditions) |conds| {
            for (conds) |c| {
                hash_context.hashCondition(&hasher, c);
            }
        }
        if (f.predicate.or_clauses) |clauses| {
            std.hash.autoHash(&hasher, clauses.len);
            for (clauses) |clause| {
                for (clause) |c| {
                    hash_context.hashCondition(&hasher, c);
                }
            }
        }
        std.hash.autoHash(&hasher, f.order_by.len);
        for (f.order_by) |d| {
            std.hash.autoHash(&hasher, d.field_index);
            std.hash.autoHash(&hasher, d.desc);
        }
        std.hash.autoHash(&hasher, f.limit);
        if (f.after) |a| {
            std.hash.autoHash(&hasher, a.values.len);
            for (a.values) |v| hash_context.hashValue(&hasher, v);
        }
        return hasher.final();
    }

    pub fn eql(_: CanonicalFilterContext, a: QueryFilter, b: QueryFilter) bool {
        if (a.predicate.state != b.predicate.state) return false;
        if (!eqlConditionsSorted(a.predicate.conditions, b.predicate.conditions)) return false;
        if (!eqlOrClauses(a.predicate.or_clauses, b.predicate.or_clauses)) return false;
        if (!eqlSortDescriptors(a.order_by, b.order_by)) return false;
        if (a.limit != b.limit) return false;
        if (a.after == null and b.after == null) return true;
        if (a.after == null or b.after == null) return false;
        const aa = a.after.?;
        const bb = b.after.?;
        if (aa.values.len != bb.values.len) return false;
        for (aa.values, bb.values) |va, vb| {
            if (!va.eql(vb)) return false;
        }
        return true;
    }
};

const CollectionFilterKey = struct {
    collection: CollectionKey,
    filter: QueryFilter,
};

const CollectionFilterContext = struct {
    pub fn hash(_: CollectionFilterContext, key: CollectionFilterKey) u64 {
        var hasher = std.hash.Wyhash.init(0);
        std.hash.autoHash(&hasher, key.collection.namespace_id);
        std.hash.autoHash(&hasher, key.collection.table_index);
        std.hash.autoHash(&hasher, CanonicalFilterContext.hash(.{}, key.filter));
        return hasher.final();
    }

    pub fn eql(_: CollectionFilterContext, a: CollectionFilterKey, b: CollectionFilterKey) bool {
        return a.collection.namespace_id == b.collection.namespace_id and
            a.collection.table_index == b.collection.table_index and
            CanonicalFilterContext.eql(.{}, a.filter, b.filter);
    }
};

fn eqlSortDescriptors(a: []const query_ast.SortDescriptor, b: []const query_ast.SortDescriptor) bool {
    if (a.len != b.len) return false;
    for (a, b) |da, db| {
        if (da.field_index != db.field_index or da.desc != db.desc) return false;
    }
    return true;
}

fn eqlConditionsSorted(a: ?[]const Condition, b: ?[]const Condition) bool {
    if ((a == null) != (b == null)) return false;
    if (a == null) return true;
    const aa = a orelse unreachable;
    const bb = b orelse unreachable;
    if (aa.len != bb.len) return false;
    for (aa, 0..) |ca, i| {
        if (!hash_context.eqlCondition(ca, bb[i])) return false;
    }
    return true;
}

fn eqlOrClauses(a: ?[]const OrClause, b: ?[]const OrClause) bool {
    if ((a == null) != (b == null)) return false;
    if (a == null) return true;
    const aa = a orelse unreachable;
    const bb = b orelse unreachable;
    if (aa.len != bb.len) return false;
    for (aa, 0..) |clause_a, i| {
        if (!eqlConditionsSorted(clause_a, bb[i])) return false;
    }
    return true;
}

pub const collection_stripe_count: usize = 64;

comptime {
    if (collection_stripe_count == 0 or (collection_stripe_count & (collection_stripe_count - 1)) != 0)
        @compileError("collection_stripe_count must be a power of two");
    if (collection_stripe_count > std.math.maxInt(u8))
        @compileError("collection_stripe_count must fit stripe_index: u8");
}

pub const CollectionStripe = struct {
    /// Cache-line aligned so adjacent stripes do not share a lock cache line.
    lock: std.Io.RwLock align(std.atomic.cache_line) = .init,
    /// (collection, filter) -> GroupId
    groups_by_filter: std.HashMapUnmanaged(CollectionFilterKey, u64, CollectionFilterContext, 80) = .empty,
    /// group_id -> SubscriptionGroup
    groups: std.AutoHashMapUnmanaged(u64, SubscriptionGroup) = .empty,
    /// collection_key -> condition-prefix trie used for change matching
    tries_by_collection: std.AutoHashMapUnmanaged(CollectionKey, PredicateTrie) = .empty,
};

pub const ActiveSubscription = struct {
    group_id: u64,
    stripe_index: u8,
};

pub const SubscriptionEngine = struct {
    io: std.Io,
    allocator: Allocator align(16),
    stripes: [collection_stripe_count]CollectionStripe = @splat(.{}),
    /// (conn_id, sub_id) -> group and stripe.
    active_subs: std.AutoHashMapUnmanaged(SubscriptionGroup.SubscriberKey, ActiveSubscription) = .empty,
    /// conn_id -> active subscription ids owned by that connection.
    subs_by_conn: std.AutoHashMapUnmanaged(u64, std.ArrayList(u64)) = .empty,
    /// Per-connection subscription cap enforced inside subscribe(); unlimited by default for unit tests.
    max_subscriptions_per_connection: usize = std.math.maxInt(usize),
    /// `active_subs.count()`, readable without the lock. The writer skips
    /// outcome fences while it is zero.
    active_count: std.atomic.Value(usize) = .init(0),
    next_group_id: u64 = 1,
    /// Lock order: registry_mutex -> stripe.lock, never two stripes. Writers
    /// hold the registry across stripe acquisition for atomic membership
    /// updates; matching takes only the stripe.
    registry_mutex: std.Io.RwLock = .init,

    pub fn init(io: std.Io, allocator: Allocator) SubscriptionEngine {
        return .{ .io = io, .allocator = allocator };
    }

    pub fn stripeIndex(self: *const SubscriptionEngine, namespace_id: i64, table_index: usize) usize {
        _ = self;
        const key = @as(u64, @bitCast(namespace_id)) ^ (@as(u64, table_index) *% 0x9E3779B97F4A7C15);
        return @intCast(std.hash.int(key) & (collection_stripe_count - 1));
    }

    fn stripeFor(self: *SubscriptionEngine, namespace_id: i64, table_index: usize) *CollectionStripe {
        return &self.stripes[self.stripeIndex(namespace_id, table_index)];
    }

    pub fn deinit(self: *SubscriptionEngine) void {
        for (&self.stripes) |*stripe| {
            stripe.groups_by_filter.deinit(self.allocator);

            var it_tries = stripe.tries_by_collection.valueIterator();
            while (it_tries.next()) |trie| {
                trie.deinit();
            }
            stripe.tries_by_collection.deinit(self.allocator);

            var it_groups = stripe.groups.valueIterator();
            while (it_groups.next()) |group| {
                group.deinit(self.allocator);
            }
            stripe.groups.deinit(self.allocator);
        }
        self.active_subs.deinit(self.allocator);
        var it_conns = self.subs_by_conn.valueIterator();
        while (it_conns.next()) |list| list.deinit(self.allocator);
        self.subs_by_conn.deinit(self.allocator);
    }

    /// Creates a new subscription group, clones the filter, and inserts into all indexes.
    /// Caller holds registry and stripe write locks.
    fn createSubscriptionGroup(
        self: *SubscriptionEngine,
        stripe: *CollectionStripe,
        namespace_id: i64,
        table_index: usize,
        filter: QueryFilter,
        sub_key: SubscriptionGroup.SubscriberKey,
        loop_id: u8,
    ) !u64 {
        const group_id = self.next_group_id;
        self.next_group_id += 1;

        var cloned_filter = try filter.clone(self.allocator);
        var cloned_filter_owned = true;
        errdefer if (cloned_filter_owned) cloned_filter.deinit(self.allocator);

        var group = SubscriptionGroup{
            .namespace_id = namespace_id,
            .table_index = table_index,
            .filter = cloned_filter,
        };
        cloned_filter_owned = false;
        var group_owned = true;
        errdefer if (group_owned) group.deinit(self.allocator);

        try group.subscribers.put(self.allocator, sub_key, .{ .loop_id = loop_id });
        try stripe.groups.put(self.allocator, group_id, group);
        group_owned = false;
        errdefer {
            if (stripe.groups.getPtr(group_id)) |inserted_group| inserted_group.deinit(self.allocator);
            _ = stripe.groups.remove(group_id);
        }

        const coll_key = CollectionKey{ .namespace_id = namespace_id, .table_index = table_index };
        const filter_key = CollectionFilterKey{ .collection = coll_key, .filter = cloned_filter };
        try stripe.groups_by_filter.put(self.allocator, filter_key, group_id);
        errdefer {
            _ = stripe.groups_by_filter.remove(filter_key);
        }

        // Insert into the per-collection condition-prefix trie.
        const grp_for_trie = stripe.groups.getPtr(group_id) orelse return error.GroupNotFound;
        const trie_gop = try stripe.tries_by_collection.getOrPut(self.allocator, coll_key);
        if (!trie_gop.found_existing) {
            trie_gop.value_ptr.* = PredicateTrie.init(self.allocator);
        }
        errdefer {
            if (stripe.tries_by_collection.getPtr(coll_key)) |trie| {
                trie.removeGroup(group_id, &grp_for_trie.filter);
                if (trie.isEmpty()) {
                    trie.deinit();
                    _ = stripe.tries_by_collection.remove(coll_key);
                }
            }
        }
        _ = try trie_gop.value_ptr.insertGroup(group_id, &grp_for_trie.filter);

        return group_id;
    }

    /// Registers a new subscriber to a query.
    pub fn subscribe(
        self: *SubscriptionEngine,
        namespace_id: i64,
        table_index: usize,
        filter: QueryFilter,
        conn_id: u64,
        sub_id: u64,
        loop_id: u8,
    ) !void {
        self.registry_mutex.lockUncancelable(self.io);
        defer self.registry_mutex.unlock(self.io);

        const sub_key = SubscriptionGroup.SubscriberKey{ .connection_id = conn_id, .id = sub_id };

        // Check if subscriber already active
        if (self.active_subs.contains(sub_key)) return error.AlreadySubscribed;

        if (self.subs_by_conn.get(conn_id)) |list| {
            if (list.items.len >= self.max_subscriptions_per_connection) return error.TooManySubscriptions;
        }

        const stripe_index = self.stripeIndex(namespace_id, table_index);
        const stripe = &self.stripes[stripe_index];
        stripe.lock.lockUncancelable(self.io);
        defer stripe.lock.unlock(self.io);

        const coll_key = CollectionKey{ .namespace_id = namespace_id, .table_index = table_index };

        var group_id: u64 = 0;
        if (stripe.groups_by_filter.get(.{ .collection = coll_key, .filter = filter })) |gid| {
            group_id = gid;
            var group = stripe.groups.getPtr(group_id) orelse return error.GroupNotFound;
            try group.subscribers.put(self.allocator, sub_key, .{ .loop_id = loop_id });
        } else {
            group_id = try self.createSubscriptionGroup(
                stripe,
                namespace_id,
                table_index,
                filter,
                sub_key,
                loop_id,
            );
        }

        errdefer {
            if (stripe.groups.getPtr(group_id)) |grp| {
                _ = grp.subscribers.remove(sub_key);
                if (grp.subscribers.count() == 0) {
                    self.destroyGroupLocked(stripe, coll_key, group_id, grp);
                }
            }
        }

        const conn_gop = try self.subs_by_conn.getOrPut(self.allocator, conn_id);
        var created_conn_list = false;
        if (!conn_gop.found_existing) {
            conn_gop.value_ptr.* = .empty;
            created_conn_list = true;
        }
        errdefer if (created_conn_list) {
            conn_gop.value_ptr.deinit(self.allocator);
            _ = self.subs_by_conn.remove(conn_id);
        };
        try conn_gop.value_ptr.ensureUnusedCapacity(self.allocator, 1);
        try self.active_subs.ensureUnusedCapacity(self.allocator, 1);

        self.active_subs.putAssumeCapacity(sub_key, .{ .group_id = group_id, .stripe_index = @intCast(stripe_index) });
        conn_gop.value_ptr.appendAssumeCapacity(sub_id);
        _ = self.active_count.fetchAdd(1, .release);
    }

    fn removeGroupFromTrie(
        stripe: *CollectionStripe,
        coll_key: CollectionKey,
        group_id: u64,
        filter: *const QueryFilter,
    ) void {
        if (stripe.tries_by_collection.getPtr(coll_key)) |trie| {
            trie.removeGroup(group_id, filter);
            if (trie.isEmpty()) {
                trie.deinit();
                _ = stripe.tries_by_collection.remove(coll_key);
            }
        }
    }

    /// Tears down a group with zero subscribers from all indexes. Consumes `group`.
    /// Caller holds registry and stripe write locks.
    fn destroyGroupLocked(
        self: *SubscriptionEngine,
        stripe: *CollectionStripe,
        coll_key: CollectionKey,
        group_id: u64,
        group: *SubscriptionGroup,
    ) void {
        _ = stripe.groups_by_filter.remove(.{ .collection = coll_key, .filter = group.filter });
        removeGroupFromTrie(stripe, coll_key, group_id, &group.filter);
        group.deinit(self.allocator);
        _ = stripe.groups.remove(group_id);
    }

    pub fn unsubscribe(self: *SubscriptionEngine, conn_id: u64, sub_id: u64) void {
        self.registry_mutex.lockUncancelable(self.io);
        defer self.registry_mutex.unlock(self.io);

        const sub_key = SubscriptionGroup.SubscriberKey{ .connection_id = conn_id, .id = sub_id };
        const active = self.active_subs.get(sub_key) orelse return;
        const stripe = &self.stripes[active.stripe_index];
        stripe.lock.lockUncancelable(self.io);
        defer stripe.lock.unlock(self.io);

        self.removeSubscriberLocked(stripe, sub_key);
    }

    pub fn unsubscribeConnection(self: *SubscriptionEngine, conn_id: u64) void {
        self.registry_mutex.lockUncancelable(self.io);
        defer self.registry_mutex.unlock(self.io);

        const kv = self.subs_by_conn.fetchRemove(conn_id) orelse return;
        var list = kv.value;
        defer list.deinit(self.allocator);
        for (list.items) |sub_id| {
            const sub_key = SubscriptionGroup.SubscriberKey{ .connection_id = conn_id, .id = sub_id };
            const active = self.active_subs.get(sub_key) orelse continue;
            const stripe = &self.stripes[active.stripe_index];
            stripe.lock.lockUncancelable(self.io);
            self.removeSubscriberLocked(stripe, sub_key);
            stripe.lock.unlock(self.io);
        }
    }

    fn removeSubFromConnIndexLocked(self: *SubscriptionEngine, conn_id: u64, sub_id: u64) void {
        const list = self.subs_by_conn.getPtr(conn_id) orelse return;
        for (list.items, 0..) |sid, i| {
            if (sid == sub_id) {
                _ = list.swapRemove(i);
                break;
            }
        }
        if (list.items.len == 0) {
            list.deinit(self.allocator);
            _ = self.subs_by_conn.remove(conn_id);
        }
    }

    /// Caller holds registry and stripe write locks.
    fn removeSubscriberLocked(self: *SubscriptionEngine, stripe: *CollectionStripe, sub_key: SubscriptionGroup.SubscriberKey) void {
        const active = self.active_subs.fetchRemove(sub_key) orelse return;
        self.removeSubFromConnIndexLocked(sub_key.connection_id, sub_key.id);
        _ = self.active_count.fetchSub(1, .release);

        var group = stripe.groups.getPtr(active.value.group_id) orelse unreachable;
        _ = group.subscribers.remove(sub_key);

        if (group.subscribers.count() == 0) {
            const coll_key = CollectionKey{ .namespace_id = group.namespace_id, .table_index = group.table_index };
            self.destroyGroupLocked(stripe, coll_key, active.value.group_id, group);
        }
    }

    pub const SubscriptionQuery = struct {
        namespace_id: i64,
        table_index: usize,
        filter: QueryFilter,

        pub fn deinit(self: *SubscriptionQuery, allocator: Allocator) void {
            self.filter.deinit(allocator);
        }
    };

    /// Returns a safe, cloned query context for a subscriber.
    /// Caller owns the returned data and must call `deinit`.
    pub fn getSubscriptionQuery(
        self: *SubscriptionEngine,
        allocator: Allocator,
        sub_key: SubscriptionGroup.SubscriberKey,
    ) !?SubscriptionQuery {
        self.registry_mutex.lockSharedUncancelable(self.io);
        defer self.registry_mutex.unlockShared(self.io);

        const active = self.active_subs.get(sub_key) orelse return null;
        const stripe = &self.stripes[active.stripe_index];
        stripe.lock.lockSharedUncancelable(self.io);
        defer stripe.lock.unlockShared(self.io);

        const group = stripe.groups.getPtr(active.group_id) orelse return null;

        var filter_copy = try group.filter.clone(allocator);
        errdefer filter_copy.deinit(allocator);

        return SubscriptionQuery{
            .namespace_id = group.namespace_id,
            .table_index = group.table_index,
            .filter = filter_copy,
        };
    }

    /// Finds all subscribers matching a record change. Returns matches through a Result struct.
    pub const MatchOp = enum { set_op, remove };

    pub const Match = struct {
        connection_id: u64,
        subscription_id: SubscriptionId,
        op: MatchOp,
        loop_id: u8,
    };

    inline fn appendSubscriberMatches(
        stripe: *CollectionStripe,
        allocator: Allocator,
        matched_before: []const u64,
        matched_after: []const u64,
        matches: *std.ArrayList(Match),
    ) !void {
        for (matched_after) |gid| {
            const group = stripe.groups.getPtr(gid) orelse continue;
            var sub_it = group.subscribers.iterator();
            while (sub_it.next()) |entry| {
                const sub = entry.key_ptr.*;
                try matches.append(allocator, .{
                    .connection_id = sub.connection_id,
                    .subscription_id = sub.id,
                    .op = .set_op,
                    .loop_id = entry.value_ptr.loop_id,
                });
            }
        }

        if (matched_before.len == 0) return;

        var after_set: std.AutoHashMapUnmanaged(u64, void) = .empty;
        defer after_set.deinit(allocator);
        for (matched_after) |gid| try after_set.put(allocator, gid, {});

        for (matched_before) |gid| {
            if (after_set.contains(gid)) continue;
            const group = stripe.groups.getPtr(gid) orelse continue;
            var sub_it = group.subscribers.iterator();
            while (sub_it.next()) |entry| {
                const sub = entry.key_ptr.*;
                try matches.append(allocator, .{
                    .connection_id = sub.connection_id,
                    .subscription_id = sub.id,
                    .op = .remove,
                    .loop_id = entry.value_ptr.loop_id,
                });
            }
        }
    }

    pub fn handleRecordChange(self: *SubscriptionEngine, change: RecordChange, allocator: Allocator) ![]Match {
        const stripe = self.stripeFor(change.namespace_id, change.table_index);
        stripe.lock.lockSharedUncancelable(self.io);
        defer stripe.lock.unlockShared(self.io);

        var matches = std.ArrayList(Match).empty;
        errdefer matches.deinit(allocator);

        const key: CollectionKey = .{
            .namespace_id = change.namespace_id,
            .table_index = change.table_index,
        };

        const trie = stripe.tries_by_collection.getPtr(key) orelse return allocator.alloc(Match, 0);

        var matched_before: std.ArrayList(u64) = .empty;
        defer matched_before.deinit(allocator);
        var matched_after: std.ArrayList(u64) = .empty;
        defer matched_after.deinit(allocator);

        if (change.old_record) |old| {
            try trie.collectMatches(&old, &matched_before, allocator);
            if (trie.or_group_count > 0) try filterResidualMatches(stripe, &matched_before, &old);
        }
        if (change.new_record) |new| {
            try trie.collectMatches(&new, &matched_after, allocator);
            if (trie.or_group_count > 0) try filterResidualMatches(stripe, &matched_after, &new);
        }

        try appendSubscriberMatches(stripe, allocator, matched_before.items, matched_after.items, &matches);

        return try matches.toOwnedSlice(allocator);
    }

    /// Drop trie candidates whose residual OR clauses fail (AND path already proven).
    fn filterResidualMatches(
        stripe: *CollectionStripe,
        candidates: *std.ArrayList(u64),
        record: *const Record,
    ) !void {
        var write: usize = 0;
        for (candidates.items) |gid| {
            const group = stripe.groups.getPtr(gid) orelse continue;
            if (group.filter.predicate.or_clauses) |clauses| {
                if (clauses.len > 0 and !(try predicate_trie.residualMatches(&group.filter.predicate, record))) continue;
            }
            candidates.items[write] = gid;
            write += 1;
        }
        candidates.items = candidates.items[0..write];
    }
};
