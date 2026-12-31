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

    const thread_count: usize = 4;
    const subs_per_thread: usize = 100;
    const total_subs = thread_count * subs_per_thread;

    var threads = try allocator.alloc(std.Thread, thread_count);
    defer allocator.free(threads);

    const run_subscribe = struct {
        fn run(engine_ptr: *SubscriptionEngine, start_id: u32, sub_count: u32, alloc: std.mem.Allocator) void {
            var filter = qth.makeFilterWithConditions(alloc, &[_]query_ast.Condition{
                .{ .field_index = 3, .op = .eq, .value = tth.valBool(true), .field_type = .boolean, .items_type = null },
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

    try testing.expectEqual(@as(u32, 1), engine_test_helpers.groupCount(&engine));
    try testing.expectEqual(@as(u32, total_subs), engine.active_subs.count());

    // Concurrent handleRecordChange with match count verification
    const ThreadResult = struct {
        count: u64,
    };
    var results: [thread_count]ThreadResult = @splat(.{ .count = 0 });

    const run_handle = struct {
        fn run(engine_ptr: *SubscriptionEngine, alloc: std.mem.Allocator, result: *ThreadResult) void {
            var r = tth.recordFromValues(alloc, &.{tth.valBool(true)}) catch @panic("recordFromValues failed");
            defer r.deinit(alloc);

            const change = RecordChange{
                .namespace_id = 1,
                .table_index = 0,
                .new_record = r,
                .old_record = null,
            };

            var local_count: u64 = 0;
            for (0..100) |_| {
                const matches = engine_ptr.handleRecordChange(change, alloc) catch @panic("handleRecordChange failed");
                local_count += matches.len;
                alloc.free(matches);
            }
            result.count = local_count;
        }
    }.run;

    for (0..thread_count) |i| {
        threads[i] = try std.Thread.spawn(.{}, run_handle, .{ &engine, allocator, &results[i] });
    }

    for (threads) |t| t.join();

    // Each of 400 subscribers is matched 100 times per call = 40,000 matches per thread
    // 4 threads = 160,000 total matches
    var total: u64 = 0;
    for (results) |r| total += r.count;
    const expected: u64 = total_subs * 100 * thread_count;
    try testing.expectEqual(expected, total);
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

    // Concurrent unsubscribe: each thread unsubscribes its own 100 subscribers.
    const run_unsubscribe = struct {
        fn run(engine_ptr: *SubscriptionEngine, start_id: u32, sub_count: u32) void { // zwanzig-disable-line: unused-parameter
            for (0..sub_count) |i| {
                const conn_id = start_id + @as(u32, @intCast(i));
                engine_ptr.unsubscribe(conn_id, 1);
            }
        }
    }.run;

    for (0..thread_count) |i| {
        threads[i] = try std.Thread.spawn(.{}, run_unsubscribe, .{
            &engine,
            @as(u32, @intCast(i * subs_per_thread)),
            @as(u32, @intCast(subs_per_thread)),
        });
    }

    for (threads) |t| t.join();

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

        var stop = std.atomic.Value(bool).init(false);
        var failed = std.atomic.Value(bool).init(false);

        const matcher = struct {
            fn run(
                engine_ptr: *SubscriptionEngine,
                change: RecordChange,
                stop_flag: *std.atomic.Value(bool),
                failed_flag: *std.atomic.Value(bool),
                alloc: std.mem.Allocator,
            ) void {
                while (!stop_flag.load(.acquire)) {
                    const matches = engine_ptr.handleRecordChange(change, alloc) catch {
                        failed_flag.store(true, .release);
                        return;
                    };
                    if (matches.len != 1 or matches[0].connection_id != 1) failed_flag.store(true, .release);
                    alloc.free(matches);
                }
            }
        };

        const churn_runner = struct {
            fn run(
                engine_ptr: *SubscriptionEngine,
                key: CollectionKey,
                filter: query_ast.QueryFilter,
                count: usize,
                failed_flag: *std.atomic.Value(bool),
                alloc: std.mem.Allocator,
            ) void {
                const sub_key = engine_mod.SubscriptionGroup.SubscriberKey{ .connection_id = 2, .id = 1 };
                var i: usize = 0;
                while (i < count) : (i += 1) {
                    engine_ptr.subscribe(key.namespace_id, key.table_index, filter, 2, 1, 0) catch {
                        failed_flag.store(true, .release);
                        return;
                    };
                    const query = engine_ptr.getSubscriptionQuery(alloc, sub_key) catch {
                        failed_flag.store(true, .release);
                        engine_ptr.unsubscribe(2, 1);
                        return;
                    };
                    if (query) |q| {
                        var owned = q;
                        owned.deinit(alloc);
                    } else {
                        failed_flag.store(true, .release);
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

        const match_thread = try std.Thread.spawn(.{}, matcher.run, .{ &engine, change, &stop, &failed, allocator });
        const churn_thread = try std.Thread.spawn(.{}, churn_runner.run, .{ &engine, churn, churn_filter, iterations, &failed, allocator });
        churn_thread.join();
        stop.store(true, .release);
        match_thread.join();

        try testing.expect(!failed.load(.acquire));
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
