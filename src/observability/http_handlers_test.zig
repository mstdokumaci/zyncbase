const std = @import("std");

const handlers = @import("http_handlers.zig");

fn testSnapshot() handlers.StatsSnapshot {
    return .{
        .uptime_seconds = 0,
        .connections_active = 0,
        .connections_total = 0,
        .messages_received_total = 0,
        .messages_sent_total = 0,
        .errors_sent_total = 0,
        .rate_limit_rejections_total = 0,
        .write_rejections_total = 0,
        .read_rejections_total = 0,
        .subscription_rejections_total = 0,
        .write_pending = 0,
        .read_pending = 0,
        .subscriptions_active = 0,
        .last_checkpoint_time = 0,
        .wal_size_bytes = 0,
        .checkpoint_count = 0,
        .failed_checkpoint_count = 0,
        .last_checkpoint_duration_ms = 0,
    };
}

test "statsAuth: unconfigured token hides the endpoints" {
    try std.testing.expectEqual(handlers.StatsAuth.not_found, handlers.statsAuth(null, null));
    try std.testing.expectEqual(handlers.StatsAuth.not_found, handlers.statsAuth(null, "Bearer whatever"));
    try std.testing.expectEqual(handlers.StatsAuth.not_found, handlers.statsAuth("", "Bearer "));
}

test "statsAuth: bearer token matrix" {
    const token = "correct horse battery staple";
    try std.testing.expectEqual(handlers.StatsAuth.unauthorized, handlers.statsAuth(token, null));
    try std.testing.expectEqual(handlers.StatsAuth.unauthorized, handlers.statsAuth(token, "Basic dXNlcjpwYXNz"));
    try std.testing.expectEqual(handlers.StatsAuth.unauthorized, handlers.statsAuth(token, "Bearer wrong"));
    try std.testing.expectEqual(handlers.StatsAuth.unauthorized, handlers.statsAuth(token, "Bearer"));
    try std.testing.expectEqual(handlers.StatsAuth.authorized, handlers.statsAuth(token, "Bearer correct horse battery staple"));
    // The scheme is case-insensitive (RFC 7235); the token itself is not.
    try std.testing.expectEqual(handlers.StatsAuth.authorized, handlers.statsAuth(token, "bearer correct horse battery staple"));
    try std.testing.expectEqual(handlers.StatsAuth.unauthorized, handlers.statsAuth(token, "Bearer Correct Horse Battery Staple"));
}

test "renderPrometheus: valid text exposition" {
    var buf: [4096]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    var s = testSnapshot();
    s.uptime_seconds = 42;
    s.last_checkpoint_duration_ms = 1500;
    try handlers.renderPrometheus(&w, s);
    const body = w.buffered();

    try std.testing.expect(std.mem.indexOf(u8, body, "# TYPE zyncbase_connections_active gauge\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "# TYPE zyncbase_messages_sent_total counter\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "zyncbase_uptime_seconds 42\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "zyncbase_last_checkpoint_duration_seconds 1.5\n") != null);
    try std.testing.expect(std.mem.indexOfScalar(u8, body, '{') == null);
    try std.testing.expect(std.mem.indexOfScalar(u8, body, '"') == null);

    var lines = std.mem.splitScalar(u8, body, '\n');
    var metric_count: usize = 0;
    while (lines.next()) |line| {
        if (line.len == 0 or line[0] == '#') continue;
        const space = std.mem.lastIndexOfScalar(u8, line, ' ') orelse return error.TestExpectedValueSeparator;
        for (line[0..space]) |ch| {
            try std.testing.expect(std.ascii.isAlphanumeric(ch) or ch == '_');
        }
        _ = try std.fmt.parseFloat(f64, line[space + 1 ..]);
        metric_count += 1;
    }
    try std.testing.expectEqual(@as(usize, 18), metric_count);
}

test "renderPrometheus: max values fit the handler buffer" {
    var buf: [4096]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    var s = testSnapshot();
    s.uptime_seconds = std.math.maxInt(i64);
    s.connections_active = std.math.maxInt(usize);
    s.connections_total = std.math.maxInt(u64);
    s.messages_received_total = std.math.maxInt(u64);
    s.messages_sent_total = std.math.maxInt(u64);
    s.errors_sent_total = std.math.maxInt(u64);
    s.rate_limit_rejections_total = std.math.maxInt(u64);
    s.write_rejections_total = std.math.maxInt(u64);
    s.read_rejections_total = std.math.maxInt(u64);
    s.subscription_rejections_total = std.math.maxInt(u64);
    s.write_pending = std.math.maxInt(usize);
    s.read_pending = std.math.maxInt(usize);
    s.subscriptions_active = std.math.maxInt(usize);
    s.last_checkpoint_time = std.math.maxInt(i64);
    s.wal_size_bytes = std.math.maxInt(usize);
    s.checkpoint_count = std.math.maxInt(u64);
    s.failed_checkpoint_count = std.math.maxInt(u64);
    s.last_checkpoint_duration_ms = std.math.maxInt(u64);
    try handlers.renderPrometheus(&w, s);
    try std.testing.expect(w.buffered().len < buf.len);
}

test "renderStatsJson: nested shape is preserved" {
    var buf: [2048]u8 = undefined;
    var s = testSnapshot();
    s.uptime_seconds = 7;
    s.connections_active = 2;
    s.last_checkpoint_duration_ms = 1500;
    const body = try handlers.renderStatsJson(&buf, s);

    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, body, .{});
    defer parsed.deinit();
    const root = parsed.value.object;
    try std.testing.expectEqual(@as(i64, 7), root.get("uptime_seconds").?.integer);
    try std.testing.expectEqual(@as(i64, 2), root.get("connections").?.object.get("active").?.integer);
    try std.testing.expectEqual(@as(i64, 1500), root.get("storage").?.object.get("last_checkpoint_duration_ms").?.integer);
}
