const std = @import("std");

const query_ast = @import("../query/ast.zig");
const query_eval = @import("../query/eval.zig");
const hash_context = @import("../query/hash_context.zig");
const typed = @import("../typed/types.zig");

const Allocator = std.mem.Allocator;
const Condition = query_ast.Condition;
const FilterPredicate = query_ast.FilterPredicate;
const Operator = query_ast.Operator;
const QueryFilter = query_ast.QueryFilter;
const Record = typed.Record;
const ScalarValue = typed.ScalarValue;
const Value = typed.Value;

/// Hash/eq context for owned `Value` keys in equality branches.
pub const ValueContext = struct {
    pub fn hash(_: ValueContext, v: Value) u64 {
        var hasher = std.hash.Wyhash.init(0);
        hash_context.hashValue(&hasher, v);
        return hasher.final();
    }

    pub fn eql(_: ValueContext, a: Value, b: Value) bool {
        return a.eql(b);
    }
};

/// Hash/eq context for owned non-eq `Condition` edge keys.
pub const ConditionContext = struct {
    pub fn hash(_: ConditionContext, c: Condition) u64 {
        var hasher = std.hash.Wyhash.init(0);
        hash_context.hashCondition(&hasher, c);
        return hasher.final();
    }

    pub fn eql(_: ConditionContext, a: Condition, b: Condition) bool {
        return hash_context.eqlCondition(a, b);
    }
};

/// Evaluation-order tier: equality first, then cheap ops, then expensive string ops.
fn conditionTier(op: Operator) u8 {
    return switch (op) {
        .eq => 0,
        .isNull, .isNotNull, .ne, .gt, .lt, .gte, .lte, .in, .notIn => 1,
        .contains, .startsWith, .endsWith => 2,
    };
}

fn hasResidualOr(filter: *const QueryFilter) bool {
    if (filter.predicate.state != .conditional) return false;
    const clauses = filter.predicate.or_clauses orelse return false;
    return clauses.len > 0;
}

fn pathConditionLessThan(_: void, a: Condition, b: Condition) bool {
    const ta = conditionTier(a.op);
    const tb = conditionTier(b.op);
    if (ta != tb) return ta < tb;
    if (a.field_index != b.field_index) return a.field_index < b.field_index;
    if (a.op != b.op) return @backingInt(a.op) < @backingInt(b.op);
    if (a.field_type != b.field_type) return @backingInt(a.field_type) < @backingInt(b.field_type);
    if (a.items_type != b.items_type) {
        if (a.items_type == null) return true;
        if (b.items_type == null) return false;
        return @backingInt(a.items_type.?) < @backingInt(b.items_type.?);
    }
    return hash_context.conditionValueLessThan(a.value, b.value);
}

const ValueMap = std.HashMapUnmanaged(Value, *Node, ValueContext, 80);
const CondMap = std.HashMapUnmanaged(Condition, *Node, ConditionContext, 80);
const FieldEqMap = std.AutoHashMapUnmanaged(usize, ValueMap);

/// Hash/eq for ScalarValue keys matching ScalarValue.order (handles +0.0/-0.0).
const ScalarValueContext = struct {
    pub fn hash(_: ScalarValueContext, v: ScalarValue) u64 {
        var hasher = std.hash.Wyhash.init(0);
        hash_context.hashScalarValue(&hasher, v);
        return hasher.final();
    }

    pub fn eql(_: ScalarValueContext, a: ScalarValue, b: ScalarValue) bool {
        return a.order(b) == .eq;
    }
};

pub const max_indexed_in_items: usize = 128;

const InPostingsMap = std.HashMapUnmanaged(ScalarValue, std.ArrayListUnmanaged(*Node), ScalarValueContext, 80);

const RangeEdge = struct {
    key: ScalarValue, // Owned clone; freed via key.deinit(allocator).
    child: *Node,
};

const FieldRanges = struct {
    gt: std.ArrayListUnmanaged(RangeEdge) = .empty,
    gte: std.ArrayListUnmanaged(RangeEdge) = .empty,
    lt: std.ArrayListUnmanaged(RangeEdge) = .empty,
    lte: std.ArrayListUnmanaged(RangeEdge) = .empty,

    fn isEmpty(self: *const FieldRanges) bool {
        return self.gt.items.len == 0 and self.gte.items.len == 0 and
            self.lt.items.len == 0 and self.lte.items.len == 0;
    }

    fn listFor(self: *FieldRanges, op: Operator) ?*std.ArrayListUnmanaged(RangeEdge) {
        return switch (op) {
            .gt => &self.gt,
            .gte => &self.gte,
            .lt => &self.lt,
            .lte => &self.lte,
            else => null,
        };
    }

    /// Destroys owned keys and child nodes, then frees list buffers.
    /// Call only while items are still live (NonEqBranches.deinit).
    fn destroyItemsAndDeinit(self: *FieldRanges, allocator: Allocator) void {
        destroyEdgeListItems(allocator, &self.gt);
        destroyEdgeListItems(allocator, &self.gte);
        destroyEdgeListItems(allocator, &self.lt);
        destroyEdgeListItems(allocator, &self.lte);
    }

    /// Frees list buffers only (never touches child nodes). Call after edges
    /// were individually removed, or on empty buffers during OOM cleanup.
    fn deinitBuffers(self: *FieldRanges, allocator: Allocator) void {
        self.gt.deinit(allocator);
        self.gte.deinit(allocator);
        self.lt.deinit(allocator);
        self.lte.deinit(allocator);
    }
};

fn destroyEdgeListItems(allocator: Allocator, list: *std.ArrayListUnmanaged(RangeEdge)) void {
    for (list.items) |*e| {
        e.child.deinit(allocator);
        allocator.destroy(e.child);
        var k = e.key;
        k.deinit(allocator);
    }
    list.deinit(allocator);
}

/// Non-equality edges owned by a node.
///
/// Ownership invariant: each edge belongs to exactly one owner container —
/// `.in_indexed` to `in_edges`, `.range_indexed` to one `FieldRanges` list,
/// `.residual` to `cond_branches`. `in_postings` only borrows child pointers
/// from `in_edges` (it owns its ScalarValue keys and list buffers).
const NonEqBranches = struct {
    edge_count: usize = 0,
    cond_branches: CondMap = .empty,
    in_edges: CondMap = .empty,
    in_postings: std.AutoHashMapUnmanaged(usize, InPostingsMap) = .empty,
    range_by_field: std.AutoHashMapUnmanaged(usize, FieldRanges) = .empty,

    fn deinit(self: *NonEqBranches, allocator: Allocator) void {
        var c_it = self.cond_branches.iterator();
        while (c_it.next()) |e| {
            e.value_ptr.*.deinit(allocator);
            allocator.destroy(e.value_ptr.*);
            var k = e.key_ptr.*;
            k.deinit(allocator);
        }
        self.cond_branches.deinit(allocator);

        var i_it = self.in_edges.iterator();
        while (i_it.next()) |e| {
            e.value_ptr.*.deinit(allocator);
            allocator.destroy(e.value_ptr.*);
            var k = e.key_ptr.*;
            k.deinit(allocator);
        }
        self.in_edges.deinit(allocator);

        var r_it = self.range_by_field.valueIterator();
        while (r_it.next()) |fr| {
            fr.destroyItemsAndDeinit(allocator);
        }
        self.range_by_field.deinit(allocator);

        // Postings own only ScalarValue keys and ArrayList buffers — never child pointers.
        var p_it = self.in_postings.valueIterator();
        while (p_it.next()) |m| {
            var kv_it = m.iterator();
            while (kv_it.next()) |kv| {
                var sk = kv.key_ptr.*;
                sk.deinit(allocator);
                kv.value_ptr.deinit(allocator);
            }
            m.deinit(allocator);
        }
        self.in_postings.deinit(allocator);
    }
};

const EdgeKind = enum { eq, in_indexed, range_indexed, residual };

/// Pure function of step — guarantees insert and remove route identically.
fn edgeKindFor(step: Condition) EdgeKind {
    switch (step.op) {
        .eq => return .eq,
        .in => {
            const v = step.value orelse return .residual;
            if (v != .array) return .residual;
            if (v.array.len == 0 or v.array.len > max_indexed_in_items) return .residual;
            return .in_indexed;
        },
        .gt, .gte, .lt, .lte => {
            const v = step.value orelse return .residual;
            if (v != .scalar) return .residual;
            return .range_indexed;
        },
        else => return .residual,
    }
}

/// First index where items[i].key >= target (i.e. not items[i].key < target).
fn lowerBoundEdge(items: []const RangeEdge, target: ScalarValue) usize {
    var lo: usize = 0;
    var hi: usize = items.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (items[mid].key.order(target) == .lt) {
            lo = mid + 1;
        } else {
            hi = mid;
        }
    }
    return lo;
}

/// First index where items[i].key > target.
fn upperBoundEdge(items: []const RangeEdge, target: ScalarValue) usize {
    var lo: usize = 0;
    var hi: usize = items.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (items[mid].key.order(target) != .gt) {
            lo = mid + 1;
        } else {
            hi = mid;
        }
    }
    return lo;
}

/// One node in the per-collection condition-prefix trie.
pub const Node = struct {
    /// Groups whose full AND path ends at this node.
    leaf_groups: std.AutoHashMapUnmanaged(u64, void) = .empty,
    /// Equality multi-way branches: field_index → (value → child).
    eq_branches: FieldEqMap = .empty,
    /// Non-equality edges; null for pure-equality nodes.
    non_eq: ?*NonEqBranches = null,

    fn isEmpty(self: *const Node) bool {
        const non_eq_empty = if (self.non_eq) |ne| ne.edge_count == 0 else true;
        return self.leaf_groups.count() == 0 and self.eq_branches.count() == 0 and non_eq_empty;
    }

    fn deinit(self: *Node, allocator: Allocator) void {
        self.leaf_groups.deinit(allocator);

        var eq_it = self.eq_branches.iterator();
        while (eq_it.next()) |field_entry| {
            var val_it = field_entry.value_ptr.iterator();
            while (val_it.next()) |val_entry| {
                val_entry.value_ptr.*.deinit(allocator);
                allocator.destroy(val_entry.value_ptr.*);
                var key = val_entry.key_ptr.*;
                key.deinit(allocator);
            }
            field_entry.value_ptr.deinit(allocator);
        }
        self.eq_branches.deinit(allocator);

        if (self.non_eq) |ne| {
            ne.deinit(allocator);
            allocator.destroy(ne);
            self.non_eq = null;
        }
    }
};

/// Per-collection predicate discrimination trie.
/// Parent/child topology is fully determined by a fixed total order on AND conditions.
/// Subscribe/unsubscribe only insert/delete along that path: no periodic recalculation.
pub const PredicateTrie = struct {
    allocator: Allocator,
    root: Node = .{},
    /// Count of inserted groups whose predicate has residual OR clauses.
    or_group_count: usize = 0,

    pub fn init(allocator: Allocator) PredicateTrie {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *PredicateTrie) void {
        self.root.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn isEmpty(self: *const PredicateTrie) bool {
        return self.root.isEmpty();
    }

    /// Insert `group_id` under the canonical AND path of `filter`.
    /// `match_none` filters are not inserted (they never match).
    /// Returns true if the group was placed in the trie.
    pub fn insertGroup(self: *PredicateTrie, group_id: u64, filter: *const QueryFilter) !bool {
        switch (filter.predicate.state) {
            .match_none => return false,
            .match_all => {
                try self.root.leaf_groups.put(self.allocator, group_id, {});
                return true;
            },
            .conditional => {},
        }

        var path_buf: std.ArrayList(Condition) = .empty;
        defer path_buf.deinit(self.allocator);
        try buildPath(self.allocator, &filter.predicate, &path_buf);

        var node: *Node = &self.root;
        for (path_buf.items) |step| {
            node = try self.getOrCreateChild(node, step);
        }
        if (!node.leaf_groups.contains(group_id)) {
            try node.leaf_groups.put(self.allocator, group_id, {});
            if (hasResidualOr(filter)) self.or_group_count += 1;
        }
        return true;
    }

    /// Remove `group_id` using the same canonical path as insert. Frees empty nodes.
    pub fn removeGroup(self: *PredicateTrie, group_id: u64, filter: *const QueryFilter) void {
        switch (filter.predicate.state) {
            .match_none => return,
            .match_all => {
                _ = self.root.leaf_groups.remove(group_id);
                return;
            },
            .conditional => {},
        }

        const conds = filter.predicate.conditions orelse &.{};
        if (conds.len == 0) {
            // Empty AND path lands in root.leaf_groups (pure residual-OR groups).
            if (self.root.leaf_groups.remove(group_id) and hasResidualOr(filter)) {
                std.debug.assert(self.or_group_count > 0);
                self.or_group_count -= 1;
            }
            return;
        }
        var stack_buf: [16]Condition = undefined;
        const path = if (conds.len <= stack_buf.len)
            stack_buf[0..conds.len]
        else
            self.allocator.alloc(Condition, conds.len) catch return;
        defer if (conds.len > stack_buf.len) self.allocator.free(path);

        @memcpy(path, conds);
        std.mem.sort(Condition, path, {}, pathConditionLessThan);
        var removed_leaf = false;
        _ = removeAlongPath(self.allocator, &self.root, path, 0, group_id, &removed_leaf);
        if (removed_leaf and hasResidualOr(filter)) {
            std.debug.assert(self.or_group_count > 0);
            self.or_group_count -= 1;
        }
    }

    /// Collect group ids whose AND path is satisfied by `record`.
    /// Caller owns the list and must deinit it. Residual OR checks are the caller's responsibility.
    pub fn collectMatches(
        self: *const PredicateTrie,
        record: *const Record,
        out: *std.ArrayList(u64),
        out_allocator: Allocator,
    ) !void {
        try collectFromNode(&self.root, record, out, out_allocator);
    }

    fn getOrCreateChild(self: *PredicateTrie, parent: *Node, step: Condition) !*Node {
        if (step.op == .eq) {
            const value = step.value orelse return error.MissingConditionValue;
            const field_gop = try parent.eq_branches.getOrPut(self.allocator, step.field_index);
            if (!field_gop.found_existing) {
                field_gop.value_ptr.* = ValueMap.empty;
            }
            var value_map = field_gop.value_ptr;

            if (value_map.get(value)) |existing| return existing;

            const child = try self.allocator.create(Node);
            child.* = .{};
            errdefer {
                child.deinit(self.allocator);
                self.allocator.destroy(child);
            }

            const owned_value = try value.clone(self.allocator);
            errdefer owned_value.deinit(self.allocator);

            try value_map.put(self.allocator, owned_value, child);
            return child;
        }

        const ne = try self.getOrCreateNonEq(parent);
        errdefer {
            if (parent.non_eq) |existing| {
                if (existing.edge_count == 0) {
                    existing.deinit(self.allocator);
                    self.allocator.destroy(existing);
                    parent.non_eq = null;
                }
            }
        }

        switch (edgeKindFor(step)) {
            .eq => unreachable,
            .residual => {
                if (ne.cond_branches.get(step)) |existing| return existing;

                const child = try self.allocator.create(Node);
                child.* = .{};
                errdefer {
                    child.deinit(self.allocator);
                    self.allocator.destroy(child);
                }

                var owned_cond = try step.clone(self.allocator);
                var cond_owned = true;
                errdefer if (cond_owned) owned_cond.deinit(self.allocator);

                try ne.cond_branches.put(self.allocator, owned_cond, child);
                cond_owned = false;
                ne.edge_count += 1;
                return child;
            },
            .in_indexed => {
                if (ne.in_edges.get(step)) |existing| return existing;

                const field_index = step.field_index;
                const value = step.value orelse return error.MissingConditionValue;
                if (value != .array) return error.InvalidConditionValue;
                const arr = value.array;

                const child = try self.allocator.create(Node);
                child.* = .{};
                errdefer {
                    child.deinit(self.allocator);
                    self.allocator.destroy(child);
                }
                errdefer removeFromPostings(self.allocator, ne, field_index, arr, child);

                for (arr, 0..) |elem, k| {
                    var dup = false;
                    for (arr[0..k]) |prev| {
                        if (prev.order(elem) == .eq) {
                            dup = true;
                            break;
                        }
                    }
                    if (dup) continue;

                    const field_gop = try ne.in_postings.getOrPut(self.allocator, field_index);
                    if (!field_gop.found_existing) field_gop.value_ptr.* = .empty;
                    const field_map = ne.in_postings.getPtr(field_index) orelse return error.MissingInPostingsField;
                    try addInPosting(self.allocator, field_map, elem, child);
                }

                var owned_cond = try step.clone(self.allocator);
                var cond_owned = true;
                errdefer if (cond_owned) owned_cond.deinit(self.allocator);

                try ne.in_edges.put(self.allocator, owned_cond, child);
                cond_owned = false;
                ne.edge_count += 1;
                return child;
            },
            .range_indexed => {
                const field_index = step.field_index;
                const value = step.value orelse return error.MissingConditionValue;
                if (value != .scalar) return error.InvalidConditionValue;
                const key_scalar = value.scalar;
                const field_gop = try ne.range_by_field.getOrPut(self.allocator, field_index);
                if (!field_gop.found_existing) field_gop.value_ptr.* = .{};
                const fr = ne.range_by_field.getPtr(field_index) orelse return error.MissingRangeField;
                const list = fr.listFor(step.op) orelse return error.InvalidRangeOperator;
                const pos = lowerBoundEdge(list.items, key_scalar);
                if (pos < list.items.len and list.items[pos].key.order(key_scalar) == .eq) {
                    return list.items[pos].child;
                }

                errdefer {
                    if (ne.range_by_field.getPtr(field_index)) |existing_ranges| {
                        if (existing_ranges.isEmpty()) {
                            if (ne.range_by_field.fetchRemove(field_index)) |rkv| {
                                var rv = rkv.value;
                                rv.deinitBuffers(self.allocator);
                            }
                        }
                    }
                }

                var key_clone = try key_scalar.clone(self.allocator);
                var key_owned = true;
                errdefer if (key_owned) key_clone.deinit(self.allocator);

                const child = try self.allocator.create(Node);
                child.* = .{};
                errdefer {
                    child.deinit(self.allocator);
                    self.allocator.destroy(child);
                }

                try list.insert(self.allocator, pos, .{ .key = key_clone, .child = child });
                key_owned = false;
                ne.edge_count += 1;
                return child;
            },
        }
    }

    fn getOrCreateNonEq(self: *PredicateTrie, parent: *Node) !*NonEqBranches {
        if (parent.non_eq) |ne| return ne;
        const ne = try self.allocator.create(NonEqBranches);
        ne.* = .{};
        parent.non_eq = ne;
        return ne;
    }
};

/// Removes the non-owning `child` pointer from every posting bucket for the
/// unique elements of `arr`. Empty buckets and field maps are freed.
fn removeFromPostings(
    allocator: Allocator,
    ne: *NonEqBranches,
    field_index: usize,
    arr: []const ScalarValue,
    child: *Node,
) void {
    const field_map = ne.in_postings.getPtr(field_index) orelse return;
    for (arr, 0..) |elem, k| {
        var dup = false;
        for (arr[0..k]) |prev| {
            if (prev.order(elem) == .eq) {
                dup = true;
                break;
            }
        }
        if (dup) continue;

        if (field_map.getPtr(elem)) |list| {
            for (list.items, 0..) |ptr, idx| {
                if (ptr == child) {
                    _ = list.swapRemove(idx);
                    break;
                }
            }
            if (list.items.len == 0) {
                if (field_map.fetchRemove(elem)) |kv| {
                    var sk = kv.key;
                    sk.deinit(allocator);
                    var lv = kv.value;
                    lv.deinit(allocator);
                }
            }
        }
    }
    if (field_map.count() == 0) {
        field_map.deinit(allocator);
        _ = ne.in_postings.remove(field_index);
    }
}

/// Adds `child` to the posting bucket for `elem`. On failure the caller's
/// `removeFromPostings` rollback owns bucket cleanup.
fn addInPosting(
    allocator: Allocator,
    field_map: *InPostingsMap,
    elem: ScalarValue,
    child: *Node,
) !void {
    var key_clone = try elem.clone(allocator);
    var key_consumed = false;
    errdefer if (!key_consumed) key_clone.deinit(allocator);

    const gop = try field_map.getOrPut(allocator, key_clone);
    if (gop.found_existing) {
        key_consumed = true;
        key_clone.deinit(allocator);
    } else {
        gop.value_ptr.* = .empty;
        key_consumed = true; // map owns key_clone now
    }
    try gop.value_ptr.append(allocator, child);
}

fn buildPath(
    allocator: Allocator,
    predicate: *const FilterPredicate,
    out: *std.ArrayList(Condition),
) !void {
    out.clearRetainingCapacity();
    const conds = predicate.conditions orelse return;
    try out.appendSlice(allocator, conds);
    std.mem.sort(Condition, out.items, {}, pathConditionLessThan);
}

fn removeAlongPath(
    allocator: Allocator,
    node: *Node,
    path: []const Condition,
    index: usize,
    group_id: u64,
    removed_leaf: *bool,
) bool {
    if (index == path.len) {
        removed_leaf.* = node.leaf_groups.remove(group_id);
        return node.isEmpty();
    }

    const step = path[index];
    if (step.op == .eq) {
        const value = step.value orelse return node.isEmpty();
        const value_map_ptr = node.eq_branches.getPtr(step.field_index) orelse return node.isEmpty();
        const child = value_map_ptr.get(value) orelse return node.isEmpty();

        const child_empty = removeAlongPath(allocator, child, path, index + 1, group_id, removed_leaf);
        if (child_empty) {
            if (value_map_ptr.fetchRemove(value)) |kv| {
                var key = kv.key;
                key.deinit(allocator);
                child.deinit(allocator);
                allocator.destroy(child);
            }
            if (value_map_ptr.count() == 0) {
                value_map_ptr.deinit(allocator);
                _ = node.eq_branches.remove(step.field_index);
            }
        }
        return node.isEmpty();
    }

    const ne = node.non_eq orelse return node.isEmpty();
    const kind = edgeKindFor(step);
    // SAFETY: every switch arm assigns `child` before it is read.
    var child: *Node = undefined;
    var range_pos: usize = 0;

    switch (kind) {
        .eq => unreachable,
        .residual => child = ne.cond_branches.get(step) orelse return node.isEmpty(),
        .in_indexed => child = ne.in_edges.get(step) orelse return node.isEmpty(),
        .range_indexed => {
            const fr = ne.range_by_field.getPtr(step.field_index) orelse return node.isEmpty();
            const list = fr.listFor(step.op) orelse return node.isEmpty();
            const key_value = step.value orelse return node.isEmpty();
            if (key_value != .scalar) return node.isEmpty();
            const key = key_value.scalar;
            const pos = lowerBoundEdge(list.items, key);
            if (pos >= list.items.len or list.items[pos].key.order(key) != .eq) return node.isEmpty();
            child = list.items[pos].child;
            range_pos = pos;
        },
    }

    const child_empty = removeAlongPath(allocator, child, path, index + 1, group_id, removed_leaf);
    if (!child_empty) return node.isEmpty();

    switch (kind) {
        .eq => unreachable,
        .residual => {
            if (ne.cond_branches.fetchRemove(step)) |kv| {
                var k = kv.key;
                k.deinit(allocator);
                child.deinit(allocator);
                allocator.destroy(child);
            }
        },
        .in_indexed => {
            const value = step.value orelse return node.isEmpty();
            if (value != .array) return node.isEmpty();
            removeFromPostings(allocator, ne, step.field_index, value.array, child);
            if (ne.in_edges.fetchRemove(step)) |kv| {
                var k = kv.key;
                k.deinit(allocator);
                child.deinit(allocator);
                allocator.destroy(child);
            }
        },
        .range_indexed => {
            const fr = ne.range_by_field.getPtr(step.field_index) orelse return node.isEmpty();
            const list = fr.listFor(step.op) orelse return node.isEmpty();
            const removed = list.orderedRemove(range_pos);
            var k = removed.key;
            k.deinit(allocator);
            removed.child.deinit(allocator);
            allocator.destroy(removed.child);
            if (fr.isEmpty()) {
                if (ne.range_by_field.fetchRemove(step.field_index)) |rkv| {
                    var rv = rkv.value;
                    rv.deinitBuffers(allocator);
                }
            }
        },
    }

    ne.edge_count -= 1;
    if (ne.edge_count == 0) {
        ne.deinit(allocator);
        allocator.destroy(ne);
        node.non_eq = null;
    }
    return node.isEmpty();
}

fn collectFromNode(
    node: *const Node,
    record: *const Record,
    out: *std.ArrayList(u64),
    allocator: Allocator,
) !void {
    var leaf_it = node.leaf_groups.keyIterator();
    while (leaf_it.next()) |gid| {
        try out.append(allocator, gid.*);
    }

    var eq_it = node.eq_branches.iterator();
    while (eq_it.next()) |field_entry| {
        const field_index = field_entry.key_ptr.*;
        if (field_index >= record.values.len) continue;
        const val = record.values[field_index];
        if (field_entry.value_ptr.get(val)) |child| {
            try collectFromNode(child, record, out, allocator);
        }
    }

    const ne = node.non_eq orelse return;

    var in_it = ne.in_postings.iterator();
    while (in_it.next()) |field_entry| {
        const field_index = field_entry.key_ptr.*;
        if (field_index >= record.values.len) continue;
        const val = record.values[field_index];
        if (val != .scalar) continue;
        if (field_entry.value_ptr.get(val.scalar)) |children| {
            for (children.items) |child| {
                try collectFromNode(child, record, out, allocator);
            }
        }
    }

    var range_it = ne.range_by_field.iterator();
    while (range_it.next()) |field_entry| {
        const field_index = field_entry.key_ptr.*;
        if (field_index >= record.values.len) continue;
        const val = record.values[field_index];
        if (val != .scalar) continue;
        const target = val.scalar;
        const fr = field_entry.value_ptr;

        if (fr.gt.items.len > 0) {
            for (fr.gt.items[0..lowerBoundEdge(fr.gt.items, target)]) |edge| {
                try collectFromNode(edge.child, record, out, allocator);
            }
        }
        if (fr.gte.items.len > 0) {
            for (fr.gte.items[0..upperBoundEdge(fr.gte.items, target)]) |edge| {
                try collectFromNode(edge.child, record, out, allocator);
            }
        }
        if (fr.lt.items.len > 0) {
            for (fr.lt.items[upperBoundEdge(fr.lt.items, target)..]) |edge| {
                try collectFromNode(edge.child, record, out, allocator);
            }
        }
        if (fr.lte.items.len > 0) {
            for (fr.lte.items[lowerBoundEdge(fr.lte.items, target)..]) |edge| {
                try collectFromNode(edge.child, record, out, allocator);
            }
        }
    }

    var cond_it = ne.cond_branches.iterator();
    while (cond_it.next()) |cond_entry| {
        if (try query_eval.evaluateCondition(cond_entry.key_ptr, record)) {
            try collectFromNode(cond_entry.value_ptr.*, record, out, allocator);
        }
    }
}

/// True when AND path is already proven and residual OR (if any) also passes.
pub fn residualMatches(predicate: *const FilterPredicate, record: *const Record) !bool {
    switch (predicate.state) {
        .match_all => return true,
        .match_none => return false,
        .conditional => {},
    }
    // AND already satisfied by the trie walk; only OR residuals remain.
    if (predicate.or_clauses) |clauses| {
        for (clauses) |clause| {
            if (clause.len == 0) continue;
            var clause_matched = false;
            for (clause) |condition| {
                if (try query_eval.evaluateCondition(&condition, record)) {
                    clause_matched = true;
                    break;
                }
            }
            if (!clause_matched) return false;
        }
    }
    return true;
}
