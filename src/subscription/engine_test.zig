const std = @import("std");

const query_ast = @import("../query/ast.zig");
const qth = @import("../query/test_helpers.zig");
const schema_helpers = @import("../schema/test_helpers.zig");
const sth = @import("../storage_engine_test_helpers.zig");
const tth = @import("../typed/test_helpers.zig");
const typed = @import("../typed/types.zig");
const subscription_engine = @import("engine.zig");
const engine_test_helpers = @import("engine_test_helpers.zig");
const predicate_trie = @import("predicate_trie.zig");

const testing = std.testing;
const Condition = query_ast.Condition;
const SubscriptionEngine = subscription_engine.SubscriptionEngine;

test "SubscriptionEngine: basic subscribe and match" {
    const allocator = std.heap.smp_allocator;
    var engine = SubscriptionEngine.init(testing.io, allocator);
    defer engine.deinit();

    var schema = try sth.createSchema(allocator, &.{
        schema_helpers.makeTable("items", &.{
            schema_helpers.makeField("status", .text),
        }),
    });
    defer schema.deinit();

    var filter = try qth.makeFilterWithConditions(allocator, &[_]query_ast.Condition{
        .{ .field_index = 3, .op = .eq, .value = tth.valText("active"), .field_type = .text, .items_type = null },
    });
    defer filter.deinit(allocator);

    // Subscribe
    _ = try engine.subscribe(1, (schema.table("items") orelse return error.TestExpectedValue).index, filter, 1, 100, 0);

    // Duplicate subscribe must return error
    try testing.expectError(error.AlreadySubscribed, engine.subscribe(1, (schema.table("items") orelse return error.TestExpectedValue).index, filter, 1, 100, 0));

    // Create a matching record change
    var new_record = try tth.recordFromValues(allocator, &.{tth.valText("active")});
    defer new_record.deinit(allocator);

    const change = subscription_engine.RecordChange{
        .namespace_id = 1,
        .table_index = (schema.table("items") orelse return error.TestExpectedValue).index,
        .new_record = new_record,
        .old_record = null,
    };

    const matches = try engine.handleRecordChange(change, allocator);
    defer allocator.free(matches);

    try testing.expectEqual(@as(usize, 1), matches.len);
    try testing.expectEqual(@as(u64, 1), matches[0].connection_id);
    try testing.expectEqual(@as(u64, 100), matches[0].subscription_id);
}

test "SubscriptionEngine: group sharing" {
    const allocator = std.heap.smp_allocator;
    var engine = SubscriptionEngine.init(testing.io, allocator);
    defer engine.deinit();

    var filter = try qth.makeFilterWithConditions(allocator, &[_]query_ast.Condition{
        .{ .field_index = 3, .op = .gt, .value = tth.valInt(18), .field_type = .integer, .items_type = null },
    });
    defer filter.deinit(allocator);

    var schema = try sth.createSchema(allocator, &.{
        schema_helpers.makeTable("coll", &.{
            schema_helpers.makeField("age", .integer),
        }),
    });
    defer schema.deinit();

    // Two different subscribers for EXACTLY the same filter
    _ = try engine.subscribe(2, (schema.table("coll") orelse return error.TestExpectedValue).index, filter, 1, 101, 0);
    _ = try engine.subscribe(2, (schema.table("coll") orelse return error.TestExpectedValue).index, filter, 2, 102, 0);

    try testing.expectEqual(@as(u32, 1), engine_test_helpers.groupCount(&engine));
}

test "SubscriptionEngine: stripe assignment is deterministic and spreads sparse namespace ids" {
    const allocator = std.heap.smp_allocator;
    var engine = SubscriptionEngine.init(testing.io, allocator);
    defer engine.deinit();

    try testing.expectEqual(engine.stripeIndex(5, 3), engine.stripeIndex(5, 3));
    try testing.expect(engine.stripeIndex(0, 0) != engine.stripeIndex(64, 0));
    try testing.expect(engine.stripeIndex(64, 0) != engine.stripeIndex(128, 0));
    try testing.expect(engine.stripeIndex(0, 0) != engine.stripeIndex(128, 0));

    var counts: [subscription_engine.collection_stripe_count]u32 = @splat(0);
    for (0..4096) |i| {
        const namespace_id: i64 = @intCast(i * 64);
        const table_index: usize = i % 7;
        counts[engine.stripeIndex(namespace_id, table_index)] += 1;
    }

    var used: usize = 0;
    var max_count: u32 = 0;
    for (counts) |count| {
        if (count > 0) used += 1;
        max_count = @max(max_count, count);
    }
    try testing.expectEqual(@as(usize, subscription_engine.collection_stripe_count), used);
    try testing.expect(max_count <= 128);
}

test "SubscriptionEngine: identical filters stay isolated by collection" {
    const allocator = std.heap.smp_allocator;
    var engine = SubscriptionEngine.init(testing.io, allocator);
    defer engine.deinit();

    var filter = try qth.makeFilterWithConditions(allocator, &[_]query_ast.Condition{
        .{ .field_index = 3, .op = .eq, .value = tth.valText("active"), .field_type = .text, .items_type = null },
    });
    defer filter.deinit(allocator);

    try engine.subscribe(1, 0, filter, 1, 101, 0);
    try engine.subscribe(1, 1, filter, 2, 102, 0);
    try engine.subscribe(2, 0, filter, 3, 103, 0);
    try testing.expectEqual(@as(u32, 3), engine_test_helpers.groupsByFilterCount(&engine));

    var record = try tth.recordFromValues(allocator, &.{tth.valText("active")});
    defer record.deinit(allocator);

    const cases = [_]struct { namespace_id: i64, table_index: usize, subscription_id: u64 }{
        .{ .namespace_id = 1, .table_index = 0, .subscription_id = 101 },
        .{ .namespace_id = 1, .table_index = 1, .subscription_id = 102 },
        .{ .namespace_id = 2, .table_index = 0, .subscription_id = 103 },
    };
    for (cases) |case| {
        const matches = try engine.handleRecordChange(.{
            .namespace_id = case.namespace_id,
            .table_index = case.table_index,
            .new_record = record,
            .old_record = null,
        }, allocator);
        defer allocator.free(matches);
        try testing.expectEqual(@as(usize, 1), matches.len);
        try testing.expectEqual(case.subscription_id, matches[0].subscription_id);
    }
}

test "SubscriptionEngine: unsubscribe clean up" {
    const allocator = std.heap.smp_allocator;
    var engine = SubscriptionEngine.init(testing.io, allocator);
    defer engine.deinit();

    var filter = try qth.makeFilterWithConditions(allocator, &[_]query_ast.Condition{
        .{ .field_index = 3, .op = .isNotNull, .value = null, .field_type = .text, .items_type = null },
    });
    defer filter.deinit(allocator);

    var schema = try sth.createSchema(allocator, &.{
        schema_helpers.makeTable("c", &.{}),
    });
    defer schema.deinit();

    _ = try engine.subscribe(3, (schema.table("c") orelse return error.TestExpectedValue).index, filter, 1, 1, 0);
    try testing.expectEqual(@as(u32, 1), engine_test_helpers.groupCount(&engine));

    engine.unsubscribe(1, 1);
    try testing.expectEqual(@as(u32, 0), engine_test_helpers.groupCount(&engine));
    try testing.expectEqual(@as(u32, 0), engine_test_helpers.groupsByFilterCount(&engine));
}

test "SubscriptionEngine: subscribe/unsubscribe state consistency across all indexes" {
    const allocator = std.heap.smp_allocator;
    var engine = SubscriptionEngine.init(testing.io, allocator);
    defer engine.deinit();

    var filter = try qth.makeFilterWithConditions(allocator, &[_]query_ast.Condition{
        .{ .field_index = 3, .op = .isNotNull, .value = null, .field_type = .text, .items_type = null },
    });
    defer filter.deinit(allocator);

    var schema = try sth.createSchema(allocator, &.{
        schema_helpers.makeTable("items", &.{}),
    });
    defer schema.deinit();

    const table_index = (schema.table("items") orelse return error.TestExpectedValue).index;
    const coll_key = subscription_engine.CollectionKey{ .namespace_id = 1, .table_index = table_index };

    // --- Single subscriber: full lifecycle ---
    _ = try engine.subscribe(1, table_index, filter, 10, 100, 0);

    // After successful subscribe: all indexes must be consistent
    try testing.expectEqual(@as(u32, 1), engine_test_helpers.groupCount(&engine));
    try testing.expectEqual(@as(u32, 1), engine_test_helpers.groupsByFilterCount(&engine));
    try testing.expect(engine_test_helpers.trieFor(&engine, coll_key) != null);
    try testing.expect(engine.active_subs.get(.{ .connection_id = 10, .id = 100 }) != null);

    engine.unsubscribe(10, 100);

    // After unsubscribe: all indexes must be clean
    try testing.expectEqual(@as(u32, 0), engine_test_helpers.groupCount(&engine));
    try testing.expectEqual(@as(u32, 0), engine_test_helpers.groupsByFilterCount(&engine));
    try testing.expect(engine_test_helpers.trieFor(&engine, coll_key) == null);
    try testing.expect(engine.active_subs.get(.{ .connection_id = 10, .id = 100 }) == null);

    // --- Multi-subscriber: partial unsubscribe preserves group ---
    var filter2 = try qth.makeFilterWithConditions(allocator, &[_]query_ast.Condition{
        .{ .field_index = 3, .op = .isNotNull, .value = null, .field_type = .text, .items_type = null },
    });
    defer filter2.deinit(allocator);

    _ = try engine.subscribe(1, table_index, filter2, 20, 200, 0);
    _ = try engine.subscribe(1, table_index, filter2, 30, 300, 0);

    // Group has 2 subscribers
    const grp = engine_test_helpers.groupById(&engine, 2) orelse return error.TestExpectedValue;
    try testing.expectEqual(@as(u32, 2), grp.subscribers.count());

    // Unsubscribe one: group must survive
    engine.unsubscribe(20, 200);
    try testing.expectEqual(@as(u32, 1), engine_test_helpers.groupCount(&engine));
    try testing.expectEqual(@as(u32, 1), engine_test_helpers.groupsByFilterCount(&engine));
    try testing.expect(engine_test_helpers.trieFor(&engine, coll_key) != null);
    try testing.expect(engine.active_subs.get(.{ .connection_id = 20, .id = 200 }) == null);
    try testing.expect(engine.active_subs.get(.{ .connection_id = 30, .id = 300 }) != null);

    // Unsubscribe last: group must be torn down completely
    engine.unsubscribe(30, 300);
    try testing.expectEqual(@as(u32, 0), engine_test_helpers.groupCount(&engine));
    try testing.expectEqual(@as(u32, 0), engine_test_helpers.groupsByFilterCount(&engine));
    try testing.expect(engine_test_helpers.trieFor(&engine, coll_key) == null);
    try testing.expect(engine.active_subs.get(.{ .connection_id = 30, .id = 300 }) == null);
}

test "SubscriptionEngine: evaluatePredicate: startsWith operator" {
    const allocator = std.heap.smp_allocator;

    var filter = try qth.makeFilterWithConditions(allocator, &[_]query_ast.Condition{
        .{ .field_index = 3, .op = .startsWith, .value = tth.valText("Al"), .field_type = .text, .items_type = null },
    });
    defer filter.deinit(allocator);

    var row1 = try tth.recordFromValues(allocator, &.{tth.valText("Alice")});
    defer row1.deinit(allocator);

    var row2 = try tth.recordFromValues(allocator, &.{tth.valText("Bob")});
    defer row2.deinit(allocator);

    try testing.expect(try qth.evaluatePredicate(&filter.predicate, &row1));
    try testing.expect(!try qth.evaluatePredicate(&filter.predicate, &row2));
}

test "SubscriptionEngine: canonical filter key includes values" {
    const allocator = std.heap.smp_allocator;
    var engine = SubscriptionEngine.init(testing.io, allocator);
    defer engine.deinit();

    var filter1 = try qth.makeFilterWithConditions(allocator, &[_]query_ast.Condition{
        .{ .field_index = 3, .op = .eq, .value = tth.valText("active"), .field_type = .text, .items_type = null },
    });
    defer filter1.deinit(allocator);

    var filter2 = try qth.makeFilterWithConditions(allocator, &[_]query_ast.Condition{
        .{ .field_index = 3, .op = .eq, .value = tth.valText("inactive"), .field_type = .text, .items_type = null },
    });
    defer filter2.deinit(allocator);

    var schema = try sth.createSchema(allocator, &.{
        schema_helpers.makeTable("items", &.{}),
    });
    defer schema.deinit();

    // Subscribe with different values
    _ = try engine.subscribe(1, (schema.table("items") orelse return error.TestExpectedValue).index, filter1, 1, 101, 0);
    _ = try engine.subscribe(1, (schema.table("items") orelse return error.TestExpectedValue).index, filter2, 2, 102, 0);

    // If they share the same key, they will be in the same group.
    // They SHOULD be in different groups because the values are different.
    try testing.expectEqual(@as(u32, 2), engine_test_helpers.groupCount(&engine));
    try testing.expectEqual(@as(u32, 2), engine.active_subs.count());
}

test "SubscriptionEngine: canonical key normalizes array contents" {
    const allocator = std.heap.smp_allocator;

    // Distinguishes same-length array contents
    {
        var engine = SubscriptionEngine.init(testing.io, allocator);
        defer engine.deinit();

        const in_val_1 = try tth.valArray(allocator, &[_]typed.ScalarValue{
            .{ .text = "a" },
        });
        defer in_val_1.deinit(allocator);
        const in_val_2 = try tth.valArray(allocator, &[_]typed.ScalarValue{
            .{ .text = "b" },
        });
        defer in_val_2.deinit(allocator);

        var filter1 = try qth.makeFilterWithConditions(allocator, &[_]query_ast.Condition{
            .{ .field_index = 3, .op = .in, .value = in_val_1, .field_type = .text, .items_type = null },
        });
        defer filter1.deinit(allocator);

        var filter2 = try qth.makeFilterWithConditions(allocator, &[_]query_ast.Condition{
            .{ .field_index = 3, .op = .in, .value = in_val_2, .field_type = .text, .items_type = null },
        });
        defer filter2.deinit(allocator);

        var schema = try sth.createSchema(allocator, &.{
            schema_helpers.makeTable("users", &.{}),
        });
        defer schema.deinit();

        _ = try engine.subscribe(1, (schema.table("users") orelse return error.TestExpectedValue).index, filter1, 1, 101, 0);
        _ = try engine.subscribe(1, (schema.table("users") orelse return error.TestExpectedValue).index, filter2, 2, 102, 0);

        try testing.expectEqual(@as(u32, 2), engine_test_helpers.groupCount(&engine));
        try testing.expectEqual(@as(u32, 2), engine.active_subs.count());
    }

    // Normalizes different-order integer arrays to same group
    {
        var engine = SubscriptionEngine.init(testing.io, allocator);
        defer engine.deinit();

        const in_val_1 = try tth.valArray(allocator, &[_]typed.ScalarValue{
            .{ .integer = 1 },
            .{ .integer = 2 },
            .{ .integer = 3 },
        });
        defer in_val_1.deinit(allocator);
        const in_val_2 = try tth.valArray(allocator, &[_]typed.ScalarValue{
            .{ .integer = 3 },
            .{ .integer = 1 },
            .{ .integer = 2 },
        });
        defer in_val_2.deinit(allocator);

        var filter1 = try qth.makeFilterWithConditions(allocator, &[_]query_ast.Condition{
            .{ .field_index = 0, .op = .in, .value = in_val_1, .field_type = .integer, .items_type = null },
        });
        defer filter1.deinit(allocator);

        var filter2 = try qth.makeFilterWithConditions(allocator, &[_]query_ast.Condition{
            .{ .field_index = 0, .op = .in, .value = in_val_2, .field_type = .integer, .items_type = null },
        });
        defer filter2.deinit(allocator);

        var schema = try sth.createSchema(allocator, &.{
            schema_helpers.makeTable("coll", &.{}),
        });
        defer schema.deinit();

        _ = try engine.subscribe(2, (schema.table("coll") orelse return error.TestExpectedValue).index, filter1, 1, 101, 0);
        _ = try engine.subscribe(2, (schema.table("coll") orelse return error.TestExpectedValue).index, filter2, 2, 102, 0);

        try testing.expectEqual(@as(u32, 1), engine_test_helpers.groupCount(&engine));
        try testing.expectEqual(@as(u32, 2), engine.active_subs.count());
    }
}

test "SubscriptionEngine: canonical key keeps integer and real distinct" {
    const allocator = std.heap.smp_allocator;
    var engine = SubscriptionEngine.init(testing.io, allocator);
    defer engine.deinit();

    var filter_int = try qth.makeFilterWithConditions(allocator, &[_]query_ast.Condition{
        .{ .field_index = 3, .op = .eq, .value = tth.valInt(1), .field_type = .integer, .items_type = null },
    });
    defer filter_int.deinit(allocator);

    var filter_real = try qth.makeFilterWithConditions(allocator, &[_]query_ast.Condition{
        .{ .field_index = 3, .op = .eq, .value = tth.valReal(1.0), .field_type = .real, .items_type = null },
    });
    defer filter_real.deinit(allocator);

    var schema = try sth.createSchema(allocator, &.{
        schema_helpers.makeTable("scores", &.{}),
    });
    defer schema.deinit();

    _ = try engine.subscribe(1, (schema.table("scores") orelse return error.TestExpectedValue).index, filter_int, 1, 201, 0);
    _ = try engine.subscribe(1, (schema.table("scores") orelse return error.TestExpectedValue).index, filter_real, 2, 202, 0);

    try testing.expectEqual(@as(u32, 2), engine_test_helpers.groupCount(&engine));
}

test "SubscriptionEngine: handleRecordChange with long namespace/collection (heap key)" {
    const allocator = std.heap.smp_allocator;
    var engine = SubscriptionEngine.init(testing.io, allocator);
    defer engine.deinit();
    const long_coll = &@as([150:0]u8, @splat('b'));
    // combined length (150 + 1 + 150 = 301) will be > 256 stack buffer

    var filter = try qth.makeDefaultFilter(allocator);
    defer filter.deinit(allocator);
    const table = try schema_helpers.makeTableAlloc(allocator, long_coll, &.{});
    defer {
        allocator.free(table.name);
        allocator.free(table.name_quoted);
    }
    var schema = try sth.createSchema(allocator, &[_]sth.Table{table});
    defer schema.deinit();

    _ = try engine.subscribe(999, (schema.table(long_coll) orelse return error.TestExpectedValue).index, filter, 1, 100, 0);

    var new_record = try tth.recordFromValues(allocator, &.{});
    defer new_record.deinit(allocator);

    const change = subscription_engine.RecordChange{
        .namespace_id = 999,
        .table_index = (schema.table(long_coll) orelse return error.TestExpectedValue).index,
        .new_record = new_record,
        .old_record = null,
    };

    const matches = try engine.handleRecordChange(change, allocator);
    defer allocator.free(matches);

    try testing.expectEqual(@as(usize, 1), matches.len);
    try testing.expectEqual(@as(u64, 1), matches[0].connection_id);
    try testing.expectEqual(@as(u64, 100), matches[0].subscription_id);
}

test "SubscriptionEngine: evaluatePredicate: case-insensitive contains/startsWith/endsWith" {
    const allocator = std.heap.smp_allocator;

    const val = tth.valText("Al");

    var filter_starts_with = try qth.makeFilterWithConditions(allocator, &[_]query_ast.Condition{
        .{ .field_index = 3, .op = .startsWith, .value = val, .field_type = .text, .items_type = null },
    });
    defer filter_starts_with.deinit(allocator);

    var filter_ends_with = try qth.makeFilterWithConditions(allocator, &[_]query_ast.Condition{
        .{ .field_index = 3, .op = .endsWith, .value = val, .field_type = .text, .items_type = null },
    });
    defer filter_ends_with.deinit(allocator);

    var filter_contains = try qth.makeFilterWithConditions(allocator, &[_]query_ast.Condition{
        .{ .field_index = 3, .op = .contains, .value = val, .field_type = .text, .items_type = null },
    });
    defer filter_contains.deinit(allocator);

    // Case-insensitive startsWith
    {
        var r = try tth.recordFromValues(allocator, &.{tth.valText("aLiCe")});
        defer r.deinit(allocator);
        try testing.expect(try qth.evaluatePredicate(&filter_starts_with.predicate, &r));
    }

    // Case-insensitive endsWith
    {
        var r = try tth.recordFromValues(allocator, &.{tth.valText("reAL")});
        defer r.deinit(allocator);
        try testing.expect(try qth.evaluatePredicate(&filter_ends_with.predicate, &r));
    }

    // Case-insensitive contains
    {
        var r = try tth.recordFromValues(allocator, &.{tth.valText("vALid")});
        defer r.deinit(allocator);
        try testing.expect(try qth.evaluatePredicate(&filter_contains.predicate, &r));
    }
}

test "SubscriptionEngine: group sharing with different condition order" {
    const allocator = std.heap.smp_allocator;
    var engine = SubscriptionEngine.init(testing.io, allocator);
    defer engine.deinit();

    // Filter 1: status=A, type=B
    var filter1 = try qth.makeFilterWithConditions(allocator, &[_]query_ast.Condition{
        .{ .field_index = 3, .op = .eq, .value = tth.valText("A"), .field_type = .text, .items_type = null },
        .{ .field_index = 4, .op = .eq, .value = tth.valText("B"), .field_type = .text, .items_type = null },
    });
    defer filter1.deinit(allocator);

    // Filter 2: type=B, status=A (different order)
    var filter2 = try qth.makeFilterWithConditions(allocator, &[_]query_ast.Condition{
        .{ .field_index = 4, .op = .eq, .value = tth.valText("B"), .field_type = .text, .items_type = null },
        .{ .field_index = 3, .op = .eq, .value = tth.valText("A"), .field_type = .text, .items_type = null },
    });
    defer filter2.deinit(allocator);

    var schema = try sth.createSchema(allocator, &.{
        schema_helpers.makeTable("coll", &.{
            schema_helpers.makeField("status", .text),
            schema_helpers.makeField("type", .text),
        }),
    });
    defer schema.deinit();

    _ = try engine.subscribe(2, (schema.table("coll") orelse return error.TestExpectedValue).index, filter1, 1, 101, 0);
    _ = try engine.subscribe(2, (schema.table("coll") orelse return error.TestExpectedValue).index, filter2, 2, 102, 0);

    try testing.expectEqual(@as(u32, 1), engine_test_helpers.groupCount(&engine));
    try testing.expectEqual(@as(u32, 2), engine.active_subs.count());
}

test "SubscriptionEngine: canonical key includes predicate state" {
    const allocator = std.heap.smp_allocator;
    var engine = SubscriptionEngine.init(testing.io, allocator);
    defer engine.deinit();

    var filter_all = try qth.makeDefaultFilter(allocator);
    defer filter_all.deinit(allocator);
    filter_all.predicate.state = .match_all;

    var filter_none = try qth.makeDefaultFilter(allocator);
    defer filter_none.deinit(allocator);
    filter_none.predicate.state = .match_none;

    var schema = try sth.createSchema(allocator, &.{
        schema_helpers.makeTable("coll", &.{}),
    });
    defer schema.deinit();

    const table_index = (schema.table("coll") orelse return error.TestExpectedValue).index;
    _ = try engine.subscribe(2, table_index, filter_all, 1, 101, 0);
    _ = try engine.subscribe(2, table_index, filter_none, 2, 102, 0);

    try testing.expectEqual(@as(u32, 2), engine_test_helpers.groupCount(&engine));
    try testing.expectEqual(@as(u32, 2), engine.active_subs.count());
}

test "SubscriptionEngine: match-none filter never matches changes" {
    const allocator = std.heap.smp_allocator;
    var engine = SubscriptionEngine.init(testing.io, allocator);
    defer engine.deinit();

    var filter = try qth.makeDefaultFilter(allocator);
    defer filter.deinit(allocator);
    filter.predicate.state = .match_none;

    var schema = try sth.createSchema(allocator, &.{
        schema_helpers.makeTable("users", &.{
            schema_helpers.makeField("role", .text),
        }),
    });
    defer schema.deinit();

    const table_index = (schema.table("users") orelse return error.TestExpectedValue).index;
    _ = try engine.subscribe(1, table_index, filter, 1, 100, 0);

    var r = try tth.recordFromValues(allocator, &.{tth.valText("admin")});
    defer r.deinit(allocator);

    const change = subscription_engine.RecordChange{
        .namespace_id = 1,
        .table_index = table_index,
        .new_record = r,
        .old_record = null,
    };

    const matches = try engine.handleRecordChange(change, allocator);
    defer allocator.free(matches);
    try testing.expectEqual(@as(usize, 0), matches.len);
}

test "SubscriptionEngine: in/notIn operator subscribe and match" {
    const allocator = std.heap.smp_allocator;

    // in operator
    {
        var engine = SubscriptionEngine.init(testing.io, allocator);
        defer engine.deinit();

        const in_val = try tth.valArray(allocator, &[_]typed.ScalarValue{
            .{ .text = "admin" },
            .{ .text = "editor" },
        });
        defer in_val.deinit(allocator);

        var filter = try qth.makeFilterWithConditions(allocator, &[_]query_ast.Condition{
            .{ .field_index = 3, .op = .in, .value = in_val, .field_type = .text, .items_type = null },
        });
        defer filter.deinit(allocator);

        var schema = try sth.createSchema(allocator, &.{
            schema_helpers.makeTable("users", &.{
                schema_helpers.makeField("role", .text),
            }),
        });
        defer schema.deinit();

        _ = try engine.subscribe(1, (schema.table("users") orelse return error.TestExpectedValue).index, filter, 1, 100, 0);

        var r = try tth.recordFromValues(allocator, &.{tth.valText("admin")});
        defer r.deinit(allocator);

        const change = subscription_engine.RecordChange{
            .namespace_id = 1,
            .table_index = (schema.table("users") orelse return error.TestExpectedValue).index,
            .new_record = r,
            .old_record = null,
        };

        const matches = try engine.handleRecordChange(change, allocator);
        defer allocator.free(matches);
        try testing.expectEqual(@as(usize, 1), matches.len);
    }

    // notIn operator
    {
        var engine = SubscriptionEngine.init(testing.io, allocator);
        defer engine.deinit();

        const not_in_val = try tth.valArray(allocator, &[_]typed.ScalarValue{
            .{ .text = "guest" },
            .{ .text = "banned" },
        });
        defer not_in_val.deinit(allocator);

        var filter = try qth.makeFilterWithConditions(allocator, &[_]query_ast.Condition{
            .{ .field_index = 3, .op = .notIn, .value = not_in_val, .field_type = .text, .items_type = null },
        });
        defer filter.deinit(allocator);

        var schema = try sth.createSchema(allocator, &.{
            schema_helpers.makeTable("users", &.{
                schema_helpers.makeField("role", .text),
            }),
        });
        defer schema.deinit();

        _ = try engine.subscribe(1, (schema.table("users") orelse return error.TestExpectedValue).index, filter, 1, 100, 0);

        var r = try tth.recordFromValues(allocator, &.{tth.valText("member")});
        defer r.deinit(allocator);

        const change = subscription_engine.RecordChange{
            .namespace_id = 1,
            .table_index = (schema.table("users") orelse return error.TestExpectedValue).index,
            .new_record = r,
            .old_record = null,
        };

        const matches = try engine.handleRecordChange(change, allocator);
        defer allocator.free(matches);
        try testing.expectEqual(@as(usize, 1), matches.len);
    }
}

test "SubscriptionEngine: unsubscribeConnection tears down one connection's subs" {
    const allocator = std.heap.smp_allocator;
    var engine = SubscriptionEngine.init(testing.io, allocator);
    defer engine.deinit();

    var schema = try sth.createSchema(allocator, &.{
        schema_helpers.makeTable("items", &.{
            schema_helpers.makeField("status", .text),
        }),
    });
    defer schema.deinit();

    var filter = try qth.makeFilterWithConditions(allocator, &[_]query_ast.Condition{
        .{ .field_index = 3, .op = .eq, .value = tth.valText("active"), .field_type = .text, .items_type = null },
    });
    defer filter.deinit(allocator);
    var filter2 = try qth.makeFilterWithConditions(allocator, &[_]query_ast.Condition{
        .{ .field_index = 3, .op = .eq, .value = tth.valText("inactive"), .field_type = .text, .items_type = null },
    });
    defer filter2.deinit(allocator);

    const table_index = (schema.table("items") orelse return error.TestExpectedValue).index;

    // Four subscribers on conn 1 (one group), two on conn 2 (distinct group).
    _ = try engine.subscribe(1, table_index, filter, 1, 100, 0);
    _ = try engine.subscribe(1, table_index, filter, 1, 200, 0);
    _ = try engine.subscribe(1, table_index, filter, 1, 300, 0);
    _ = try engine.subscribe(1, table_index, filter, 1, 400, 0);
    _ = try engine.subscribe(1, table_index, filter2, 2, 500, 0);
    _ = try engine.subscribe(1, table_index, filter2, 2, 600, 0);

    try testing.expectEqual(@as(u32, 2), engine_test_helpers.groupCount(&engine));
    try testing.expectEqual(@as(usize, 4), engine.subs_by_conn.get(1).?.items.len);
    try testing.expectEqual(@as(usize, 2), engine.subs_by_conn.get(2).?.items.len);

    // Unsubscribe 2 of conn 1's 4: group must survive.
    engine.unsubscribe(1, 100);
    engine.unsubscribe(1, 200);
    try testing.expectEqual(@as(u32, 2), engine_test_helpers.groupCount(&engine));
    try testing.expectEqual(@as(usize, 2), engine.subs_by_conn.get(1).?.items.len);
    try testing.expectEqual(@as(u32, 4), engine.active_subs.count());

    // Tear down conn 1: its group goes away, conn 2 stays intact.
    engine.unsubscribeConnection(1);
    try testing.expectEqual(@as(u32, 1), engine_test_helpers.groupCount(&engine));
    try testing.expectEqual(@as(u32, 1), engine_test_helpers.groupsByFilterCount(&engine));
    try testing.expectEqual(@as(u32, 2), engine.active_subs.count());
    try testing.expect(engine.subs_by_conn.get(1) == null);
    try testing.expect(engine.subs_by_conn.get(2) != null);
    try testing.expectEqual(@as(usize, 2), engine.subs_by_conn.get(2).?.items.len);

    // Missing or already-removed connections are no-ops.
    engine.unsubscribeConnection(999);
    engine.unsubscribeConnection(1);
    try testing.expectEqual(@as(u32, 2), engine.active_subs.count());

    // Tear down conn 2: everything is empty.
    engine.unsubscribeConnection(2);
    try testing.expectEqual(@as(u32, 0), engine_test_helpers.groupCount(&engine));
    try testing.expectEqual(@as(u32, 0), engine_test_helpers.groupsByFilterCount(&engine));
    try testing.expectEqual(@as(u32, 0), engine.active_subs.count());
    try testing.expectEqual(@as(u32, 0), engine.subs_by_conn.count());
}

test "SubscriptionEngine: per-connection subscribe cap" {
    const allocator = std.heap.smp_allocator;
    var engine = SubscriptionEngine.init(testing.io, allocator);
    defer engine.deinit();

    var schema = try sth.createSchema(allocator, &.{
        schema_helpers.makeTable("items", &.{
            schema_helpers.makeField("status", .text),
        }),
    });
    defer schema.deinit();

    var filter1 = try qth.makeFilterWithConditions(allocator, &[_]query_ast.Condition{
        .{ .field_index = 3, .op = .eq, .value = tth.valText("active"), .field_type = .text, .items_type = null },
    });
    defer filter1.deinit(allocator);
    var filter2 = try qth.makeFilterWithConditions(allocator, &[_]query_ast.Condition{
        .{ .field_index = 3, .op = .eq, .value = tth.valText("inactive"), .field_type = .text, .items_type = null },
    });
    defer filter2.deinit(allocator);
    var filter3 = try qth.makeFilterWithConditions(allocator, &[_]query_ast.Condition{
        .{ .field_index = 3, .op = .eq, .value = tth.valText("pending"), .field_type = .text, .items_type = null },
    });
    defer filter3.deinit(allocator);

    const table_index = (schema.table("items") orelse return error.TestExpectedValue).index;
    engine.max_subscriptions_per_connection = 2;

    _ = try engine.subscribe(1, table_index, filter1, 1, 1, 0);
    _ = try engine.subscribe(1, table_index, filter2, 1, 2, 0);

    try testing.expectError(
        error.TooManySubscriptions,
        engine.subscribe(1, table_index, filter3, 1, 3, 0),
    );
    try testing.expect(engine.active_subs.get(.{ .connection_id = 1, .id = 3 }) == null);
    try testing.expectEqual(@as(usize, 2), engine.subs_by_conn.get(1).?.items.len);
    try testing.expectEqual(@as(u32, 2), engine_test_helpers.groupCount(&engine));
    try testing.expectEqual(@as(u32, 2), engine_test_helpers.groupsByFilterCount(&engine));
    try testing.expectEqual(@as(u32, 2), engine.active_subs.count());

    // Another connection is unaffected by conn 1's cap.
    _ = try engine.subscribe(1, table_index, filter1, 2, 1, 0);
    try testing.expectEqual(@as(usize, 1), engine.subs_by_conn.get(2).?.items.len);

    // Unsubscribing frees a slot on conn 1.
    engine.unsubscribe(1, 1);
    _ = try engine.subscribe(1, table_index, filter3, 1, 3, 0);
    try testing.expectEqual(@as(usize, 2), engine.subs_by_conn.get(1).?.items.len);

    engine.unsubscribeConnection(1);
    try testing.expect(engine.subs_by_conn.get(1) == null);
    try testing.expectEqual(@as(usize, 1), engine.subs_by_conn.get(2).?.items.len);
    try testing.expectEqual(@as(u32, 1), engine.active_subs.count());
}

test "SubscriptionEngine: getSubscriptionQuery" {
    const allocator = std.heap.smp_allocator;
    var engine = SubscriptionEngine.init(testing.io, allocator);
    defer engine.deinit();

    var schema = try sth.createSchema(allocator, &.{
        schema_helpers.makeTable("items", &.{
            schema_helpers.makeField("status", .text),
        }),
    });
    defer schema.deinit();

    var filter = try qth.makeFilterWithConditions(allocator, &[_]query_ast.Condition{
        .{ .field_index = 3, .op = .eq, .value = tth.valText("active"), .field_type = .text, .items_type = null },
    });
    defer filter.deinit(allocator);

    const table_index = (schema.table("items") orelse return error.TestExpectedValue).index;

    _ = try engine.subscribe(1, table_index, filter, 1, 100, 0);
    _ = try engine.subscribe(1, table_index, filter, 2, 200, 0);

    // Existing subscriber returns valid query
    const query_opt = try engine.getSubscriptionQuery(allocator, .{ .connection_id = 1, .id = 100 });
    try testing.expect(query_opt != null);
    var query = query_opt.?;
    defer query.deinit(allocator);

    try testing.expectEqual(@as(i64, 1), query.namespace_id);
    try testing.expectEqual(table_index, query.table_index);
    try testing.expect(query.filter.predicate.conditions != null);
    try testing.expect(query.filter.predicate.conditions.?.len > 0);

    // Second subscriber also returns valid query
    const query2_opt = try engine.getSubscriptionQuery(allocator, .{ .connection_id = 2, .id = 200 });
    try testing.expect(query2_opt != null);
    var query2 = query2_opt.?;
    defer query2.deinit(allocator);

    try testing.expectEqual(@as(i64, 1), query2.namespace_id);

    // Non-existent subscriber returns null
    const missing = try engine.getSubscriptionQuery(allocator, .{ .connection_id = 99, .id = 999 });
    try testing.expect(missing == null);

    // Returned query is independent: deinit does not affect engine
    query.deinit(allocator);
    var still_valid = try engine.getSubscriptionQuery(allocator, .{ .connection_id = 1, .id = 100 });
    if (still_valid) |*q| {
        q.deinit(allocator);
    }
    try testing.expect(still_valid != null);

    // After unsubscribe, query is no longer available
    engine.unsubscribe(1, 100);
    const after_unsub = try engine.getSubscriptionQuery(allocator, .{ .connection_id = 1, .id = 100 });
    try testing.expect(after_unsub == null);

    // Remaining subscriber still works
    var still_there = try engine.getSubscriptionQuery(allocator, .{ .connection_id = 2, .id = 200 });
    if (still_there) |*q| {
        q.deinit(allocator);
    }
    try testing.expect(still_there != null);
}

test "SubscriptionEngine: multiple collections isolation" {
    const allocator = std.heap.smp_allocator;
    var engine = SubscriptionEngine.init(testing.io, allocator);
    defer engine.deinit();

    var schema = try sth.createSchema(allocator, &.{
        schema_helpers.makeTable("items", &.{
            schema_helpers.makeField("status", .text),
        }),
        schema_helpers.makeTable("orders", &.{
            schema_helpers.makeField("total", .integer),
        }),
    });
    defer schema.deinit();

    // Filter for collection A (items.status = "active")
    var filter_a = try qth.makeFilterWithConditions(allocator, &[_]query_ast.Condition{
        .{ .field_index = 3, .op = .eq, .value = tth.valText("active"), .field_type = .text, .items_type = null },
    });
    defer filter_a.deinit(allocator);

    // Filter for collection B (orders.total > 100)
    var filter_b = try qth.makeFilterWithConditions(allocator, &[_]query_ast.Condition{
        .{ .field_index = 3, .op = .gt, .value = tth.valInt(100), .field_type = .integer, .items_type = null },
    });
    defer filter_b.deinit(allocator);

    const table_a = (schema.table("items") orelse return error.TestExpectedValue).index;
    const table_b = (schema.table("orders") orelse return error.TestExpectedValue).index;

    _ = try engine.subscribe(1, table_a, filter_a, 1, 100, 0);
    _ = try engine.subscribe(1, table_a, filter_a, 2, 200, 0);
    _ = try engine.subscribe(1, table_b, filter_b, 3, 300, 0);

    try testing.expectEqual(@as(u32, 2), engine_test_helpers.groupCount(&engine));
    try testing.expectEqual(@as(u32, 3), engine.active_subs.count());

    // Change on collection A: only A's subscribers match
    var record_active = try tth.recordFromValues(allocator, &.{tth.valText("active")});
    defer record_active.deinit(allocator);

    const change_a = subscription_engine.RecordChange{
        .namespace_id = 1,
        .table_index = table_a,
        .new_record = record_active,
        .old_record = null,
    };

    const matches_a = try engine.handleRecordChange(change_a, allocator);
    defer allocator.free(matches_a);
    try testing.expectEqual(@as(usize, 2), matches_a.len);
    // Verify both collection A subscribers matched
    var found_100 = false;
    var found_200 = false;
    for (matches_a) |m| {
        if (m.connection_id == 1 and m.subscription_id == 100) found_100 = true;
        if (m.connection_id == 2 and m.subscription_id == 200) found_200 = true;
    }
    try testing.expect(found_100);
    try testing.expect(found_200);

    // Change on collection B: only B's subscribers match
    var record_high = try tth.recordFromValues(allocator, &.{tth.valInt(200)});
    defer record_high.deinit(allocator);

    const change_b = subscription_engine.RecordChange{
        .namespace_id = 1,
        .table_index = table_b,
        .new_record = record_high,
        .old_record = null,
    };

    const matches_b = try engine.handleRecordChange(change_b, allocator);
    defer allocator.free(matches_b);
    try testing.expectEqual(@as(usize, 1), matches_b.len);
    try testing.expectEqual(@as(u64, 3), matches_b[0].connection_id);
    try testing.expectEqual(@as(u64, 300), matches_b[0].subscription_id);

    // Change on collection B with non-matching record: no matches
    var record_low = try tth.recordFromValues(allocator, &.{tth.valInt(50)});
    defer record_low.deinit(allocator);

    const change_b_nomatch = subscription_engine.RecordChange{
        .namespace_id = 1,
        .table_index = table_b,
        .new_record = record_low,
        .old_record = null,
    };

    const matches_b_nomatch = try engine.handleRecordChange(change_b_nomatch, allocator);
    defer allocator.free(matches_b_nomatch);
    try testing.expectEqual(@as(usize, 0), matches_b_nomatch.len);

    // Unsubscribe collection A's last subscriber: collection A indexes cleaned, B untouched
    engine.unsubscribe(1, 100);
    engine.unsubscribe(2, 200);
    try testing.expectEqual(@as(u32, 1), engine_test_helpers.groupCount(&engine));
    try testing.expectEqual(@as(u32, 1), engine.active_subs.count());
}

test "SubscriptionEngine: shared predicate prefix matches distinct groups" {
    const allocator = std.heap.smp_allocator;
    var engine = SubscriptionEngine.init(testing.io, allocator);
    defer engine.deinit();

    var schema = try sth.createSchema(allocator, &.{
        schema_helpers.makeTable("items", &.{
            schema_helpers.makeField("status", .text),
            schema_helpers.makeField("owner", .integer),
            schema_helpers.makeField("team", .integer),
        }),
    });
    defer schema.deinit();

    const table_index = (schema.table("items") orelse return error.TestExpectedValue).index;
    const coll_key = subscription_engine.CollectionKey{ .namespace_id = 1, .table_index = table_index };

    // status=active AND owner=1
    var filter_a = try qth.makeFilterWithConditions(allocator, &[_]query_ast.Condition{
        .{ .field_index = 3, .op = .eq, .value = tth.valText("active"), .field_type = .text, .items_type = null },
        .{ .field_index = 4, .op = .eq, .value = tth.valInt(1), .field_type = .integer, .items_type = null },
    });
    defer filter_a.deinit(allocator);

    // status=active AND owner=2
    var filter_b = try qth.makeFilterWithConditions(allocator, &[_]query_ast.Condition{
        .{ .field_index = 3, .op = .eq, .value = tth.valText("active"), .field_type = .text, .items_type = null },
        .{ .field_index = 4, .op = .eq, .value = tth.valInt(2), .field_type = .integer, .items_type = null },
    });
    defer filter_b.deinit(allocator);

    // status=active AND team=7
    var filter_c = try qth.makeFilterWithConditions(allocator, &[_]query_ast.Condition{
        .{ .field_index = 3, .op = .eq, .value = tth.valText("active"), .field_type = .text, .items_type = null },
        .{ .field_index = 5, .op = .eq, .value = tth.valInt(7), .field_type = .integer, .items_type = null },
    });
    defer filter_c.deinit(allocator);

    _ = try engine.subscribe(1, table_index, filter_a, 1, 100, 0);
    _ = try engine.subscribe(1, table_index, filter_b, 2, 200, 0);
    _ = try engine.subscribe(1, table_index, filter_c, 3, 300, 0);

    try testing.expectEqual(@as(u32, 3), engine_test_helpers.groupCount(&engine));
    try testing.expect(engine_test_helpers.trieFor(&engine, coll_key) != null);
    // Shared eq(status) branch under the collection root.
    try testing.expectEqual(@as(u32, 1), engine_test_helpers.trieFor(&engine, coll_key).?.root.eq_branches.count());

    // Matches only owner=1
    var rec_a = try tth.recordFromValues(allocator, &.{
        tth.valText("active"),
        tth.valInt(1),
        tth.valInt(0),
    });
    defer rec_a.deinit(allocator);
    const matches_a = try engine.handleRecordChange(.{
        .namespace_id = 1,
        .table_index = table_index,
        .new_record = rec_a,
        .old_record = null,
    }, allocator);
    defer allocator.free(matches_a);
    try testing.expectEqual(@as(usize, 1), matches_a.len);
    try testing.expectEqual(@as(u64, 1), matches_a[0].connection_id);
    try testing.expectEqual(@as(u64, 100), matches_a[0].subscription_id);

    // Matches owner=2 and team=7
    var rec_bc = try tth.recordFromValues(allocator, &.{
        tth.valText("active"),
        tth.valInt(2),
        tth.valInt(7),
    });
    defer rec_bc.deinit(allocator);
    const matches_bc = try engine.handleRecordChange(.{
        .namespace_id = 1,
        .table_index = table_index,
        .new_record = rec_bc,
        .old_record = null,
    }, allocator);
    defer allocator.free(matches_bc);
    try testing.expectEqual(@as(usize, 2), matches_bc.len);
    var found_b = false;
    var found_c = false;
    for (matches_bc) |m| {
        if (m.connection_id == 2 and m.subscription_id == 200) found_b = true;
        if (m.connection_id == 3 and m.subscription_id == 300) found_c = true;
    }
    try testing.expect(found_b);
    try testing.expect(found_c);

    // Draft matches nobody
    var rec_draft = try tth.recordFromValues(allocator, &.{
        tth.valText("draft"),
        tth.valInt(1),
        tth.valInt(7),
    });
    defer rec_draft.deinit(allocator);
    const matches_none = try engine.handleRecordChange(.{
        .namespace_id = 1,
        .table_index = table_index,
        .new_record = rec_draft,
        .old_record = null,
    }, allocator);
    defer allocator.free(matches_none);
    try testing.expectEqual(@as(usize, 0), matches_none.len);

    // Last unsubscribes tear down the trie
    engine.unsubscribe(1, 100);
    engine.unsubscribe(2, 200);
    try testing.expect(engine_test_helpers.trieFor(&engine, coll_key) != null);
    engine.unsubscribe(3, 300);
    try testing.expect(engine_test_helpers.trieFor(&engine, coll_key) == null);
    try testing.expectEqual(@as(u32, 0), engine_test_helpers.groupCount(&engine));
}

test "SubscriptionEngine: filter removal notification when record leaves filter" {
    const allocator = std.heap.smp_allocator;
    var engine = SubscriptionEngine.init(testing.io, allocator);
    defer engine.deinit();

    var schema = try sth.createSchema(allocator, &.{
        schema_helpers.makeTable("items", &.{
            schema_helpers.makeField("priority", .integer),
        }),
    });
    defer schema.deinit();

    // Filter: priority >= 5 (user fields start at index 3)
    var filter = try qth.makeFilterWithConditions(allocator, &[_]query_ast.Condition{
        .{ .field_index = 3, .op = .gte, .value = tth.valInt(5), .field_type = .integer, .items_type = null },
    });
    defer filter.deinit(allocator);

    _ = try engine.subscribe(2, (schema.table("items") orelse return error.TestExpectedValue).index, filter, 1, 100, 0);

    // Case 1: Record leaves filter (priority 8 -> 2)
    var old_record = try tth.recordFromValues(allocator, &.{tth.valInt(8)});
    defer old_record.deinit(allocator);
    var new_record = try tth.recordFromValues(allocator, &.{tth.valInt(2)});
    defer new_record.deinit(allocator);

    const change_leave = subscription_engine.RecordChange{
        .namespace_id = 2,
        .table_index = (schema.table("items") orelse return error.TestExpectedValue).index,
        .new_record = new_record,
        .old_record = old_record,
    };

    const matches_leave = try engine.handleRecordChange(change_leave, allocator);
    defer allocator.free(matches_leave);
    try testing.expectEqual(@as(usize, 1), matches_leave.len);
    try testing.expectEqual(SubscriptionEngine.MatchOp.remove, matches_leave[0].op);

    // Case 2: Record enters filter (priority 2 -> 8)
    var old_record2 = try tth.recordFromValues(allocator, &.{tth.valInt(2)});
    defer old_record2.deinit(allocator);
    var new_record2 = try tth.recordFromValues(allocator, &.{tth.valInt(8)});
    defer new_record2.deinit(allocator);

    const change_enter = subscription_engine.RecordChange{
        .namespace_id = 2,
        .table_index = (schema.table("items") orelse return error.TestExpectedValue).index,
        .new_record = new_record2,
        .old_record = old_record2,
    };

    const matches_enter = try engine.handleRecordChange(change_enter, allocator);
    defer allocator.free(matches_enter);
    try testing.expectEqual(@as(usize, 1), matches_enter.len);
    try testing.expectEqual(SubscriptionEngine.MatchOp.set_op, matches_enter[0].op);

    // Case 3: Record changes within filter (priority 6 -> 9)
    var old_record3 = try tth.recordFromValues(allocator, &.{tth.valInt(6)});
    defer old_record3.deinit(allocator);
    var new_record3 = try tth.recordFromValues(allocator, &.{tth.valInt(9)});
    defer new_record3.deinit(allocator);

    const change_within = subscription_engine.RecordChange{
        .namespace_id = 2,
        .table_index = (schema.table("items") orelse return error.TestExpectedValue).index,
        .new_record = new_record3,
        .old_record = old_record3,
    };

    const matches_within = try engine.handleRecordChange(change_within, allocator);
    defer allocator.free(matches_within);
    try testing.expectEqual(@as(usize, 1), matches_within.len);
    try testing.expectEqual(SubscriptionEngine.MatchOp.set_op, matches_within[0].op);

    // Case 4: Record stays outside filter (priority 1 -> 3)
    var old_record4 = try tth.recordFromValues(allocator, &.{tth.valInt(1)});
    defer old_record4.deinit(allocator);
    var new_record4 = try tth.recordFromValues(allocator, &.{tth.valInt(3)});
    defer new_record4.deinit(allocator);

    const change_outside = subscription_engine.RecordChange{
        .namespace_id = 2,
        .table_index = (schema.table("items") orelse return error.TestExpectedValue).index,
        .new_record = new_record4,
        .old_record = old_record4,
    };

    const matches_outside = try engine.handleRecordChange(change_outside, allocator);
    defer allocator.free(matches_outside);
    try testing.expectEqual(@as(usize, 0), matches_outside.len);
}

test "SubscriptionEngine: filter with OR clauses match" {
    const allocator = std.heap.smp_allocator;
    var engine = SubscriptionEngine.init(testing.io, allocator);
    defer engine.deinit();

    var schema = try sth.createSchema(allocator, &.{
        schema_helpers.makeTable("items", &.{
            schema_helpers.makeField("status", .text),
            schema_helpers.makeField("owner", .integer),
        }),
    });
    defer schema.deinit();

    const table_index = (schema.table("items") orelse return error.TestExpectedValue).index;

    // Filter: status=active AND (owner=1 OR owner=2)
    var filter = try qth.makeFilterWithOrClauses(allocator, &[_]query_ast.Condition{
        .{ .field_index = 3, .op = .eq, .value = tth.valText("active"), .field_type = .text, .items_type = null },
    }, &[_][]const query_ast.Condition{
        &[_]query_ast.Condition{
            .{ .field_index = 4, .op = .eq, .value = tth.valInt(1), .field_type = .integer, .items_type = null },
            .{ .field_index = 4, .op = .eq, .value = tth.valInt(2), .field_type = .integer, .items_type = null },
        },
    });
    defer filter.deinit(allocator);

    _ = try engine.subscribe(1, table_index, filter, 1, 100, 0);

    // owner=1 → match
    var rec_owner1 = try tth.recordFromValues(allocator, &.{ tth.valText("active"), tth.valInt(1) });
    defer rec_owner1.deinit(allocator);
    const matches_1 = try engine.handleRecordChange(.{
        .namespace_id = 1,
        .table_index = table_index,
        .new_record = rec_owner1,
        .old_record = null,
    }, allocator);
    defer allocator.free(matches_1);
    try testing.expectEqual(@as(usize, 1), matches_1.len);
    try testing.expectEqual(SubscriptionEngine.MatchOp.set_op, matches_1[0].op);

    // owner=2 → match
    var rec_owner2 = try tth.recordFromValues(allocator, &.{ tth.valText("active"), tth.valInt(2) });
    defer rec_owner2.deinit(allocator);
    const matches_2 = try engine.handleRecordChange(.{
        .namespace_id = 1,
        .table_index = table_index,
        .new_record = rec_owner2,
        .old_record = null,
    }, allocator);
    defer allocator.free(matches_2);
    try testing.expectEqual(@as(usize, 1), matches_2.len);
    try testing.expectEqual(SubscriptionEngine.MatchOp.set_op, matches_2[0].op);

    // owner=3 → no match (OR clause fails)
    var rec_owner3 = try tth.recordFromValues(allocator, &.{ tth.valText("active"), tth.valInt(3) });
    defer rec_owner3.deinit(allocator);
    const matches_3 = try engine.handleRecordChange(.{
        .namespace_id = 1,
        .table_index = table_index,
        .new_record = rec_owner3,
        .old_record = null,
    }, allocator);
    defer allocator.free(matches_3);
    try testing.expectEqual(@as(usize, 0), matches_3.len);

    // status=draft → no match (AND path fails)
    var rec_draft = try tth.recordFromValues(allocator, &.{ tth.valText("draft"), tth.valInt(1) });
    defer rec_draft.deinit(allocator);
    const matches_draft = try engine.handleRecordChange(.{
        .namespace_id = 1,
        .table_index = table_index,
        .new_record = rec_draft,
        .old_record = null,
    }, allocator);
    defer allocator.free(matches_draft);
    try testing.expectEqual(@as(usize, 0), matches_draft.len);
}

test "SubscriptionEngine: OR clause leave/enter on update" {
    const allocator = std.heap.smp_allocator;
    var engine = SubscriptionEngine.init(testing.io, allocator);
    defer engine.deinit();

    var schema = try sth.createSchema(allocator, &.{
        schema_helpers.makeTable("items", &.{
            schema_helpers.makeField("status", .text),
            schema_helpers.makeField("owner", .integer),
        }),
    });
    defer schema.deinit();

    const table_index = (schema.table("items") orelse return error.TestExpectedValue).index;

    // Filter: status=active AND (owner=1 OR owner=2)
    var filter = try qth.makeFilterWithOrClauses(allocator, &[_]query_ast.Condition{
        .{ .field_index = 3, .op = .eq, .value = tth.valText("active"), .field_type = .text, .items_type = null },
    }, &[_][]const query_ast.Condition{
        &[_]query_ast.Condition{
            .{ .field_index = 4, .op = .eq, .value = tth.valInt(1), .field_type = .integer, .items_type = null },
            .{ .field_index = 4, .op = .eq, .value = tth.valInt(2), .field_type = .integer, .items_type = null },
        },
    });
    defer filter.deinit(allocator);

    _ = try engine.subscribe(1, table_index, filter, 1, 100, 0);

    // Update: owner=1 → owner=3 (leaves OR clause) → remove
    {
        var old_rec = try tth.recordFromValues(allocator, &.{ tth.valText("active"), tth.valInt(1) });
        defer old_rec.deinit(allocator);
        var new_rec = try tth.recordFromValues(allocator, &.{ tth.valText("active"), tth.valInt(3) });
        defer new_rec.deinit(allocator);
        const matches = try engine.handleRecordChange(.{
            .namespace_id = 1,
            .table_index = table_index,
            .new_record = new_rec,
            .old_record = old_rec,
        }, allocator);
        defer allocator.free(matches);
        try testing.expectEqual(@as(usize, 1), matches.len);
        try testing.expectEqual(SubscriptionEngine.MatchOp.remove, matches[0].op);
    }

    // Update: owner=3 → owner=2 (enters OR clause) → set
    {
        var old_rec = try tth.recordFromValues(allocator, &.{ tth.valText("active"), tth.valInt(3) });
        defer old_rec.deinit(allocator);
        var new_rec = try tth.recordFromValues(allocator, &.{ tth.valText("active"), tth.valInt(2) });
        defer new_rec.deinit(allocator);
        const matches = try engine.handleRecordChange(.{
            .namespace_id = 1,
            .table_index = table_index,
            .new_record = new_rec,
            .old_record = old_rec,
        }, allocator);
        defer allocator.free(matches);
        try testing.expectEqual(@as(usize, 1), matches.len);
        try testing.expectEqual(SubscriptionEngine.MatchOp.set_op, matches[0].op);
    }

    // Update: owner=1 → owner=2 (within OR clause) → set
    {
        var old_rec = try tth.recordFromValues(allocator, &.{ tth.valText("active"), tth.valInt(1) });
        defer old_rec.deinit(allocator);
        var new_rec = try tth.recordFromValues(allocator, &.{ tth.valText("active"), tth.valInt(2) });
        defer new_rec.deinit(allocator);
        const matches = try engine.handleRecordChange(.{
            .namespace_id = 1,
            .table_index = table_index,
            .new_record = new_rec,
            .old_record = old_rec,
        }, allocator);
        defer allocator.free(matches);
        try testing.expectEqual(@as(usize, 1), matches.len);
        try testing.expectEqual(SubscriptionEngine.MatchOp.set_op, matches[0].op);
    }

    // Update: owner=3 → owner=4 (outside OR clause) → no match
    {
        var old_rec = try tth.recordFromValues(allocator, &.{ tth.valText("active"), tth.valInt(3) });
        defer old_rec.deinit(allocator);
        var new_rec = try tth.recordFromValues(allocator, &.{ tth.valText("active"), tth.valInt(4) });
        defer new_rec.deinit(allocator);
        const matches = try engine.handleRecordChange(.{
            .namespace_id = 1,
            .table_index = table_index,
            .new_record = new_rec,
            .old_record = old_rec,
        }, allocator);
        defer allocator.free(matches);
        try testing.expectEqual(@as(usize, 0), matches.len);
    }
}

test "SubscriptionEngine: OR-only and mixed filters with residual skip" {
    const allocator = std.heap.smp_allocator;
    var engine = SubscriptionEngine.init(testing.io, allocator);
    defer engine.deinit();

    var or_only = try qth.makeFilterWithOrClauses(allocator, &.{}, &[_][]const Condition{
        &[_]Condition{
            .{ .field_index = 4, .op = .eq, .value = tth.valInt(1), .field_type = .integer, .items_type = null },
        },
    });
    defer or_only.deinit(allocator);
    var eq_or = try qth.makeFilterWithOrClauses(allocator, &[_]Condition{
        .{ .field_index = 3, .op = .eq, .value = tth.valText("active"), .field_type = .text, .items_type = null },
    }, &[_][]const Condition{
        &[_]Condition{
            .{ .field_index = 4, .op = .eq, .value = tth.valInt(2), .field_type = .integer, .items_type = null },
        },
    });
    defer eq_or.deinit(allocator);
    var plain_eq = try qth.makeFilterWithConditions(allocator, &[_]Condition{
        .{ .field_index = 3, .op = .eq, .value = tth.valText("active"), .field_type = .text, .items_type = null },
    });
    defer plain_eq.deinit(allocator);

    const subs = [_]struct { conn_id: u64, sub_id: u64, filter: *query_ast.QueryFilter }{
        .{ .conn_id = 1, .sub_id = 101, .filter = &or_only },
        .{ .conn_id = 2, .sub_id = 102, .filter = &eq_or },
        .{ .conn_id = 3, .sub_id = 103, .filter = &plain_eq },
    };
    for (subs) |s| _ = try engine.subscribe(1, 0, s.filter.*, s.conn_id, s.sub_id, 0);
    try testing.expectEqual(@as(usize, 2), engine_test_helpers.trieFor(&engine, .{ .namespace_id = 1, .table_index = 0 }).?.or_group_count);

    var rec_a = try tth.recordFromValues(allocator, &.{ tth.valText("active"), tth.valInt(1) });
    defer rec_a.deinit(allocator);
    var rec_b = try tth.recordFromValues(allocator, &.{ tth.valText("active"), tth.valInt(2) });
    defer rec_b.deinit(allocator);
    var rec_c = try tth.recordFromValues(allocator, &.{ tth.valText("draft"), tth.valInt(1) });
    defer rec_c.deinit(allocator);

    const Key = struct { conn_id: u64, sub_id: u64, op: SubscriptionEngine.MatchOp };
    const scenarios = [_]struct { old_record: ?*const typed.Record, new_record: ?*const typed.Record }{
        .{ .old_record = null, .new_record = &rec_a },
        .{ .old_record = &rec_a, .new_record = &rec_b },
        .{ .old_record = &rec_b, .new_record = &rec_c },
        .{ .old_record = &rec_c, .new_record = null },
    };
    for (scenarios) |scenario| {
        const old_record: ?typed.Record = if (scenario.old_record) |r| r.* else null;
        const new_record: ?typed.Record = if (scenario.new_record) |r| r.* else null;
        const matches = try engine.handleRecordChange(.{
            .namespace_id = 1,
            .table_index = 0,
            .old_record = old_record,
            .new_record = new_record,
        }, allocator);
        defer allocator.free(matches);

        var expected: std.AutoHashMapUnmanaged(Key, usize) = .empty;
        defer expected.deinit(allocator);
        for (subs) |s| {
            const before = if (old_record) |r| try qth.evaluatePredicate(&s.filter.predicate, &r) else false;
            const after = if (new_record) |r| try qth.evaluatePredicate(&s.filter.predicate, &r) else false;
            const op: ?SubscriptionEngine.MatchOp = if (after) .set_op else if (before) .remove else null;
            if (op) |o| try expected.put(allocator, .{ .conn_id = s.conn_id, .sub_id = s.sub_id, .op = o }, 1);
        }

        var actual: std.AutoHashMapUnmanaged(Key, usize) = .empty;
        defer actual.deinit(allocator);
        for (matches) |m| {
            const gop = try actual.getOrPut(allocator, .{ .conn_id = m.connection_id, .sub_id = m.subscription_id, .op = m.op });
            if (!gop.found_existing) gop.value_ptr.* = 0;
            gop.value_ptr.* += 1;
        }

        try testing.expectEqual(expected.count(), actual.count());
        var it = expected.iterator();
        while (it.next()) |entry| {
            try testing.expectEqual(@as(usize, 1), actual.get(entry.key_ptr.*) orelse 0);
        }
    }

    for (subs) |s| engine.unsubscribe(s.conn_id, s.sub_id);
    try testing.expectEqual(@as(usize, 0), engine.active_count.load(.acquire));
    try testing.expect(engine_test_helpers.trieFor(&engine, .{ .namespace_id = 1, .table_index = 0 }) == null);
}

fn expectMatchConnIds(allocator: std.mem.Allocator, matches: []const SubscriptionEngine.Match, expected: []const u64) !void {
    const actual = try allocator.alloc(u64, matches.len);
    defer allocator.free(actual);
    for (matches, 0..) |m, i| actual[i] = m.connection_id;
    const exp = try allocator.dupe(u64, expected);
    defer allocator.free(exp);
    std.mem.sort(u64, actual, {}, std.sort.asc(u64));
    std.mem.sort(u64, exp, {}, std.sort.asc(u64));
    try testing.expectEqualSlices(u64, exp, actual);
}

fn rawIntArray(allocator: std.mem.Allocator, ints: []const i64) !typed.Value {
    const arr = try allocator.alloc(typed.ScalarValue, ints.len);
    for (ints, 0..) |v, i| arr[i] = .{ .integer = v };
    return .{ .array = arr };
}

test "SubscriptionEngine: duplicate in operands emit one match per subscriber" {
    const allocator = std.testing.allocator;
    var engine = SubscriptionEngine.init(testing.io, allocator);
    defer engine.deinit();

    var dup_in = try rawIntArray(allocator, &.{ 5, 5 });
    defer dup_in.deinit(allocator);
    var filter = try qth.makeFilterWithConditions(allocator, &[_]Condition{
        .{ .field_index = 3, .op = .in, .value = dup_in, .field_type = .integer, .items_type = null },
    });
    defer filter.deinit(allocator);

    _ = try engine.subscribe(1, 0, filter, 1, 100, 0);

    var rec = try tth.recordFromValues(allocator, &.{tth.valInt(5)});
    defer rec.deinit(allocator);
    const matches = try engine.handleRecordChange(.{
        .namespace_id = 1,
        .table_index = 0,
        .old_record = rec,
        .new_record = rec,
    }, allocator);
    defer allocator.free(matches);

    try testing.expectEqual(@as(usize, 1), matches.len);
    try testing.expectEqual(@as(u64, 1), matches[0].connection_id);
    try testing.expectEqual(@as(u64, 100), matches[0].subscription_id);
    try testing.expectEqual(SubscriptionEngine.MatchOp.set_op, matches[0].op);
}

test "SubscriptionEngine: indexed operators preserve NULL and absent-field semantics" {
    const allocator = std.testing.allocator;
    var engine = SubscriptionEngine.init(testing.io, allocator);
    defer engine.deinit();

    var in_vals = try rawIntArray(allocator, &.{ 1, 2 });
    defer in_vals.deinit(allocator);
    var in_filter = try qth.makeFilterWithConditions(allocator, &[_]Condition{
        .{ .field_index = 3, .op = .in, .value = in_vals, .field_type = .integer, .items_type = null },
    });
    defer in_filter.deinit(allocator);
    var gt_filter = try qth.makeFilterWithConditions(allocator, &[_]Condition{
        .{ .field_index = 3, .op = .gt, .value = tth.valInt(1), .field_type = .integer, .items_type = null },
    });
    defer gt_filter.deinit(allocator);
    var gte_filter = try qth.makeFilterWithConditions(allocator, &[_]Condition{
        .{ .field_index = 3, .op = .gte, .value = tth.valInt(1), .field_type = .integer, .items_type = null },
    });
    defer gte_filter.deinit(allocator);
    var lt_filter = try qth.makeFilterWithConditions(allocator, &[_]Condition{
        .{ .field_index = 3, .op = .lt, .value = tth.valInt(5), .field_type = .integer, .items_type = null },
    });
    defer lt_filter.deinit(allocator);
    var lte_filter = try qth.makeFilterWithConditions(allocator, &[_]Condition{
        .{ .field_index = 3, .op = .lte, .value = tth.valInt(5), .field_type = .integer, .items_type = null },
    });
    defer lte_filter.deinit(allocator);
    var ne_filter = try qth.makeFilterWithConditions(allocator, &[_]Condition{
        .{ .field_index = 3, .op = .ne, .value = tth.valInt(1), .field_type = .integer, .items_type = null },
    });
    defer ne_filter.deinit(allocator);
    var is_null_filter = try qth.makeFilterWithConditions(allocator, &[_]Condition{
        .{ .field_index = 3, .op = .isNull, .value = null, .field_type = .integer, .items_type = null },
    });
    defer is_null_filter.deinit(allocator);

    const subs = [_]struct { conn_id: u64, filter: *query_ast.QueryFilter }{
        .{ .conn_id = 1, .filter = &in_filter },
        .{ .conn_id = 2, .filter = &gt_filter },
        .{ .conn_id = 3, .filter = &gte_filter },
        .{ .conn_id = 4, .filter = &lt_filter },
        .{ .conn_id = 5, .filter = &lte_filter },
        .{ .conn_id = 6, .filter = &ne_filter },
        .{ .conn_id = 7, .filter = &is_null_filter },
    };
    for (subs) |s| _ = try engine.subscribe(1, 0, s.filter.*, s.conn_id, 1, 0);

    var nil_rec = try tth.recordFromValues(allocator, &.{tth.valNil()});
    defer nil_rec.deinit(allocator);
    const nil_matches = try engine.handleRecordChange(.{
        .namespace_id = 1,
        .table_index = 0,
        .old_record = nil_rec,
        .new_record = nil_rec,
    }, allocator);
    defer allocator.free(nil_matches);
    try expectMatchConnIds(allocator, nil_matches, &.{7});

    // Absent field: only isNull matches.
    var short_values = [_]typed.Value{ .nil, .nil };
    const absent_rec = typed.Record{ .values = short_values[0..] };
    const absent_matches = try engine.handleRecordChange(.{
        .namespace_id = 1,
        .table_index = 0,
        .old_record = absent_rec,
        .new_record = absent_rec,
    }, allocator);
    defer allocator.free(absent_matches);
    try expectMatchConnIds(allocator, absent_matches, &.{7});

    var one_rec = try tth.recordFromValues(allocator, &.{tth.valInt(1)});
    defer one_rec.deinit(allocator);
    const one_matches = try engine.handleRecordChange(.{
        .namespace_id = 1,
        .table_index = 0,
        .old_record = one_rec,
        .new_record = one_rec,
    }, allocator);
    defer allocator.free(one_matches);
    // in [1,2], gte 1, lt 5, lte 5; gt 1 and ne 1 are false.
    try expectMatchConnIds(allocator, one_matches, &.{ 1, 3, 4, 5 });
}

test "SubscriptionEngine: indexed in and range boundaries include signed zero" {
    const allocator = std.testing.allocator;
    var engine = SubscriptionEngine.init(testing.io, allocator);
    defer engine.deinit();

    var zero_in_arr = try allocator.alloc(typed.ScalarValue, 1);
    zero_in_arr[0] = .{ .real = 0.0 };
    var zero_in = typed.Value{ .array = zero_in_arr };
    defer zero_in.deinit(allocator);

    var in_filter = try qth.makeFilterWithConditions(allocator, &[_]Condition{
        .{ .field_index = 3, .op = .in, .value = zero_in, .field_type = .real, .items_type = null },
    });
    defer in_filter.deinit(allocator);
    var eq_filter = try qth.makeFilterWithConditions(allocator, &[_]Condition{
        .{ .field_index = 3, .op = .eq, .value = tth.valReal(0.0), .field_type = .real, .items_type = null },
    });
    defer eq_filter.deinit(allocator);
    var gte_filter = try qth.makeFilterWithConditions(allocator, &[_]Condition{
        .{ .field_index = 4, .op = .gte, .value = tth.valInt(5), .field_type = .integer, .items_type = null },
    });
    defer gte_filter.deinit(allocator);
    var gt_filter = try qth.makeFilterWithConditions(allocator, &[_]Condition{
        .{ .field_index = 4, .op = .gt, .value = tth.valInt(5), .field_type = .integer, .items_type = null },
    });
    defer gt_filter.deinit(allocator);
    var lte_filter = try qth.makeFilterWithConditions(allocator, &[_]Condition{
        .{ .field_index = 4, .op = .lte, .value = tth.valInt(5), .field_type = .integer, .items_type = null },
    });
    defer lte_filter.deinit(allocator);
    var lt_filter = try qth.makeFilterWithConditions(allocator, &[_]Condition{
        .{ .field_index = 4, .op = .lt, .value = tth.valInt(5), .field_type = .integer, .items_type = null },
    });
    defer lt_filter.deinit(allocator);

    const subs = [_]struct { conn_id: u64, filter: *query_ast.QueryFilter }{
        .{ .conn_id = 1, .filter = &in_filter },
        .{ .conn_id = 2, .filter = &eq_filter },
        .{ .conn_id = 3, .filter = &gte_filter },
        .{ .conn_id = 4, .filter = &gt_filter },
        .{ .conn_id = 5, .filter = &lte_filter },
        .{ .conn_id = 6, .filter = &lt_filter },
    };
    for (subs) |s| _ = try engine.subscribe(1, 0, s.filter.*, s.conn_id, 1, 0);

    var rec = try tth.recordFromValues(allocator, &.{ tth.valReal(-0.0), tth.valInt(5) });
    defer rec.deinit(allocator);
    const matches = try engine.handleRecordChange(.{
        .namespace_id = 1,
        .table_index = 0,
        .old_record = rec,
        .new_record = rec,
    }, allocator);
    defer allocator.free(matches);

    // -0.0 matches in/eq +0.0; x=5 satisfies gte and lte, not gt/lt.
    try expectMatchConnIds(allocator, matches, &.{ 1, 2, 3, 5 });
}

fn scalarLessThan(_: void, a: typed.ScalarValue, b: typed.ScalarValue) bool {
    return a.order(b) == .lt;
}

fn randomIntArray(allocator: std.mem.Allocator, rng: std.Random, len: usize) ![]typed.ScalarValue {
    const arr = try allocator.alloc(typed.ScalarValue, len);
    for (arr) |*s| s.* = .{ .integer = rng.intRangeAtMost(i64, -2, 8) };
    std.mem.sort(typed.ScalarValue, arr, {}, scalarLessThan);
    return arr;
}

fn randomCondition(allocator: std.mem.Allocator, rng: std.Random, forced_in_len: ?usize) !Condition {
    if (forced_in_len) |len| {
        const arr = try allocator.alloc(typed.ScalarValue, len);
        for (arr, 0..) |*s, i| s.* = .{ .integer = @as(i64, @intCast(i + 1)) };
        return .{ .field_index = 3, .op = .in, .value = .{ .array = arr }, .field_type = .integer, .items_type = null };
    }

    const field_choice = rng.intRangeAtMost(u8, 0, 3);
    if (field_choice < 3) {
        const field_index = 3 + @as(usize, field_choice);
        const int_ops = [_]query_ast.Operator{ .eq, .ne, .gt, .gte, .lt, .lte, .in };
        const op = int_ops[rng.intRangeLessThan(usize, 0, int_ops.len)];
        if (op == .in) {
            const len: usize = switch (rng.intRangeAtMost(u8, 0, 2)) {
                0 => 1,
                1 => 3,
                else => 5,
            };
            return .{
                .field_index = field_index,
                .op = .in,
                .value = .{ .array = try randomIntArray(allocator, rng, len) },
                .field_type = .integer,
                .items_type = null,
            };
        }
        return .{
            .field_index = field_index,
            .op = op,
            .value = .{ .scalar = .{ .integer = rng.intRangeAtMost(i64, -2, 8) } },
            .field_type = .integer,
            .items_type = null,
        };
    }

    const text_ops = [_]query_ast.Operator{ .eq, .ne, .startsWith, .endsWith, .contains, .in };
    const text_choices = [_][]const u8{ "a", "b", "ab", "abc", "" };
    const op = text_ops[rng.intRangeLessThan(usize, 0, text_ops.len)];
    if (op == .in) {
        const len = rng.intRangeAtMost(usize, 1, 3);
        const arr = try allocator.alloc(typed.ScalarValue, len);
        for (arr) |*s| s.* = .{ .text = text_choices[rng.intRangeLessThan(usize, 0, text_choices.len)] };
        std.mem.sort(typed.ScalarValue, arr, {}, scalarLessThan);
        return .{
            .field_index = 6,
            .op = .in,
            .value = .{ .array = arr },
            .field_type = .text,
            .items_type = null,
        };
    }
    return .{
        .field_index = 6,
        .op = op,
        .value = .{ .scalar = .{ .text = text_choices[rng.intRangeLessThan(usize, 0, text_choices.len)] } },
        .field_type = .text,
        .items_type = null,
    };
}

fn makeRandomFilter(allocator: std.mem.Allocator, rng: std.Random, index: usize) !query_ast.QueryFilter {
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const scratch_alloc = scratch.allocator();

    const pure_or = index % 17 == 0;
    const and_count = if (pure_or) 0 else rng.intRangeAtMost(usize, 1, 3);
    const conds = try scratch_alloc.alloc(Condition, and_count);
    for (conds, 0..) |*c, i| {
        const forced_in_len: ?usize = if (index == 1 and i == 0)
            predicate_trie.max_indexed_in_items
        else if (index == 2 and i == 0)
            predicate_trie.max_indexed_in_items + 1
        else
            null;
        c.* = try randomCondition(scratch_alloc, rng, forced_in_len);
    }

    const with_or = pure_or or rng.intRangeAtMost(u8, 0, 2) == 0;
    if (!with_or) return qth.makeFilterWithConditions(allocator, conds);

    const clause_count = rng.intRangeAtMost(usize, 1, 2);
    const clauses = try scratch_alloc.alloc([]const Condition, clause_count);
    for (clauses) |*clause| {
        const clause_len = rng.intRangeAtMost(usize, 1, 2);
        const cond_slice = try scratch_alloc.alloc(Condition, clause_len);
        for (cond_slice) |*c| c.* = try randomCondition(scratch_alloc, rng, null);
        clause.* = cond_slice;
    }
    return qth.makeFilterWithOrClauses(allocator, conds, clauses);
}

fn randomRecord(allocator: std.mem.Allocator, rng: std.Random) !typed.Record {
    const x = if (rng.intRangeAtMost(u8, 0, 5) == 0)
        tth.valNil()
    else
        tth.valInt(rng.intRangeAtMost(i64, -2, 8));
    const room = if (rng.intRangeAtMost(u8, 0, 5) == 0)
        tth.valNil()
    else
        tth.valInt(rng.intRangeAtMost(i64, -2, 8));
    const sender = if (rng.intRangeAtMost(u8, 0, 5) == 0)
        tth.valNil()
    else
        tth.valInt(rng.intRangeAtMost(i64, -2, 8));
    const tag_choices = [_][]const u8{ "a", "b", "ab", "abc", "" };
    const tag = if (rng.intRangeAtMost(u8, 0, 5) == 0)
        tth.valNil()
    else
        tth.valText(tag_choices[rng.intRangeLessThan(usize, 0, tag_choices.len)]);
    return tth.recordFromValues(allocator, &.{ x, room, sender, tag });
}

test "SubscriptionEngine: indexed in and range deltas agree with reference predicate" {
    const allocator = std.testing.allocator;
    var engine = SubscriptionEngine.init(testing.io, allocator);
    defer engine.deinit();

    const Entry = struct {
        conn_id: u64,
        sub_id: u64,
        filter: query_ast.QueryFilter,
        active: bool,
    };
    var entries: std.ArrayList(Entry) = .empty;
    defer {
        for (entries.items) |*e| e.filter.deinit(allocator);
        entries.deinit(allocator);
    }

    var prng = std.Random.DefaultPrng.init(0xB302);
    const rng = prng.random();

    for (0..300) |i| {
        const filter = try makeRandomFilter(allocator, rng, i);
        try entries.append(allocator, .{
            .conn_id = i + 1,
            .sub_id = 1,
            .filter = filter,
            .active = true,
        });
        _ = try engine.subscribe(1, 0, entries.items[i].filter, i + 1, 1, @intCast(i % 4));
    }

    const Key = struct { conn_id: u64, sub_id: u64, op: SubscriptionEngine.MatchOp };

    for (0..200) |iteration| {
        if (iteration == 100) {
            for (entries.items) |*e| {
                if (e.active and e.conn_id % 3 == 0) {
                    engine.unsubscribe(e.conn_id, e.sub_id);
                    e.active = false;
                }
            }
            for (0..100) |j| {
                const idx = entries.items.len;
                const filter = try makeRandomFilter(allocator, rng, idx);
                try entries.append(allocator, .{
                    .conn_id = 1000 + j,
                    .sub_id = 1,
                    .filter = filter,
                    .active = true,
                });
                _ = try engine.subscribe(1, 0, entries.items[idx].filter, 1000 + @as(u64, @intCast(j)), 1, @intCast(j % 4));
            }
        }

        const old_record: ?typed.Record = if (iteration % 19 == 0) null else try randomRecord(allocator, rng);
        const new_record: ?typed.Record = if (iteration % 17 == 0) null else try randomRecord(allocator, rng);
        defer if (old_record) |r| r.deinit(allocator);
        defer if (new_record) |r| r.deinit(allocator);

        const matches = try engine.handleRecordChange(.{
            .namespace_id = 1,
            .table_index = 0,
            .old_record = old_record,
            .new_record = new_record,
        }, allocator);
        defer allocator.free(matches);

        var expected: std.AutoHashMapUnmanaged(Key, usize) = .empty;
        defer expected.deinit(allocator);
        for (entries.items) |*e| {
            if (!e.active) continue;
            const before = if (old_record) |r| try qth.evaluatePredicate(&e.filter.predicate, &r) else false;
            const after = if (new_record) |r| try qth.evaluatePredicate(&e.filter.predicate, &r) else false;
            const op: ?SubscriptionEngine.MatchOp = if (after) .set_op else if (before) .remove else null;
            if (op) |o| try expected.put(allocator, .{ .conn_id = e.conn_id, .sub_id = e.sub_id, .op = o }, 1);
        }

        var actual: std.AutoHashMapUnmanaged(Key, usize) = .empty;
        defer actual.deinit(allocator);
        for (matches) |m| {
            const gop = try actual.getOrPut(allocator, .{ .conn_id = m.connection_id, .sub_id = m.subscription_id, .op = m.op });
            if (!gop.found_existing) gop.value_ptr.* = 0;
            gop.value_ptr.* += 1;
        }

        try testing.expectEqual(expected.count(), actual.count());
        var it = expected.iterator();
        while (it.next()) |entry| {
            try testing.expectEqual(@as(usize, 1), actual.get(entry.key_ptr.*) orelse 0);
        }
    }

    for (entries.items) |*e| {
        if (e.active) engine.unsubscribe(e.conn_id, e.sub_id);
    }
    try testing.expectEqual(@as(usize, 0), engine.active_count.load(.acquire));
    try testing.expectEqual(@as(usize, 0), engine_test_helpers.groupCount(&engine));
}
