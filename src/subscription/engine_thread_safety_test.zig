const builtin = @import("builtin");
const std = @import("std");

const query_ast = @import("../query/ast.zig");
const qth = @import("../query/test_helpers.zig");
const tth = @import("../typed/test_helpers.zig");
const engine_mod = @import("engine.zig");
const engine_test_helpers = @import("engine_test_helpers.zig");
const CollectionKey = @import("engine.zig").CollectionKey;
const RecordChange = @import("engine.zig").RecordChange;
const SubscriptionEngine = @import("engine.zig").SubscriptionEngine;

const testing = std.testing;

test "SubscriptionEngine: concurrent subscribe and handleRecordChange" {
    const allocator = std.heap.smp_allocator;
    var engine = SubscriptionEngine.init(testing.io, allocator);
    defer engine.deinit();

    const anchor_thread_count: usize = 4;
    const anchors_per_thread: usize = 50;
    const anchor_count: u32 = anchor_thread_count * anchors_per_thread;
    const churn_thread_count: usize = 2;
    const match_thread_count: usize = 2;
    const iterations: usize = if (builtin.sanitize_thread) 100 else 500;

    var threads = try allocator.alloc(std.Thread, anchor_thread_count + churn_thread_count + match_thread_count);
    defer allocator.free(threads);
    var spawned: usize = 0;
    errdefer {
        for (threads[0..spawned]) |t| t.join();
    }

    // Anchor subscribers match val_bool(true); churn subscribers use the
    // non-matching val_bool(false) on the same collection, so concurrent
    // group creation/teardown cannot change the exact expected match count.
    var anchor_filter = try qth.makeFilterWithConditions(allocator, &[_]query_ast.Condition{
        .{ .field_index = 3, .op = .eq, .value = tth.valBool(true), .field_type = .boolean, .items_type = null },
    });
    defer anchor_filter.deinit(allocator);
    var churn_filter = try qth.makeFilterWithConditions(allocator, &[_]query_ast.Condition{
        .{ .field_index = 3, .op = .eq, .value = tth.valBool(false), .field_type = .boolean, .items_type = null },
    });
    defer churn_filter.deinit(allocator);

    const RunAnchors = struct {
        fn run(engine_ptr: *SubscriptionEngine, start_id: u32, filter: query_ast.QueryFilter) void {
            var i: u32 = 0;
            while (i < anchors_per_thread) : (i += 1) {
                engine_ptr.subscribe(1, 0, filter, start_id + i, 1, 0) catch @panic("anchor subscribe failed");
            }
        }
    };
    for (0..anchor_thread_count) |i| {
        threads[spawned] = try std.Thread.spawn(.{}, RunAnchors.run, .{
            &engine,
            @as(u32, @intCast(i * anchors_per_thread)),
            anchor_filter,
        });
        spawned += 1;
    }
    for (threads[0..spawned]) |t| t.join();
    spawned = 0;

    try testing.expectEqual(@as(u32, 1), engine_test_helpers.groupCount(&engine));
    try testing.expectEqual(anchor_count, engine.active_subs.count());

    const ChurnCtx = struct {
        engine_ptr: *SubscriptionEngine,
        filter: query_ast.QueryFilter,
        conn_id: u64,
        alloc: std.mem.Allocator,
        count: usize,
    };
    const RunChurn = struct {
        fn run(ctx: *ChurnCtx) void {
            const key = engine_mod.SubscriptionGroup.SubscriberKey{ .connection_id = ctx.conn_id, .id = 1 };
            for (0..ctx.count) |_| {
                ctx.engine_ptr.subscribe(1, 0, ctx.filter, ctx.conn_id, 1, 0) catch @panic("churn subscribe failed");
                var query = ctx.engine_ptr.getSubscriptionQuery(ctx.alloc, key) catch @panic("getSubscriptionQuery failed");
                if (query) |*owned| owned.deinit(ctx.alloc) else @panic("churn query missing");
                ctx.engine_ptr.unsubscribe(ctx.conn_id, 1);
            }
        }
    };
    var churn_ctxs: [churn_thread_count]ChurnCtx = undefined;
    for (0..churn_thread_count) |i| {
        churn_ctxs[i] = .{
            .engine_ptr = &engine,
            .filter = churn_filter,
            .conn_id = 10_000 + i,
            .alloc = allocator,
            .count = iterations,
        };
        threads[spawned] = try std.Thread.spawn(.{}, RunChurn.run, .{&churn_ctxs[i]});
        spawned += 1;
    }

    var record = try tth.recordFromValues(allocator, &.{tth.valBool(true)});
    defer record.deinit(allocator);
    const change = RecordChange{
        .namespace_id = 1,
        .table_index = 0,
        .new_record = record,
        .old_record = null,
    };
    const MatchResult = struct { mismatches: usize = 0 };
    var match_results: [match_thread_count]MatchResult = @splat(.{});
    const RunMatch = struct {
        fn run(engine_ptr: *SubscriptionEngine, chg: RecordChange, alloc: std.mem.Allocator, expected: u32, result: *MatchResult) void {
            for (0..iterations) |_| {
                const matches = engine_ptr.handleRecordChange(chg, alloc) catch @panic("handleRecordChange failed");
                if (matches.len != expected) result.mismatches += 1;
                for (matches) |m| {
                    if (m.connection_id >= expected) result.mismatches += 1;
                }
                alloc.free(matches);
            }
        }
    };
    for (0..match_thread_count) |i| {
        threads[spawned] = try std.Thread.spawn(.{}, RunMatch.run, .{
            &engine,
            change,
            allocator,
            anchor_count,
            &match_results[i],
        });
        spawned += 1;
    }

    for (threads[0..spawned]) |t| t.join();

    for (match_results) |r| try testing.expectEqual(@as(usize, 0), r.mismatches);
    try testing.expectEqual(anchor_count, engine.active_subs.count());
    try testing.expectEqual(@as(u32, 1), engine_test_helpers.groupCount(&engine));
    const final_matches = try engine.handleRecordChange(change, allocator);
    defer allocator.free(final_matches);
    try testing.expectEqual(@as(usize, anchor_count), final_matches.len);
}

test "SubscriptionEngine: concurrent unsubscribe with multi-group contention" {
    const allocator = std.heap.smp_allocator;
    var engine = SubscriptionEngine.init(testing.io, allocator);
    defer engine.deinit();

    const thread_count: usize = 4;
    const subs_per_thread: usize = 100;

    // Each thread subscribes with its own filter (different values) to the same collection,
    // creating 4 groups on one collection that concurrent unsubscribes tear down together.
    var threads = try allocator.alloc(std.Thread, thread_count);
    defer allocator.free(threads);

    const run_subscribe = struct {
        fn run(engine_ptr: *SubscriptionEngine, start_id: u32, sub_count: u32, alloc: std.mem.Allocator) void {
            // Each thread uses a unique filter value so groups don't merge
            var filter = qth.makeFilterWithConditions(alloc, &[_]query_ast.Condition{
                .{ .field_index = 2, .op = .eq, .value = tth.valInt(@intCast(start_id + 1)), .field_type = .integer, .items_type = null },
            }) catch @panic("OOM");
            defer filter.deinit(alloc);

            var i: u32 = 0;
            while (i < sub_count) : (i += 1) {
                const conn_id = start_id + i;
                _ = engine_ptr.subscribe(1, 0, filter, conn_id, 1, 0) catch @panic("subscribe failed");
            }
        }
    }.run;

    for (0..thread_count) |i| {
        threads[i] = try std.Thread.spawn(.{}, run_subscribe, .{
            &engine,
            @as(u32, @intCast(i * subs_per_thread)),
            @as(u32, @intCast(subs_per_thread)),
            allocator,
        });
    }

    for (threads) |t| t.join();

    // 4 groups (one per distinct filter), all on the same collection (1, 0)
    try testing.expectEqual(@as(u32, thread_count), engine_test_helpers.groupCount(&engine));
    try testing.expectEqual(@as(u32, thread_count * subs_per_thread), engine.active_subs.count());

    // Verify the collection trie holds the 4 groups
    const coll_key = CollectionKey{ .namespace_id = 1, .table_index = 0 };
    try testing.expect(engine_test_helpers.trieFor(&engine, coll_key) != null);

    // Concurrent unsubscribe: each thread unsubscribes its own 100 subscribers
    // while live handleRecordChange readers race trie/group teardown.
    const RunUnsubscribe = struct {
        fn run(engine_ptr: *SubscriptionEngine, start_id: u32) void {
            for (0..subs_per_thread) |i| {
                const conn_id = start_id + @as(u32, @intCast(i));
                engine_ptr.unsubscribe(conn_id, 1);
            }
        }
    };
    for (0..thread_count) |i| {
        threads[i] = try std.Thread.spawn(.{}, RunUnsubscribe.run, .{
            &engine,
            @as(u32, @intCast(i * subs_per_thread)),
        });
    }

    var record = try tth.recordFromValues(allocator, &.{tth.valInt(1)});
    defer record.deinit(allocator);
    const change = RecordChange{
        .namespace_id = 1,
        .table_index = 0,
        .new_record = record,
        .old_record = null,
    };
    const MatchResult = struct { violations: usize = 0 };
    var results: [2]MatchResult = @splat(.{});
    const RunMatch = struct {
        fn run(engine_ptr: *SubscriptionEngine, chg: RecordChange, alloc: std.mem.Allocator, result: *MatchResult) void {
            for (0..500) |_| {
                const matches = engine_ptr.handleRecordChange(chg, alloc) catch @panic("handleRecordChange failed");
                if (matches.len > subs_per_thread) result.violations += 1;
                for (matches) |m| {
                    if (m.connection_id >= subs_per_thread) result.violations += 1;
                }
                alloc.free(matches);
            }
        }
    };
    var match_threads: [2]std.Thread = undefined;
    for (0..2) |i| {
        match_threads[i] = try std.Thread.spawn(.{}, RunMatch.run, .{ &engine, change, allocator, &results[i] });
    }

    for (threads) |t| t.join();
    for (match_threads) |t| t.join();
    for (results) |r| try testing.expectEqual(@as(usize, 0), r.violations);

    // All groups torn down: every subscriber was the last in its group,
    // so each unsubscribe removed its group from all indexes.
    try testing.expectEqual(@as(u32, 0), engine_test_helpers.groupCount(&engine));
    try testing.expectEqual(@as(u32, 0), engine_test_helpers.groupsByFilterCount(&engine));
    try testing.expect(engine_test_helpers.trieFor(&engine, coll_key) == null);
    try testing.expectEqual(@as(u32, 0), engine.active_subs.count());
}

fn differentStripeCollection(engine: *SubscriptionEngine, namespace_id: i64, table_index: usize) ?CollectionKey {
    const base = engine.stripeIndex(namespace_id, table_index);
    var candidate = namespace_id + 1;
    var attempts: usize = 0;
    while (attempts < 256) : (attempts += 1) {
        if (engine.stripeIndex(candidate, table_index) != base) {
            return .{ .namespace_id = candidate, .table_index = table_index };
        }
        candidate += 1;
    }
    return null;
}

test "SubscriptionEngine: churn on same and different stripes preserves matches and registry state" {
    const allocator = std.heap.smp_allocator;
    const iterations: usize = if (builtin.sanitize_thread) 50 else if (builtin.mode == .debug) 200 else 2000;

    for ([_]bool{ false, true }) |distinct_stripes| {
        var engine = SubscriptionEngine.init(testing.io, allocator);
        defer engine.deinit();

        var match_filter = try qth.makeFilterWithConditions(allocator, &[_]query_ast.Condition{
            .{ .field_index = 3, .op = .gt, .value = tth.valInt(0), .field_type = .integer, .items_type = null },
        });
        defer match_filter.deinit(allocator);
        var churn_filter = try qth.makeFilterWithConditions(allocator, &[_]query_ast.Condition{
            .{ .field_index = 3, .op = .lt, .value = tth.valInt(0), .field_type = .integer, .items_type = null },
        });
        defer churn_filter.deinit(allocator);

        const target = CollectionKey{ .namespace_id = 1, .table_index = 0 };
        const churn = if (distinct_stripes)
            differentStripeCollection(&engine, target.namespace_id, target.table_index) orelse return error.TestExpectedValue
        else
            target;

        try engine.subscribe(target.namespace_id, target.table_index, match_filter, 1, 1, 0);

        const churn_runner = struct {
            fn run(
                engine_ptr: *SubscriptionEngine,
                key: CollectionKey,
                filter: query_ast.QueryFilter,
                count: usize,
                alloc: std.mem.Allocator,
            ) void {
                _ = @TypeOf(count);
                const sub_key = engine_mod.SubscriptionGroup.SubscriberKey{ .connection_id = 2, .id = 1 };
                for (0..count) |_| {
                    engine_ptr.subscribe(key.namespace_id, key.table_index, filter, 2, 1, 0) catch @panic("churn subscribe failed");
                    var query = engine_ptr.getSubscriptionQuery(alloc, sub_key) catch @panic("getSubscriptionQuery failed");
                    if (query) |*owned| {
                        owned.deinit(alloc);
                    } else {
                        @panic("subscription query missing");
                    }
                    engine_ptr.unsubscribe(2, 1);
                }
            }
        };

        var rec = try tth.recordFromValues(allocator, &.{tth.valInt(5)});
        defer rec.deinit(allocator);
        const change = RecordChange{
            .namespace_id = target.namespace_id,
            .table_index = target.table_index,
            .new_record = rec,
            .old_record = null,
        };

        const churn_thread = try std.Thread.spawn(.{}, churn_runner.run, .{ &engine, churn, churn_filter, iterations, allocator });
        {
            errdefer churn_thread.join();
            for (0..iterations) |_| {
                const matches = try engine.handleRecordChange(change, allocator);
                defer allocator.free(matches);
                try testing.expectEqual(@as(usize, 1), matches.len);
                try testing.expectEqual(@as(u64, 1), matches[0].connection_id);
            }
        }
        churn_thread.join();

        try testing.expectEqual(@as(usize, 1), engine.active_count.load(.acquire));
        try testing.expectEqual(@as(u32, 1), engine_test_helpers.groupCount(&engine));
        try testing.expectEqual(@as(u32, 1), engine.active_subs.count());
        try testing.expectEqual(@as(usize, 1), engine.subs_by_conn.get(1).?.items.len);

        engine.unsubscribe(1, 1);
        try testing.expectEqual(@as(usize, 0), engine.active_count.load(.acquire));
        try testing.expectEqual(@as(u32, 0), engine_test_helpers.groupCount(&engine));
        try testing.expectEqual(@as(usize, 0), engine.subs_by_conn.count());
    }
}
