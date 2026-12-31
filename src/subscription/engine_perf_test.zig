const builtin = @import("builtin");
const std = @import("std");

const query_ast = @import("../query/ast.zig");
const query_eval = @import("../query/eval.zig");
const qth = @import("../query/test_helpers.zig");
const tth = @import("../typed/test_helpers.zig");
const typed = @import("../typed/types.zig");
const engine_test_helpers = @import("engine_test_helpers.zig");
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
        const trie = engine_test_helpers.trieFor(&engine, .{ .namespace_id = 1, .table_index = 0 }) orelse return error.TestExpectedValue;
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
    for (&engine.stripes) |*stripe| {
        var group_it = stripe.groups.valueIterator();
        while (group_it.next()) |group| {
            const conds = group.filter.predicate.conditions orelse return error.TestExpectedValue;
            if (try query_eval.evaluateCondition(&conds[0], &rec)) expected += 1;
        }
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
    for (&engine.stripes) |*stripe| {
        var group_it = stripe.groups.valueIterator();
        while (group_it.next()) |group| {
            const conds = group.filter.predicate.conditions orelse return error.TestExpectedValue;
            if (try query_eval.evaluateCondition(&conds[0], &rec)) {
                gte_only += 1;
                if (try query_eval.evaluateCondition(&conds[1], &rec)) expected += 1;
            }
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

const latency_sample_interval_ns: u64 = 100 * std.time.ns_per_us;

const LatencySummary = struct {
    p50_ns: u64 = 0,
    p99_ns: u64 = 0,
    max_ns: u64 = 0,
};

const MatchThreadConfig = struct {
    engine: *SubscriptionEngine,
    allocator: std.mem.Allocator,
    change: RecordChange,
    expected_matches: usize,
    shared: *ChurnShared,
    results: []u64,
    index: usize,
    latency_samples: []u64 = &.{},
    latency_counts: []usize = &.{},
    sample_interval_ns: u64 = latency_sample_interval_ns,
};

const ChurnThreadConfig = struct {
    engine: *SubscriptionEngine,
    allocator: std.mem.Allocator,
    shared: *ChurnShared,
    namespace_id: i64,
    table_index: usize = 0,
    conn_id: u64,
    filter: *const QueryFilter,
    tick_ns: u64,
    pairs: []u64,
    index: usize,
    latency_samples: []u64 = &.{},
    latency_counts: []usize = &.{},
    sample_interval_ns: u64 = latency_sample_interval_ns,
};

inline fn takeSample(now: u64, next_sample_ns: *u64, sample_count: usize, capacity: usize, interval_ns: u64) bool {
    if (capacity == 0 or sample_count >= capacity or now < next_sample_ns.*) return false;
    next_sample_ns.* = now + interval_ns;
    return true;
}

fn runMatchThread(cfg: MatchThreadConfig) void {
    _ = cfg.shared.ready.fetchAdd(1, .release);
    while (cfg.shared.gate.load(.acquire) == 0) std.atomic.spinLoopHint();
    const deadline = cfg.shared.deadline.load(.acquire);
    var ops: u64 = 0;
    var latency_count: usize = 0;
    var next_sample_ns: u64 = 0;
    while (true) {
        const now = nowNs();
        if (now >= deadline) break;
        const sample = takeSample(now, &next_sample_ns, latency_count, cfg.latency_samples.len, cfg.sample_interval_ns);
        const op_started = if (sample) nowNs() else 0;
        const matches = cfg.engine.handleRecordChange(cfg.change, cfg.allocator) catch @panic("handleRecordChange failed");
        if (matches.len != cfg.expected_matches) @panic("unexpected match count");
        cfg.allocator.free(matches);
        if (sample) {
            cfg.latency_samples[latency_count] = @intCast(nowNs() - op_started);
            latency_count += 1;
        }
        ops += 1;
    }
    if (cfg.latency_counts.len > 0) cfg.latency_counts[cfg.index] = latency_count;
    cfg.results[cfg.index] = ops;
}

fn runChurnThread(cfg: ChurnThreadConfig) void {
    _ = cfg.shared.ready.fetchAdd(1, .release);
    while (cfg.shared.gate.load(.acquire) == 0) std.atomic.spinLoopHint();
    const deadline = cfg.shared.deadline.load(.acquire);
    var pairs: u64 = 0;
    var latency_count: usize = 0;
    var next_sample_ns: u64 = 0;
    while (true) {
        const now = nowNs();
        if (now >= deadline) break;
        const sample = takeSample(now, &next_sample_ns, latency_count, cfg.latency_samples.len, cfg.sample_interval_ns);
        const op_started = if (sample) nowNs() else 0;
        cfg.engine.subscribe(cfg.namespace_id, cfg.table_index, cfg.filter.*, cfg.conn_id, 1, 0) catch @panic("churn subscribe failed");
        cfg.engine.unsubscribe(cfg.conn_id, 1);
        if (sample) {
            cfg.latency_samples[latency_count] = @intCast(nowNs() - op_started);
            latency_count += 1;
        }
        pairs += 1;
        if (cfg.tick_ns > 0) {
            const target = nowNs() + cfg.tick_ns;
            while (nowNs() < target) std.atomic.spinLoopHint();
        }
    }
    if (cfg.latency_counts.len > 0) cfg.latency_counts[cfg.index] = latency_count;
    cfg.pairs[cfg.index] = pairs;
}

fn summarizeLatency(comptime Config: type, configs: []const Config, counts: []const usize, allocator: std.mem.Allocator) !LatencySummary {
    var total: usize = 0;
    for (configs) |cfg| total += counts[cfg.index];
    if (total == 0) return .{};

    const samples = try allocator.alloc(u64, total);
    defer allocator.free(samples);
    var offset: usize = 0;
    for (configs) |cfg| {
        const count = counts[cfg.index];
        @memcpy(samples[offset..][0..count], cfg.latency_samples[0..count]);
        offset += count;
    }
    std.mem.sort(u64, samples, {}, comptime std.sort.asc(u64));
    return .{
        .p50_ns = samples[(samples.len - 1) / 2],
        .p99_ns = samples[@min(samples.len - 1, samples.len * 99 / 100)],
        .max_ns = samples[samples.len - 1],
    };
}

fn runPhase(
    shared: *ChurnShared,
    match_configs: []const MatchThreadConfig,
    churn_configs: []const ChurnThreadConfig,
    phase_ns: u64,
) !struct { ops: u64, pairs: u64, match_latency: LatencySummary, churn_latency: LatencySummary } {
    const allocator = std.heap.smp_allocator;
    shared.ready.store(0, .release);
    shared.gate.store(0, .release);
    shared.deadline.store(0, .release);

    for (match_configs) |cfg| {
        if (cfg.latency_counts.len > 0) cfg.latency_counts[cfg.index] = 0;
    }
    for (churn_configs) |cfg| {
        if (cfg.latency_counts.len > 0) cfg.latency_counts[cfg.index] = 0;
    }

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
    if (match_configs.len > 0) try testing.expect(if (is_tsan) ops > 0 else ops >= 10);

    const match_latency = if (match_configs.len > 0 and match_configs[0].latency_counts.len > 0)
        try summarizeLatency(MatchThreadConfig, match_configs, match_configs[0].latency_counts, allocator)
    else
        LatencySummary{};
    const churn_latency = if (churn_configs.len > 0 and churn_configs[0].latency_counts.len > 0)
        try summarizeLatency(ChurnThreadConfig, churn_configs, churn_configs[0].latency_counts, allocator)
    else
        LatencySummary{};
    return .{ .ops = ops, .pairs = pairs, .match_latency = match_latency, .churn_latency = churn_latency };
}

test "SubscriptionEngine: concurrent churn vs matching throughput" {
    const allocator = std.heap.smp_allocator;
    var engine = SubscriptionEngine.init(testing.io, allocator);
    defer engine.deinit();

    const r_count: usize = 3;
    const w_count: usize = 3;
    const phase_ns: u64 = if (is_tsan) 100 * std.time.ns_per_ms else if (is_debug) 50 * std.time.ns_per_ms else 150 * std.time.ns_per_ms;
    const tick_ns: u64 = 20_000; // 50,000 subscribe+unsubscribe pairs/sec per churn thread
    const latency_capacity: usize = if (is_tsan) 256 else if (is_debug) 512 else 4096;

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
        _ = try engine.subscribe(1, 1, anchor_filter, 900_000 + @as(u64, @intCast(w)), 97, 0);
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
    const match_latency_samples = try allocator.alloc(u64, r_count * latency_capacity);
    defer allocator.free(match_latency_samples);
    var match_latency_counts: [r_count]usize = @splat(0);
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
            .latency_samples = match_latency_samples[r * latency_capacity ..][0..latency_capacity],
            .latency_counts = &match_latency_counts,
            .sample_interval_ns = latency_sample_interval_ns,
        };
    }

    var churn_pairs: [3]u64 = @splat(0);
    var cross_configs: [3]ChurnThreadConfig = undefined;
    var same_configs: [3]ChurnThreadConfig = undefined;
    var throttled_configs: [3]ChurnThreadConfig = undefined;
    var cross_table_configs: [3]ChurnThreadConfig = undefined;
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
        cross_table_configs[w] = .{
            .engine = &engine,
            .allocator = allocator,
            .shared = &shared,
            .namespace_id = 1,
            .table_index = 1,
            .conn_id = conn_id,
            .filter = &anchor_filter,
            .tick_ns = 0,
            .pairs = &churn_pairs,
            .index = w,
        };
    }
    const no_churn: [0]ChurnThreadConfig = .{};

    const a = try runPhase(&shared, &match_configs, &no_churn, phase_ns);
    const b = try runPhase(&shared, &match_configs, &cross_configs, phase_ns);
    const c = try runPhase(&shared, &match_configs, &same_configs, phase_ns);
    const d = try runPhase(&shared, &match_configs, &throttled_configs, phase_ns);
    const e = try runPhase(&shared, &match_configs, &cross_table_configs, phase_ns);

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
    const e_rate = rate(e.ops, phase_ms);
    std.debug.print(
        "Churn vs matching [ops/ms]: A(no churn)={d:.1} B(cross-ns)={d:.1} C(same-table)={d:.1} D(throttled cross-ns, tick={d}ns)={d:.1} E(cross-table)={d:.1} | B/A={d:.3} C/A={d:.3} D/A={d:.3} E/A={d:.3} | total churn pairs/ms B={d:.1} C={d:.1} D={d:.1} E={d:.1}\n",
        .{
            a_rate,                  b_rate,                  c_rate,                  tick_ns,
            d_rate,                  e_rate,                  b_rate / a_rate,         c_rate / a_rate,
            d_rate / a_rate,         e_rate / a_rate,         rate(b.pairs, phase_ms), rate(c.pairs, phase_ms),
            rate(d.pairs, phase_ms), rate(e.pairs, phase_ms),
        },
    );
    std.debug.print(
        "Match latency [ns]: A p50={d} p99={d} | B p50={d} p99={d} | C p50={d} p99={d} | D p50={d} p99={d} | E p50={d} p99={d}\n",
        .{
            a.match_latency.p50_ns, a.match_latency.p99_ns,
            b.match_latency.p50_ns, b.match_latency.p99_ns,
            c.match_latency.p50_ns, c.match_latency.p99_ns,
            d.match_latency.p50_ns, d.match_latency.p99_ns,
            e.match_latency.p50_ns, e.match_latency.p99_ns,
        },
    );
    for (0..r_count) |r| engine.unsubscribe(800_000 + @as(u64, @intCast(r)), 1);
    for (0..w_count) |w| {
        const cid = 900_000 + @as(u64, @intCast(w));
        engine.unsubscribe(cid, 99);
        engine.unsubscribe(cid, 98);
        engine.unsubscribe(cid, 97);
    }
    try testing.expectEqual(@as(usize, 0), engine.active_count.load(.acquire));
    try testing.expectEqual(@as(u32, 0), engine_test_helpers.groupCount(&engine));
    try testing.expectEqual(@as(usize, 0), engine.subs_by_conn.count());
}

test "SubscriptionEngine: subscription write overhead" {
    const allocator = std.heap.smp_allocator;
    const phase_ns: u64 = if (is_tsan) 100 * std.time.ns_per_ms else if (is_debug) 50 * std.time.ns_per_ms else 150 * std.time.ns_per_ms;
    const latency_capacity: usize = if (is_tsan) 256 else if (is_debug) 512 else 4096;
    const thread_counts = [_]usize{ 1, 3 };
    const modes = [_]struct { name: []const u8, create_groups: bool }{
        .{ .name = "join-existing", .create_groups = false },
        .{ .name = "create-destroy", .create_groups = true },
    };
    const no_matchers: [0]MatchThreadConfig = .{};

    for (modes) |mode| {
        for (thread_counts) |thread_count| {
            var engine = SubscriptionEngine.init(testing.io, allocator);
            defer engine.deinit();

            var anchor_filter = try qth.makeFilterWithConditions(allocator, &[_]Condition{
                .{ .field_index = f_x, .op = .eq, .value = tth.valInt(42), .field_type = .integer, .items_type = null },
            });
            defer anchor_filter.deinit(allocator);

            if (!mode.create_groups) {
                try engine.subscribe(1, 0, anchor_filter, 999_999, 99, 0);
            }

            var create_filters: [3]QueryFilter = undefined;
            var initialized_filters: usize = 0;
            defer {
                for (create_filters[0..initialized_filters]) |*filter| filter.deinit(allocator);
            }
            if (mode.create_groups) {
                for (0..thread_count) |i| {
                    create_filters[i] = try qth.makeFilterWithConditions(allocator, &[_]Condition{
                        .{
                            .field_index = f_x,
                            .op = .eq,
                            .value = tth.valInt(1000 + @as(i64, @intCast(i))),
                            .field_type = .integer,
                            .items_type = null,
                        },
                    });
                    initialized_filters += 1;
                }
            }

            var shared = ChurnShared{
                .ready = std.atomic.Value(u32).init(0),
                .gate = std.atomic.Value(u32).init(0),
                .deadline = std.atomic.Value(u64).init(0),
            };
            var churn_pairs: [3]u64 = @splat(0);
            const latency_samples = try allocator.alloc(u64, thread_count * latency_capacity);
            defer allocator.free(latency_samples);
            var latency_counts: [3]usize = @splat(0);
            var configs: [3]ChurnThreadConfig = undefined;
            for (0..thread_count) |i| {
                configs[i] = .{
                    .engine = &engine,
                    .allocator = allocator,
                    .shared = &shared,
                    .namespace_id = 1,
                    .table_index = 0,
                    .conn_id = 70_000 + @as(u64, @intCast(i)),
                    .filter = if (mode.create_groups) &create_filters[i] else &anchor_filter,
                    .tick_ns = 0,
                    .pairs = &churn_pairs,
                    .index = i,
                    .latency_samples = latency_samples[i * latency_capacity ..][0..latency_capacity],
                    .latency_counts = &latency_counts,
                    .sample_interval_ns = latency_sample_interval_ns,
                };
            }

            const result = try runPhase(&shared, &no_matchers, configs[0..thread_count], phase_ns);
            std.debug.print(
                "Subscription writes {s} ({d} thread(s)): {d:.1} pairs/ms | pair latency p50={d}ns p99={d}ns max={d}ns\n",
                .{
                    mode.name,
                    thread_count,
                    @as(f64, @floatFromInt(result.pairs)) / (@as(f64, @floatFromInt(phase_ns)) / 1e6),
                    result.churn_latency.p50_ns,
                    result.churn_latency.p99_ns,
                    result.churn_latency.max_ns,
                },
            );

            if (!mode.create_groups) engine.unsubscribe(999_999, 99);
            try testing.expectEqual(@as(usize, 0), engine.active_count.load(.acquire));
            try testing.expectEqual(@as(u32, 0), engine_test_helpers.groupCount(&engine));
            try testing.expectEqual(@as(usize, 0), engine.subs_by_conn.count());
        }
    }
}
