const builtin = @import("builtin");
const std = @import("std");

const query_ast = @import("../query/ast.zig");
const query_eval = @import("../query/eval.zig");
const qth = @import("../query/test_helpers.zig");
const tth = @import("../typed/test_helpers.zig");
const typed = @import("../typed/types.zig");
const RecordChange = @import("engine.zig").RecordChange;
const SubscriptionEngine = @import("engine.zig").SubscriptionEngine;

const is_tsan = builtin.sanitize_thread;
const testing = std.testing;
const Condition = query_ast.Condition;
const QueryFilter = query_ast.QueryFilter;
const ScalarValue = typed.ScalarValue;
const Value = typed.Value;

// recordFromValues places typed_values[k] at values[k + 3].

const f_x: usize = 3;
const f_room: usize = 4;
const f_sender: usize = 5;

const is_debug = builtin.mode == .debug;

fn nowNs() u64 {
    return @intCast(std.Io.Clock.awake.now(testing.io).toNanoseconds());
}

fn measureUpdate(
    engine: *SubscriptionEngine,
    change: RecordChange,
    expected: usize,
    label: []const u8,
) !f64 {
    const allocator = std.heap.smp_allocator;
    const iterations: usize = if (is_tsan) 100 else 500;
    const warmup: usize = 20;

    for (0..warmup) |_| {
        const matches = try engine.handleRecordChange(change, allocator);
        defer allocator.free(matches);
        try testing.expectEqual(expected, matches.len);
    }

    var total_ns: u64 = 0;
    for (0..iterations) |_| {
        const start = nowNs();
        const matches = try engine.handleRecordChange(change, allocator);
        try testing.expectEqual(expected, matches.len);
        allocator.free(matches);
        total_ns += nowNs() - start;
    }
    const avg_ms = @as(f64, @floatFromInt(total_ns)) / 1e6 / @as(f64, @floatFromInt(iterations));
    std.debug.print("{s} UPDATE ({d} matches): {d:.3} ms\n", .{ label, expected, avg_ms });
    return avg_ms;
}

test "SubscriptionEngine: non-eq in matching performance" {
    const allocator = std.heap.smp_allocator;
    var engine = SubscriptionEngine.init(testing.io, allocator);
    defer engine.deinit();

    const group_count: usize = 2500;
    var filters = try allocator.alloc(QueryFilter, group_count);
    var initialized: usize = 0;
    defer {
        for (filters[0..initialized]) |*f| f.deinit(allocator);
        allocator.free(filters);
    }

    var prng = std.Random.DefaultPrng.init(0xB301);
    const rng = prng.random();
    for (0..group_count) |i| {
        const arr = try allocator.alloc(ScalarValue, 3);
        for (arr) |*elem| elem.* = .{ .integer = rng.intRangeAtMost(i64, 0, 300) };
        var v: Value = .{ .array = arr };
        try v.sortedSet(allocator);
        defer v.deinit(allocator);

        filters[i] = try qth.makeFilterWithConditions(allocator, &[_]Condition{
            .{ .field_index = f_room, .op = .in, .value = v, .field_type = .integer, .items_type = null },
        });
        initialized += 1;
        _ = try engine.subscribe(1, 0, filters[i], @as(u64, @intCast(i + 1)), 1, 0);
    }

    // Pick a deterministic IN value with selective (15..40) match count.
    var chosen_room: i64 = -1;
    for (0..301) |candidate| {
        const probe = try tth.recordFromValues(allocator, &.{ tth.valInt(0), tth.valInt(@intCast(candidate)), tth.valInt(0) });
        defer probe.deinit(allocator);
        var count: usize = 0;
        for (filters) |*f| {
            const conds = f.predicate.conditions orelse return error.TestExpectedValue;
            if (try query_eval.evaluateCondition(&conds[0], &probe)) count += 1;
        }
        if (count >= 15 and count <= 40) {
            chosen_room = @intCast(candidate);
            break;
        }
    }
    try testing.expect(chosen_room >= 0);

    var rec = try tth.recordFromValues(allocator, &.{ tth.valInt(0), tth.valInt(chosen_room), tth.valInt(0) });
    defer rec.deinit(allocator);

    var expected: usize = 0;
    for (filters) |*f| {
        const conds = f.predicate.conditions orelse return error.TestExpectedValue;
        if (try query_eval.evaluateCondition(&conds[0], &rec)) expected += 1;
    }
    try testing.expect(expected >= 15 and expected <= 40);

    // Diagnostic: isolate collectMatches from handleRecordChange overhead.
    {
        const trie = engine.tries_by_collection.getPtr(.{ .namespace_id = 1, .table_index = 0 }) orelse return error.TestExpectedValue;
        var out: std.ArrayList(u64) = .empty;
        defer out.deinit(allocator);
        for (0..20) |_| try trie.collectMatches(&rec, &out, allocator);
        const start = nowNs();
        for (0..100) |_| {
            out.clearRetainingCapacity();
            try trie.collectMatches(&rec, &out, allocator);
        }
        std.debug.print("non-eq in collectMatches: {d:.3} ms\n", .{@as(f64, @floatFromInt(nowNs() - start)) / 1e6 / 100.0});
    }

    const avg = try measureUpdate(&engine, .{
        .namespace_id = 1,
        .table_index = 0,
        .old_record = rec,
        .new_record = rec,
    }, expected, "non-eq in");

    // Medians [ms] ReleaseSafe 0.004 / Debug 0.055 / TSan 0.494; budget ~3x (release floor).
    const target: f64 = if (is_tsan) 1.5 else if (is_debug) 0.17 else 0.05;
    try testing.expect(avg < target);
}

test "SubscriptionEngine: non-eq 1D selective range matching performance" {
    const allocator = std.heap.smp_allocator;
    var engine = SubscriptionEngine.init(testing.io, allocator);
    defer engine.deinit();

    const group_count: usize = 2500;
    for (0..group_count) |i| {
        var filter = try qth.makeFilterWithConditions(allocator, &[_]Condition{
            .{ .field_index = f_x, .op = .gte, .value = tth.valInt(@as(i64, @intCast(i)) * 1000), .field_type = .integer, .items_type = null },
        });
        defer filter.deinit(allocator);
        _ = try engine.subscribe(1, 0, filter, @as(u64, @intCast(i + 1)), 1, 0);
    }

    var rec = try tth.recordFromValues(allocator, &.{tth.valInt(100_000)});
    defer rec.deinit(allocator);
    var expected: usize = 0;
    var group_it = engine.groups.valueIterator();
    while (group_it.next()) |group| {
        const conds = group.filter.predicate.conditions orelse return error.TestExpectedValue;
        if (try query_eval.evaluateCondition(&conds[0], &rec)) expected += 1;
    }
    try testing.expectEqual(@as(usize, 101), expected);

    const avg = try measureUpdate(&engine, .{
        .namespace_id = 1,
        .table_index = 0,
        .old_record = rec,
        .new_record = rec,
    }, expected, "non-eq 1D selective range");

    // Medians [ms] ReleaseSafe 0.013 / Debug 0.165 / TSan 1.477; budget ~3x (release floor).
    const target: f64 = if (is_tsan) 4.5 else if (is_debug) 0.5 else 0.05;
    try testing.expect(avg < target);
}

test "SubscriptionEngine: non-eq 2-bound window matching performance" {
    const allocator = std.heap.smp_allocator;
    var engine = SubscriptionEngine.init(testing.io, allocator);
    defer engine.deinit();

    const group_count: usize = 2500;
    for (0..group_count) |i| {
        const lo: i64 = @as(i64, @intCast(i)) * 10;
        var filter = try qth.makeFilterWithConditions(allocator, &[_]Condition{
            .{ .field_index = f_x, .op = .gte, .value = tth.valInt(lo), .field_type = .integer, .items_type = null },
            .{ .field_index = f_x, .op = .lt, .value = tth.valInt(lo + 200), .field_type = .integer, .items_type = null },
        });
        defer filter.deinit(allocator);
        _ = try engine.subscribe(1, 0, filter, @as(u64, @intCast(i + 1)), 1, 0);
    }

    var rec = try tth.recordFromValues(allocator, &.{tth.valInt(12500)});
    defer rec.deinit(allocator);

    var expected: usize = 0;
    var gte_only: usize = 0;
    var group_it = engine.groups.valueIterator();
    while (group_it.next()) |group| {
        const conds = group.filter.predicate.conditions orelse return error.TestExpectedValue;
        if (try query_eval.evaluateCondition(&conds[0], &rec)) {
            gte_only += 1;
            if (try query_eval.evaluateCondition(&conds[1], &rec)) expected += 1;
        }
    }
    std.debug.print("non-eq 2-bound window: first-bound candidates={d} exact matches={d}\n", .{ gte_only, expected });
    try testing.expect(expected > 0 and expected < 50);

    const avg = try measureUpdate(&engine, .{
        .namespace_id = 1,
        .table_index = 0,
        .old_record = rec,
        .new_record = rec,
    }, expected, "non-eq 2-bound window");

    // Medians [ms] ReleaseSafe 0.160 / Debug 0.716 / TSan 11.027; budget ~3x.
    const target: f64 = if (is_tsan) 34 else if (is_debug) 2.2 else 0.5;
    try testing.expect(avg < target);
}

test "SubscriptionEngine: non-eq ne self-exclusion baseline performance" {
    const allocator = std.heap.smp_allocator;
    var engine = SubscriptionEngine.init(testing.io, allocator);
    defer engine.deinit();

    const group_count: usize = 2500;
    for (0..group_count) |i| {
        var filter = try qth.makeFilterWithConditions(allocator, &[_]Condition{
            .{ .field_index = f_sender, .op = .ne, .value = tth.valInt(@intCast(i)), .field_type = .integer, .items_type = null },
        });
        defer filter.deinit(allocator);
        _ = try engine.subscribe(1, 0, filter, @as(u64, @intCast(i + 1)), 1, 0);
    }

    var rec = try tth.recordFromValues(allocator, &.{ tth.valInt(0), tth.valInt(0), tth.valInt(100) });
    defer rec.deinit(allocator);
    const expected: usize = 2499;

    const avg = try measureUpdate(&engine, .{
        .namespace_id = 1,
        .table_index = 0,
        .old_record = rec,
        .new_record = rec,
    }, expected, "non-eq ne self-exclusion");

    // Medians [ms] ReleaseSafe 1.017 / Debug 6.352 / TSan 48.675; budget ~3x.
    const target: f64 = if (is_tsan) 160 else if (is_debug) 20 else 3.1;
    try testing.expect(avg < target);
}

const ChurnShared = struct {
    ready: std.atomic.Value(u32),
    gate: std.atomic.Value(u32),
    deadline: std.atomic.Value(u64),
};

const MatchThreadConfig = struct {
    engine: *SubscriptionEngine,
    allocator: std.mem.Allocator,
    change: RecordChange,
    expected_matches: usize,
    shared: *ChurnShared,
    results: []u64,
    index: usize,
};

const ChurnThreadConfig = struct {
    engine: *SubscriptionEngine,
    allocator: std.mem.Allocator,
    shared: *ChurnShared,
    namespace_id: i64,
    conn_id: u64,
    filter: *const QueryFilter,
    tick_ns: u64,
    pairs: []u64,
    index: usize,
};

fn runMatchThread(cfg: MatchThreadConfig) void {
    _ = cfg.shared.ready.fetchAdd(1, .release);
    while (cfg.shared.gate.load(.acquire) == 0) std.atomic.spinLoopHint();
    const deadline = cfg.shared.deadline.load(.acquire);
    var ops: u64 = 0;
    while (nowNs() < deadline) {
        const matches = cfg.engine.handleRecordChange(cfg.change, cfg.allocator) catch @panic("handleRecordChange failed");
        if (matches.len != cfg.expected_matches) @panic("unexpected match count");
        cfg.allocator.free(matches);
        ops += 1;
    }
    cfg.results[cfg.index] = ops;
}

fn runChurnThread(cfg: ChurnThreadConfig) void {
    _ = cfg.shared.ready.fetchAdd(1, .release);
    while (cfg.shared.gate.load(.acquire) == 0) std.atomic.spinLoopHint();
    const deadline = cfg.shared.deadline.load(.acquire);
    var pairs: u64 = 0;
    while (nowNs() < deadline) {
        cfg.engine.subscribe(cfg.namespace_id, 0, cfg.filter.*, cfg.conn_id, 1, 0) catch @panic("churn subscribe failed");
        cfg.engine.unsubscribe(cfg.conn_id, 1);
        pairs += 1;
        if (cfg.tick_ns > 0) {
            const target = nowNs() + cfg.tick_ns;
            while (nowNs() < target) std.atomic.spinLoopHint();
        }
    }
    cfg.pairs[cfg.index] = pairs;
}

fn runPhase(
    shared: *ChurnShared,
    match_configs: []const MatchThreadConfig,
    churn_configs: []const ChurnThreadConfig,
    phase_ns: u64,
) !struct { ops: u64, pairs: u64 } {
    shared.ready.store(0, .release);
    shared.gate.store(0, .release);
    shared.deadline.store(0, .release);

    var match_threads: [3]std.Thread = undefined;
    var churn_threads: [3]std.Thread = undefined;
    for (match_configs, 0..) |*cfg, i| {
        match_threads[i] = try std.Thread.spawn(.{}, runMatchThread, .{cfg.*});
    }
    for (churn_configs, 0..) |*cfg, i| {
        churn_threads[i] = try std.Thread.spawn(.{}, runChurnThread, .{cfg.*});
    }

    const expected_ready = match_configs.len + churn_configs.len;
    while (shared.ready.load(.acquire) < expected_ready) std.atomic.spinLoopHint();
    shared.deadline.store(nowNs() + phase_ns, .release);
    shared.gate.store(1, .release);

    for (match_threads[0..match_configs.len]) |t| t.join();
    for (churn_threads[0..churn_configs.len]) |t| t.join();

    var ops: u64 = 0;
    for (match_configs) |cfg| {
        // TSan's slow writer-preferring lock can starve one reader thread for
        // the whole phase; only require every thread to progress in native runs.
        if (!is_tsan) try testing.expect(cfg.results[cfg.index] > 0);
        ops += cfg.results[cfg.index];
    }
    var pairs: u64 = 0;
    for (churn_configs) |cfg| pairs += cfg.pairs[cfg.index];
    try testing.expect(if (is_tsan) ops > 0 else ops >= 10);
    return .{ .ops = ops, .pairs = pairs };
}

test "SubscriptionEngine: concurrent churn vs matching throughput" {
    const allocator = std.heap.smp_allocator;
    var engine = SubscriptionEngine.init(testing.io, allocator);
    defer engine.deinit();

    const r_count: usize = 3;
    const w_count: usize = 3;
    const phase_ns: u64 = if (is_tsan) 100 * std.time.ns_per_ms else if (is_debug) 50 * std.time.ns_per_ms else 150 * std.time.ns_per_ms;
    const tick_ns: u64 = 20_000; // 50,000 subscribe+unsubscribe pairs/sec per churn thread

    var match_filter = try qth.makeFilterWithConditions(allocator, &[_]Condition{
        .{ .field_index = f_x, .op = .gt, .value = tth.valInt(0), .field_type = .integer, .items_type = null },
    });
    defer match_filter.deinit(allocator);
    var anchor_filter = try qth.makeFilterWithConditions(allocator, &[_]Condition{
        .{ .field_index = f_x, .op = .eq, .value = tth.valInt(42), .field_type = .integer, .items_type = null },
    });
    defer anchor_filter.deinit(allocator);

    var rec_a = try tth.recordFromValues(allocator, &.{tth.valInt(5)});
    defer rec_a.deinit(allocator);
    const match_change = RecordChange{
        .namespace_id = 1,
        .table_index = 0,
        .new_record = rec_a,
        .old_record = null,
    };

    // Permanent anchors keep target groups alive across churn iterations.
    for (0..r_count) |r| {
        _ = try engine.subscribe(1, 0, match_filter, 800_000 + @as(u64, @intCast(r)), 1, 0);
    }
    for (0..w_count) |w| {
        _ = try engine.subscribe(100 + @as(i64, @intCast(w)), 0, anchor_filter, 900_000 + @as(u64, @intCast(w)), 99, 0);
        _ = try engine.subscribe(1, 0, anchor_filter, 900_000 + @as(u64, @intCast(w)), 98, 0);
    }

    // Structural check before timing.
    {
        const matches = try engine.handleRecordChange(match_change, allocator);
        defer allocator.free(matches);
        try testing.expectEqual(@as(usize, r_count), matches.len);
    }

    var shared = ChurnShared{
        .ready = std.atomic.Value(u32).init(0),
        .gate = std.atomic.Value(u32).init(0),
        .deadline = std.atomic.Value(u64).init(0),
    };
    var match_results: [3]u64 = @splat(0);
    var match_configs: [3]MatchThreadConfig = undefined;
    for (0..r_count) |r| {
        match_configs[r] = .{
            .engine = &engine,
            .allocator = allocator,
            .change = match_change,
            .expected_matches = r_count,
            .shared = &shared,
            .results = &match_results,
            .index = r,
        };
    }

    var churn_pairs: [3]u64 = @splat(0);
    var cross_configs: [3]ChurnThreadConfig = undefined;
    var same_configs: [3]ChurnThreadConfig = undefined;
    var throttled_configs: [3]ChurnThreadConfig = undefined;
    for (0..w_count) |w| {
        const conn_id = 50_000 + @as(u64, @intCast(w));
        const cross_ns = 100 + @as(i64, @intCast(w));
        cross_configs[w] = .{
            .engine = &engine,
            .allocator = allocator,
            .shared = &shared,
            .namespace_id = cross_ns,
            .conn_id = conn_id,
            .filter = &anchor_filter,
            .tick_ns = 0,
            .pairs = &churn_pairs,
            .index = w,
        };
        same_configs[w] = .{
            .engine = &engine,
            .allocator = allocator,
            .shared = &shared,
            .namespace_id = 1,
            .conn_id = conn_id,
            .filter = &anchor_filter,
            .tick_ns = 0,
            .pairs = &churn_pairs,
            .index = w,
        };
        throttled_configs[w] = .{
            .engine = &engine,
            .allocator = allocator,
            .shared = &shared,
            .namespace_id = cross_ns,
            .conn_id = conn_id,
            .filter = &anchor_filter,
            .tick_ns = tick_ns,
            .pairs = &churn_pairs,
            .index = w,
        };
    }
    const no_churn: [0]ChurnThreadConfig = .{};

    const a = try runPhase(&shared, &match_configs, &no_churn, phase_ns);
    const b = try runPhase(&shared, &match_configs, &cross_configs, phase_ns);
    const c = try runPhase(&shared, &match_configs, &same_configs, phase_ns);
    const d = try runPhase(&shared, &match_configs, &throttled_configs, phase_ns);

    const phase_ms = @as(f64, @floatFromInt(phase_ns)) / 1e6;
    const rate = struct {
        fn perMs(ops: u64, ms: f64) f64 {
            return @as(f64, @floatFromInt(ops)) / ms;
        }
    }.perMs;
    const a_rate = rate(a.ops, phase_ms);
    const b_rate = rate(b.ops, phase_ms);
    const c_rate = rate(c.ops, phase_ms);
    const d_rate = rate(d.ops, phase_ms);
    std.debug.print(
        "Churn vs matching [ops/ms]: A(no churn)={d:.1} B(cross)={d:.1} C(same)={d:.1} D(throttled cross, tick={d}ns)={d:.1} | B/A={d:.3} C/A={d:.3} D/A={d:.3} | total churn pairs/ms B={d:.1} C={d:.1} D={d:.1}\n",
        .{
            a_rate,                  b_rate,          c_rate,          tick_ns,                 d_rate,
            b_rate / a_rate,         c_rate / a_rate, d_rate / a_rate, rate(b.pairs, phase_ms), rate(c.pairs, phase_ms),
            rate(d.pairs, phase_ms),
        },
    );
    for (0..r_count) |r| engine.unsubscribe(800_000 + @as(u64, @intCast(r)), 1);
    for (0..w_count) |w| {
        const cid = 900_000 + @as(u64, @intCast(w));
        engine.unsubscribe(cid, 99);
        engine.unsubscribe(cid, 98);
    }
    try testing.expectEqual(@as(usize, 0), engine.active_count.load(.acquire));
    try testing.expectEqual(@as(usize, 0), engine.groups.count());
    try testing.expectEqual(@as(usize, 0), engine.subs_by_conn.count());
}
