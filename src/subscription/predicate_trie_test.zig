const std = @import("std");

const query_ast = @import("../query/ast.zig");
const query_eval = @import("../query/eval.zig");
const qth = @import("../query/test_helpers.zig");
const schema_types = @import("../schema/types.zig");
const tth = @import("../typed/test_helpers.zig");
const typed = @import("../typed/types.zig");
const predicate_trie = @import("predicate_trie.zig");

const testing = std.testing;
const Condition = query_ast.Condition;
const FilterPredicate = query_ast.FilterPredicate;
const ScalarValue = typed.ScalarValue;
const Value = typed.Value;
const PredicateTrie = predicate_trie.PredicateTrie;

fn listContains(list: *const std.ArrayList(u64), val: u64) bool {
    for (list.items) |item| {
        if (item == val) return true;
    }
    return false;
}

fn expectExactIds(allocator: std.mem.Allocator, matches: *const std.ArrayList(u64), expected: []const u64) !void {
    const actual = try allocator.dupe(u64, matches.items);
    defer allocator.free(actual);
    const exp = try allocator.dupe(u64, expected);
    defer allocator.free(exp);
    std.mem.sort(u64, actual, {}, std.sort.asc(u64));
    std.mem.sort(u64, exp, {}, std.sort.asc(u64));
    try testing.expectEqualSlices(u64, exp, actual);
}

fn intValue(i: i64) Value {
    return .{ .scalar = .{ .integer = i } };
}

fn realValue(r: f64) Value {
    return .{ .scalar = .{ .real = r } };
}

fn textValue(s: []const u8) Value {
    return .{ .scalar = .{ .text = s } };
}

fn boolValue(b: bool) Value {
    return .{ .scalar = .{ .boolean = b } };
}

fn docIdValue(id: typed.DocId) Value {
    return .{ .scalar = .{ .doc_id = id } };
}

fn inValue(allocator: std.mem.Allocator, ints: []const i64) !Value {
    const arr = try allocator.alloc(ScalarValue, ints.len);
    for (ints, 0..) |v, i| arr[i] = .{ .integer = v };
    return .{ .array = arr };
}

/// AND-only oracle: collectMatches never evaluates residual OR clauses.
fn andMatches(predicate: *const FilterPredicate, record: *const typed.Record) !bool {
    const conds = predicate.conditions orelse return true;
    for (conds) |*cond| {
        if (!try query_eval.evaluateCondition(cond, record)) return false;
    }
    return true;
}

test "PredicateDag: shared equality prefix and GC" {
    const allocator = std.testing.allocator;
    var trie = PredicateTrie.init(allocator);
    defer trie.deinit();

    var filter_a = try qth.makeFilterWithConditions(allocator, &[_]Condition{
        .{ .field_index = 3, .op = .eq, .value = tth.valText("active"), .field_type = .text, .items_type = null },
        .{ .field_index = 4, .op = .eq, .value = tth.valInt(1), .field_type = .integer, .items_type = null },
    });
    defer filter_a.deinit(allocator);

    var filter_b = try qth.makeFilterWithConditions(allocator, &[_]Condition{
        .{ .field_index = 3, .op = .eq, .value = tth.valText("active"), .field_type = .text, .items_type = null },
        .{ .field_index = 4, .op = .eq, .value = tth.valInt(2), .field_type = .integer, .items_type = null },
    });
    defer filter_b.deinit(allocator);

    var filter_c = try qth.makeFilterWithConditions(allocator, &[_]Condition{
        .{ .field_index = 3, .op = .eq, .value = tth.valText("active"), .field_type = .text, .items_type = null },
        .{ .field_index = 5, .op = .eq, .value = tth.valInt(7), .field_type = .integer, .items_type = null },
    });
    defer filter_c.deinit(allocator);

    try testing.expect(try trie.insertGroup(1, &filter_a));
    try testing.expect(try trie.insertGroup(2, &filter_b));
    try testing.expect(try trie.insertGroup(3, &filter_c));

    // Shared eq(status)=active node: single field branch under root.
    try testing.expectEqual(@as(u32, 1), trie.root.eq_branches.count());

    var rec_a = try tth.recordFromValues(allocator, &.{
        tth.valText("active"),
        tth.valInt(1),
        tth.valInt(0),
    });
    defer rec_a.deinit(allocator);

    var matches: std.ArrayList(u64) = .empty;
    defer matches.deinit(allocator);
    try trie.collectMatches(&rec_a, &matches, allocator);
    try testing.expect(listContains(&matches, 1));
    try testing.expect(!listContains(&matches, 2));
    try testing.expect(!listContains(&matches, 3));

    var rec_active_other = try tth.recordFromValues(allocator, &.{
        tth.valText("active"),
        tth.valInt(2),
        tth.valInt(7),
    });
    defer rec_active_other.deinit(allocator);
    matches.clearRetainingCapacity();
    try trie.collectMatches(&rec_active_other, &matches, allocator);
    try testing.expect(!listContains(&matches, 1));
    try testing.expect(listContains(&matches, 2));
    try testing.expect(listContains(&matches, 3));

    trie.removeGroup(1, &filter_a);
    trie.removeGroup(2, &filter_b);
    // Shared status=active node remains while C is live.
    try testing.expectEqual(@as(u32, 1), trie.root.eq_branches.count());

    trie.removeGroup(3, &filter_c);
    try testing.expect(trie.isEmpty());
}

test "PredicateDag: match_all and match_none" {
    const allocator = std.testing.allocator;
    var trie = PredicateTrie.init(allocator);
    defer trie.deinit();

    var filter_all = try qth.makeDefaultFilter(allocator);
    defer filter_all.deinit(allocator);
    filter_all.predicate.state = .match_all;

    var filter_none = try qth.makeDefaultFilter(allocator);
    defer filter_none.deinit(allocator);
    filter_none.predicate.state = .match_none;

    try testing.expect(try trie.insertGroup(10, &filter_all));
    try testing.expect(!try trie.insertGroup(11, &filter_none));

    var rec = try tth.recordFromValues(allocator, &.{tth.valText("x")});
    defer rec.deinit(allocator);

    var matches: std.ArrayList(u64) = .empty;
    defer matches.deinit(allocator);
    try trie.collectMatches(&rec, &matches, allocator);
    try testing.expect(listContains(&matches, 10));
    try testing.expect(!listContains(&matches, 11));

    trie.removeGroup(10, &filter_all);
    trie.removeGroup(11, &filter_none);
    try testing.expect(trie.isEmpty());
}

test "PredicateDag: non-eq condition branch" {
    const allocator = std.testing.allocator;
    var trie = PredicateTrie.init(allocator);
    defer trie.deinit();

    var filter = try qth.makeFilterWithConditions(allocator, &[_]Condition{
        .{ .field_index = 3, .op = .gte, .value = tth.valInt(5), .field_type = .integer, .items_type = null },
    });
    defer filter.deinit(allocator);

    try testing.expect(try trie.insertGroup(1, &filter));

    var high = try tth.recordFromValues(allocator, &.{tth.valInt(8)});
    defer high.deinit(allocator);
    var low = try tth.recordFromValues(allocator, &.{tth.valInt(2)});
    defer low.deinit(allocator);

    var matches: std.ArrayList(u64) = .empty;
    defer matches.deinit(allocator);
    try trie.collectMatches(&high, &matches, allocator);
    try testing.expect(listContains(&matches, 1));

    matches.clearRetainingCapacity();
    try trie.collectMatches(&low, &matches, allocator);
    try testing.expect(!listContains(&matches, 1));

    trie.removeGroup(1, &filter);
    try testing.expect(trie.isEmpty());
}

test "PredicateDag: eq then non-eq path order" {
    const allocator = std.testing.allocator;
    var trie = PredicateTrie.init(allocator);
    defer trie.deinit();

    // status eq (tier 0) before age gte (tier 1), regardless of field_index order input.
    var filter = try qth.makeFilterWithConditions(allocator, &[_]Condition{
        .{ .field_index = 4, .op = .gte, .value = tth.valInt(18), .field_type = .integer, .items_type = null },
        .{ .field_index = 3, .op = .eq, .value = tth.valText("active"), .field_type = .text, .items_type = null },
    });
    defer filter.deinit(allocator);

    _ = try trie.insertGroup(1, &filter);
    try testing.expect(trie.root.eq_branches.contains(3));
    try testing.expect(trie.root.non_eq == null);

    var ok = try tth.recordFromValues(allocator, &.{ tth.valText("active"), tth.valInt(20) });
    defer ok.deinit(allocator);
    var bad_status = try tth.recordFromValues(allocator, &.{ tth.valText("draft"), tth.valInt(20) });
    defer bad_status.deinit(allocator);
    var bad_age = try tth.recordFromValues(allocator, &.{ tth.valText("active"), tth.valInt(10) });
    defer bad_age.deinit(allocator);

    var matches: std.ArrayList(u64) = .empty;
    defer matches.deinit(allocator);
    try trie.collectMatches(&ok, &matches, allocator);
    try testing.expect(listContains(&matches, 1));
    matches.clearRetainingCapacity();
    try trie.collectMatches(&bad_status, &matches, allocator);
    try testing.expect(!listContains(&matches, 1));
    matches.clearRetainingCapacity();
    try trie.collectMatches(&bad_age, &matches, allocator);
    try testing.expect(!listContains(&matches, 1));
}

test "PredicateDag: OR clause residual filtering" {
    const allocator = std.testing.allocator;
    var trie = PredicateTrie.init(allocator);
    defer trie.deinit();

    // Filter: status=active AND (owner=1 OR owner=2)
    var filter = try qth.makeFilterWithOrClauses(allocator, &[_]Condition{
        .{ .field_index = 3, .op = .eq, .value = tth.valText("active"), .field_type = .text, .items_type = null },
    }, &[_][]const Condition{
        &[_]Condition{
            .{ .field_index = 4, .op = .eq, .value = tth.valInt(1), .field_type = .integer, .items_type = null },
            .{ .field_index = 4, .op = .eq, .value = tth.valInt(2), .field_type = .integer, .items_type = null },
        },
    });
    defer filter.deinit(allocator);

    try testing.expect(try trie.insertGroup(1, &filter));

    // status=active, owner=1 → AND path matches, OR clause passes
    var rec_match = try tth.recordFromValues(allocator, &.{ tth.valText("active"), tth.valInt(1), tth.valInt(0) });
    defer rec_match.deinit(allocator);
    var matches: std.ArrayList(u64) = .empty;
    defer matches.deinit(allocator);
    try trie.collectMatches(&rec_match, &matches, allocator);
    try testing.expect(listContains(&matches, 1));
    try testing.expect(try predicate_trie.residualMatches(&filter.predicate, &rec_match));

    // status=active, owner=3 → AND path matches, OR clause fails
    var rec_or_fail = try tth.recordFromValues(allocator, &.{ tth.valText("active"), tth.valInt(3), tth.valInt(0) });
    defer rec_or_fail.deinit(allocator);
    matches.clearRetainingCapacity();
    try trie.collectMatches(&rec_or_fail, &matches, allocator);
    try testing.expect(listContains(&matches, 1)); // AND path still matches
    try testing.expect(!try predicate_trie.residualMatches(&filter.predicate, &rec_or_fail)); // OR fails

    // status=draft, owner=1 → AND path fails (trie never reaches leaf)
    var rec_and_fail = try tth.recordFromValues(allocator, &.{ tth.valText("draft"), tth.valInt(1), tth.valInt(0) });
    defer rec_and_fail.deinit(allocator);
    matches.clearRetainingCapacity();
    try trie.collectMatches(&rec_and_fail, &matches, allocator);
    try testing.expect(!listContains(&matches, 1));

    trie.removeGroup(1, &filter);
    try testing.expect(trie.isEmpty());
}

test "PredicateTrie: +0.0 and -0.0 share hash bucket" {
    const allocator = std.testing.allocator;
    var trie = PredicateTrie.init(allocator);
    defer trie.deinit();

    // Insert group with filter: field 3 eq +0.0
    var filter = try qth.makeFilterWithConditions(allocator, &[_]Condition{
        .{ .field_index = 3, .op = .eq, .value = tth.valReal(0.0), .field_type = .real, .items_type = null },
    });
    defer filter.deinit(allocator);

    try testing.expect(try trie.insertGroup(1, &filter));

    // Record with -0.0 must find the +0.0 leaf: proves hash canonicalization.
    var rec = try tth.recordFromValues(allocator, &.{tth.valReal(-0.0)});
    defer rec.deinit(allocator);

    var matches: std.ArrayList(u64) = .empty;
    defer matches.deinit(allocator);
    try trie.collectMatches(&rec, &matches, allocator);
    try testing.expect(listContains(&matches, 1));

    trie.removeGroup(1, &filter);
    try testing.expect(trie.isEmpty());
}

test "PredicateTrie: or_group_count tracks residual OR groups" {
    const allocator = std.testing.allocator;
    var trie = PredicateTrie.init(allocator);
    defer trie.deinit();

    var f1 = try qth.makeFilterWithOrClauses(allocator, &.{}, &[_][]const Condition{
        &[_]Condition{
            .{ .field_index = 4, .op = .eq, .value = tth.valInt(1), .field_type = .integer, .items_type = null },
        },
    });
    defer f1.deinit(allocator);
    var f2 = try qth.makeFilterWithOrClauses(allocator, &[_]Condition{
        .{ .field_index = 3, .op = .eq, .value = tth.valText("active"), .field_type = .text, .items_type = null },
    }, &[_][]const Condition{
        &[_]Condition{
            .{ .field_index = 4, .op = .eq, .value = tth.valInt(2), .field_type = .integer, .items_type = null },
        },
    });
    defer f2.deinit(allocator);
    var f3 = try qth.makeFilterWithConditions(allocator, &[_]Condition{
        .{ .field_index = 3, .op = .eq, .value = tth.valText("active"), .field_type = .text, .items_type = null },
    });
    defer f3.deinit(allocator);

    try testing.expect(try trie.insertGroup(1, &f1));
    try testing.expectEqual(@as(usize, 1), trie.or_group_count);
    try testing.expectEqual(@as(u32, 1), trie.root.leaf_groups.count());

    try testing.expect(try trie.insertGroup(2, &f2));
    try testing.expectEqual(@as(usize, 2), trie.or_group_count);

    try testing.expect(try trie.insertGroup(3, &f3));
    try testing.expectEqual(@as(usize, 2), trie.or_group_count);

    trie.removeGroup(3, &f3);
    try testing.expectEqual(@as(usize, 2), trie.or_group_count);
    trie.removeGroup(999, &f2);
    try testing.expectEqual(@as(usize, 2), trie.or_group_count);

    trie.removeGroup(1, &f1);
    try testing.expectEqual(@as(usize, 1), trie.or_group_count);
    trie.removeGroup(2, &f2);
    try testing.expectEqual(@as(usize, 0), trie.or_group_count);
    try testing.expect(trie.isEmpty());
}

test "PredicateTrie: in index matches membership without duplicates" {
    const allocator = std.testing.allocator;
    var trie = PredicateTrie.init(allocator);
    defer trie.deinit();

    var v1 = try inValue(allocator, &.{ 1, 2, 3 });
    defer v1.deinit(allocator);
    var v2 = try inValue(allocator, &.{ 2, 3, 4 });
    defer v2.deinit(allocator);
    var v3 = try inValue(allocator, &.{5});
    defer v3.deinit(allocator);
    var v4 = try inValue(allocator, &.{ 5, 5 });
    defer v4.deinit(allocator);
    var v_empty = try inValue(allocator, &.{});
    defer v_empty.deinit(allocator);

    var f1 = try qth.makeFilterWithConditions(allocator, &[_]Condition{
        .{ .field_index = 4, .op = .in, .value = v1, .field_type = .integer, .items_type = null },
    });
    defer f1.deinit(allocator);
    var f2 = try qth.makeFilterWithConditions(allocator, &[_]Condition{
        .{ .field_index = 4, .op = .in, .value = v2, .field_type = .integer, .items_type = null },
    });
    defer f2.deinit(allocator);
    var f3 = try qth.makeFilterWithConditions(allocator, &[_]Condition{
        .{ .field_index = 4, .op = .in, .value = v3, .field_type = .integer, .items_type = null },
    });
    defer f3.deinit(allocator);
    var f4 = try qth.makeFilterWithConditions(allocator, &[_]Condition{
        .{ .field_index = 4, .op = .in, .value = v4, .field_type = .integer, .items_type = null },
    });
    defer f4.deinit(allocator);
    var f_empty = try qth.makeFilterWithConditions(allocator, &[_]Condition{
        .{ .field_index = 4, .op = .in, .value = v_empty, .field_type = .integer, .items_type = null },
    });
    defer f_empty.deinit(allocator);

    try testing.expect(try trie.insertGroup(1, &f1));
    try testing.expect(try trie.insertGroup(2, &f2));
    try testing.expect(try trie.insertGroup(3, &f3));
    try testing.expect(try trie.insertGroup(4, &f4));
    try testing.expect(!try trie.insertGroup(5, &f_empty));

    try testing.expectEqual(@as(u32, 4), trie.root.non_eq.?.in_edges.count());
    try testing.expectEqual(@as(u32, 5), trie.root.non_eq.?.in_postings.getPtr(4).?.count());

    var matches: std.ArrayList(u64) = .empty;
    defer matches.deinit(allocator);

    var rec5 = try tth.recordFromValues(allocator, &.{ tth.valInt(0), tth.valInt(5) });
    defer rec5.deinit(allocator);
    try trie.collectMatches(&rec5, &matches, allocator);
    try expectExactIds(allocator, &matches, &.{ 3, 4 });

    var rec2 = try tth.recordFromValues(allocator, &.{ tth.valInt(0), tth.valInt(2) });
    defer rec2.deinit(allocator);
    matches.clearRetainingCapacity();
    try trie.collectMatches(&rec2, &matches, allocator);
    try expectExactIds(allocator, &matches, &.{ 1, 2 });

    var rec1 = try tth.recordFromValues(allocator, &.{ tth.valInt(0), tth.valInt(1) });
    defer rec1.deinit(allocator);
    matches.clearRetainingCapacity();
    try trie.collectMatches(&rec1, &matches, allocator);
    try expectExactIds(allocator, &matches, &.{1});

    var rec_nil = try tth.recordFromValues(allocator, &.{ tth.valInt(0), tth.valNil() });
    defer rec_nil.deinit(allocator);
    matches.clearRetainingCapacity();
    try trie.collectMatches(&rec_nil, &matches, allocator);
    try expectExactIds(allocator, &matches, &.{});

    trie.removeGroup(1, &f1);
    matches.clearRetainingCapacity();
    try trie.collectMatches(&rec2, &matches, allocator);
    try expectExactIds(allocator, &matches, &.{2});

    trie.removeGroup(2, &f2);
    trie.removeGroup(3, &f3);
    matches.clearRetainingCapacity();
    try trie.collectMatches(&rec5, &matches, allocator);
    try expectExactIds(allocator, &matches, &.{4});

    trie.removeGroup(4, &f4);
    try testing.expect(trie.isEmpty());
}

test "PredicateTrie: in index cap boundary and fallback" {
    const allocator = std.testing.allocator;
    var trie = PredicateTrie.init(allocator);
    defer trie.deinit();

    const n128 = predicate_trie.max_indexed_in_items;
    const arr128 = try allocator.alloc(ScalarValue, n128);
    for (arr128, 0..) |*s, i| s.* = .{ .integer = @as(i64, @intCast(i + 1)) };
    var v128 = Value{ .array = arr128 };
    defer v128.deinit(allocator);

    const arr129 = try allocator.alloc(ScalarValue, n128 + 1);
    for (arr129, 0..) |*s, i| s.* = .{ .integer = @as(i64, @intCast(i + 1)) };
    var v129 = Value{ .array = arr129 };
    defer v129.deinit(allocator);

    var filter128 = try qth.makeFilterWithConditions(allocator, &[_]Condition{
        .{ .field_index = 3, .op = .in, .value = v128, .field_type = .integer, .items_type = null },
    });
    defer filter128.deinit(allocator);
    var filter129 = try qth.makeFilterWithConditions(allocator, &[_]Condition{
        .{ .field_index = 3, .op = .in, .value = v129, .field_type = .integer, .items_type = null },
    });
    defer filter129.deinit(allocator);

    try testing.expect(try trie.insertGroup(1, &filter128));
    try testing.expect(try trie.insertGroup(2, &filter129));

    try testing.expectEqual(@as(u32, 1), trie.root.non_eq.?.in_edges.count());
    try testing.expectEqual(@as(u32, 1), trie.root.non_eq.?.cond_branches.count());

    var matches: std.ArrayList(u64) = .empty;
    defer matches.deinit(allocator);

    var rec128 = try tth.recordFromValues(allocator, &.{tth.valInt(128)});
    defer rec128.deinit(allocator);
    try trie.collectMatches(&rec128, &matches, allocator);
    try expectExactIds(allocator, &matches, &.{ 1, 2 });

    var rec129 = try tth.recordFromValues(allocator, &.{tth.valInt(129)});
    defer rec129.deinit(allocator);
    matches.clearRetainingCapacity();
    try trie.collectMatches(&rec129, &matches, allocator);
    try expectExactIds(allocator, &matches, &.{2});

    var rec100 = try tth.recordFromValues(allocator, &.{tth.valInt(100)});
    defer rec100.deinit(allocator);
    matches.clearRetainingCapacity();
    try trie.collectMatches(&rec100, &matches, allocator);
    try expectExactIds(allocator, &matches, &.{ 1, 2 });

    trie.removeGroup(1, &filter128);
    trie.removeGroup(2, &filter129);
    try testing.expect(trie.isEmpty());
}

fn runRangeCase(
    allocator: std.mem.Allocator,
    field_type: schema_types.FieldType,
    keys: []const Value,
    probes: []const Value,
) !void {
    var trie = PredicateTrie.init(allocator);
    defer trie.deinit();

    const ops = [_]query_ast.Operator{ .gt, .gte, .lt, .lte };
    const group_count = ops.len * keys.len + 1; // + isNull group
    var filters = try allocator.alloc(query_ast.QueryFilter, group_count);
    var initialized: usize = 0;
    defer {
        for (filters[0..initialized]) |*f| f.deinit(allocator);
        allocator.free(filters);
    }

    var gid: u64 = 1;
    for (ops) |op| {
        for (keys) |key| {
            filters[initialized] = try qth.makeFilterWithConditions(allocator, &[_]Condition{
                .{ .field_index = 3, .op = op, .value = key, .field_type = field_type, .items_type = null },
            });
            initialized += 1;
            try testing.expect(try trie.insertGroup(gid, &filters[initialized - 1]));
            gid += 1;
        }
    }
    filters[initialized] = try qth.makeFilterWithConditions(allocator, &[_]Condition{
        .{ .field_index = 3, .op = .isNull, .value = null, .field_type = field_type, .items_type = null },
    });
    initialized += 1;
    try testing.expect(try trie.insertGroup(gid, &filters[initialized - 1]));

    const all_ids = try allocator.alloc(u64, group_count);
    defer allocator.free(all_ids);
    for (all_ids, 0..) |*id, i| id.* = i + 1;

    var matches: std.ArrayList(u64) = .empty;
    defer matches.deinit(allocator);

    for (probes) |probe| {
        var rec = try tth.recordFromValues(allocator, &.{probe});
        defer rec.deinit(allocator);

        matches.clearRetainingCapacity();
        try trie.collectMatches(&rec, &matches, allocator);

        var expected: std.ArrayList(u64) = .empty;
        defer expected.deinit(allocator);
        for (all_ids) |id| {
            if (try andMatches(&filters[id - 1].predicate, &rec)) try expected.append(allocator, id);
        }
        try expectExactIds(allocator, &matches, expected.items);
    }

    // Absent field: range ops false, isNull true.
    {
        var values = [_]Value{};
        const rec = typed.Record{ .values = &values };
        matches.clearRetainingCapacity();
        try trie.collectMatches(&rec, &matches, allocator);
        try expectExactIds(allocator, &matches, &.{@as(u64, @intCast(group_count))});
    }

    for (all_ids) |id| trie.removeGroup(id, &filters[id - 1]);
    try testing.expect(trie.isEmpty());
}

test "PredicateTrie: range index boundaries, operators, types and NULL" {
    const allocator = std.testing.allocator;

    const int_keys = [_]Value{ intValue(5), intValue(10), intValue(20) };
    const int_probes = [_]Value{
        intValue(4),  intValue(5),  intValue(6),  intValue(9),  intValue(10),
        intValue(11), intValue(19), intValue(20), intValue(21),
    };
    try runRangeCase(allocator, .integer, &int_keys, &int_probes);

    const real_keys = [_]Value{ realValue(5.0), realValue(10.0), realValue(20.0) };
    const real_probes = [_]Value{
        realValue(4.5),  realValue(5.0),  realValue(6.0),  realValue(9.5),
        realValue(10.0), realValue(11.0), realValue(19.5), realValue(20.0),
        realValue(21.0),
    };
    try runRangeCase(allocator, .real, &real_keys, &real_probes);

    const text_keys = [_]Value{ textValue("a"), textValue("b"), textValue("c") };
    const text_probes = [_]Value{
        textValue(""),   textValue("a"), textValue("aa"), textValue("b"),
        textValue("bb"), textValue("c"), textValue("d"),
    };
    try runRangeCase(allocator, .text, &text_keys, &text_probes);

    const bool_keys = [_]Value{ boolValue(false), boolValue(true) };
    const bool_probes = [_]Value{ boolValue(false), boolValue(true) };
    try runRangeCase(allocator, .boolean, &bool_keys, &bool_probes);

    const doc_id_keys = [_]Value{ docIdValue(5), docIdValue(10), docIdValue(20) };
    const doc_id_probes = [_]Value{
        docIdValue(4),  docIdValue(5),  docIdValue(6),  docIdValue(9),
        docIdValue(10), docIdValue(11), docIdValue(19), docIdValue(20),
        docIdValue(21),
    };
    try runRangeCase(allocator, .doc_id, &doc_id_keys, &doc_id_probes);
}

test "PredicateTrie: range index treats -0.0 and +0.0 as equal" {
    const allocator = std.testing.allocator;
    var trie = PredicateTrie.init(allocator);
    defer trie.deinit();

    var gte = try qth.makeFilterWithConditions(allocator, &[_]Condition{
        .{ .field_index = 3, .op = .gte, .value = realValue(0.0), .field_type = .real, .items_type = null },
    });
    defer gte.deinit(allocator);
    var gt = try qth.makeFilterWithConditions(allocator, &[_]Condition{
        .{ .field_index = 3, .op = .gt, .value = realValue(0.0), .field_type = .real, .items_type = null },
    });
    defer gt.deinit(allocator);

    try testing.expect(try trie.insertGroup(1, &gte));
    try testing.expect(try trie.insertGroup(2, &gt));

    var rec = try tth.recordFromValues(allocator, &.{tth.valReal(-0.0)});
    defer rec.deinit(allocator);
    var matches: std.ArrayList(u64) = .empty;
    defer matches.deinit(allocator);
    try trie.collectMatches(&rec, &matches, allocator);
    try expectExactIds(allocator, &matches, &.{1});

    trie.removeGroup(1, &gte);
    trie.removeGroup(2, &gt);
    try testing.expect(trie.isEmpty());
}

test "PredicateTrie: mixed multi-level paths with shared eq, in, and range prefixes" {
    const allocator = std.testing.allocator;
    var trie = PredicateTrie.init(allocator);
    defer trie.deinit();

    var room_values = try inValue(allocator, &.{ 1, 2 });
    defer room_values.deinit(allocator);

    var filters: [7]query_ast.QueryFilter = undefined;
    var initialized: usize = 0;
    defer {
        for (filters[0..initialized]) |*f| f.deinit(allocator);
    }

    filters[0] = try qth.makeFilterWithConditions(allocator, &[_]Condition{
        .{ .field_index = 3, .op = .eq, .value = textValue("a"), .field_type = .text, .items_type = null },
        .{ .field_index = 4, .op = .gte, .value = intValue(10), .field_type = .integer, .items_type = null },
        .{ .field_index = 4, .op = .lt, .value = intValue(20), .field_type = .integer, .items_type = null },
    });
    initialized += 1;
    filters[1] = try qth.makeFilterWithConditions(allocator, &[_]Condition{
        .{ .field_index = 3, .op = .eq, .value = textValue("a"), .field_type = .text, .items_type = null },
        .{ .field_index = 4, .op = .gte, .value = intValue(10), .field_type = .integer, .items_type = null },
        .{ .field_index = 4, .op = .lt, .value = intValue(30), .field_type = .integer, .items_type = null },
    });
    initialized += 1;
    filters[2] = try qth.makeFilterWithConditions(allocator, &[_]Condition{
        .{ .field_index = 3, .op = .eq, .value = textValue("b"), .field_type = .text, .items_type = null },
        .{ .field_index = 4, .op = .gte, .value = intValue(10), .field_type = .integer, .items_type = null },
        .{ .field_index = 4, .op = .lt, .value = intValue(20), .field_type = .integer, .items_type = null },
    });
    initialized += 1;
    filters[3] = try qth.makeFilterWithConditions(allocator, &[_]Condition{
        .{ .field_index = 4, .op = .gte, .value = intValue(10), .field_type = .integer, .items_type = null },
    });
    initialized += 1;
    filters[4] = try qth.makeFilterWithConditions(allocator, &[_]Condition{
        .{ .field_index = 3, .op = .in, .value = room_values, .field_type = .integer, .items_type = null },
        .{ .field_index = 4, .op = .gte, .value = intValue(5), .field_type = .integer, .items_type = null },
    });
    initialized += 1;
    filters[5] = try qth.makeFilterWithConditions(allocator, &[_]Condition{
        .{ .field_index = 3, .op = .in, .value = room_values, .field_type = .integer, .items_type = null },
        .{ .field_index = 4, .op = .lt, .value = intValue(10), .field_type = .integer, .items_type = null },
    });
    initialized += 1;
    filters[6] = try qth.makeFilterWithOrClauses(allocator, &.{}, &[_][]const Condition{
        &[_]Condition{
            .{ .field_index = 4, .op = .gte, .value = intValue(100), .field_type = .integer, .items_type = null },
        },
    });
    initialized += 1;

    for (&filters, 0..) |*f, i| {
        try testing.expect(try trie.insertGroup(i + 1, f));
    }

    var prng = std.Random.DefaultPrng.init(0xB303);
    const rng = prng.random();
    var matches: std.ArrayList(u64) = .empty;
    defer matches.deinit(allocator);
    var expected: std.ArrayList(u64) = .empty;
    defer expected.deinit(allocator);

    const slot3_choices = [_]Value{
        tth.valNil(),   intValue(1),    intValue(2),    intValue(3),
        textValue("a"), textValue("b"), textValue("c"),
    };

    for (0..1000) |_| {
        const v3 = slot3_choices[rng.intRangeLessThan(usize, 0, slot3_choices.len)];
        const v4 = if (rng.intRangeLessThan(u8, 0, 8) == 0)
            tth.valNil()
        else
            intValue(rng.intRangeAtMost(i64, -10, 130));
        var rec = try tth.recordFromValues(allocator, &.{ v3, v4 });
        defer rec.deinit(allocator);

        matches.clearRetainingCapacity();
        try trie.collectMatches(&rec, &matches, allocator);
        expected.clearRetainingCapacity();
        for (&filters, 0..) |*f, i| {
            if (try andMatches(&f.predicate, &rec)) try expected.append(allocator, i + 1);
        }
        try expectExactIds(allocator, &matches, expected.items);
    }

    // Random removal order: every probe must keep matching exactly the
    // remaining AND-true groups, and the trie must end empty.
    var probes: [32]typed.Record = undefined;
    var probes_initialized: usize = 0;
    defer {
        for (probes[0..probes_initialized]) |*r| r.deinit(allocator);
    }
    for (&probes) |*slot| {
        const v3 = slot3_choices[rng.intRangeLessThan(usize, 0, slot3_choices.len)];
        const v4 = if (rng.intRangeLessThan(u8, 0, 8) == 0)
            tth.valNil()
        else
            intValue(rng.intRangeAtMost(i64, -10, 130));
        slot.* = try tth.recordFromValues(allocator, &.{ v3, v4 });
        probes_initialized += 1;
    }

    var removed: [filters.len]bool = @splat(false);
    var order = [_]usize{ 0, 1, 2, 3, 4, 5, 6 };
    rng.shuffle(usize, &order);
    for (order) |idx| {
        trie.removeGroup(idx + 1, &filters[idx]);
        removed[idx] = true;

        for (&probes) |*rec| {
            matches.clearRetainingCapacity();
            try trie.collectMatches(rec, &matches, allocator);
            expected.clearRetainingCapacity();
            for (&filters, 0..) |*f, i| {
                if (!removed[i] and try andMatches(&f.predicate, rec)) {
                    try expected.append(allocator, i + 1);
                }
            }
            try expectExactIds(allocator, &matches, expected.items);
        }
    }
    try testing.expect(trie.isEmpty());
}
