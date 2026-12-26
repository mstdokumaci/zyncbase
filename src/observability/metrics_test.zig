const std = @import("std");

const ServerMetrics = @import("metrics.zig").ServerMetrics;

const testing = std.testing;

test "ServerMetrics increments are independent" {
    var m = ServerMetrics.init(1000);
    m.recordConnectionOpen(0);
    m.recordConnectionOpen(2);
    m.recordMessageReceived(1);
    m.recordMessagesSent(3, 3);
    m.recordMessageSent(0);
    m.recordRateLimitRejection(2);
    m.recordErrorSent(1);
    const s = m.snapshot();
    try testing.expectEqual(@as(u64, 2), s.connections_total);
    try testing.expectEqual(@as(u64, 1), s.messages_received_total);
    try testing.expectEqual(@as(u64, 4), s.messages_sent_total);
    try testing.expectEqual(@as(u64, 1), s.rate_limit_rejections_total);
    try testing.expectEqual(@as(u64, 1), s.errors_sent_total);
    try testing.expectEqual(@as(i64, 1000), m.started_at);
}

test "ServerMetrics counts admission rejections by error" {
    var m = ServerMetrics.init(0);
    m.recordRejection(0, error.WriteQueueFull);
    m.recordRejection(1, error.ReadQueueFull);
    m.recordRejection(3, error.ReadQueueFull);
    m.recordRejection(2, error.TooManySubscriptions);
    m.recordRejection(0, error.AccessDenied);
    const s = m.snapshot();
    try testing.expectEqual(@as(u64, 1), s.write_rejections_total);
    try testing.expectEqual(@as(u64, 2), s.read_rejections_total);
    try testing.expectEqual(@as(u64, 1), s.subscription_rejections_total);
}

test "ServerMetrics: concurrent per-loop writes sum exactly under scraping" {
    var m = ServerMetrics.init(0);
    const iterations: usize = 2_000;
    const ThreadCtx = struct {
        metrics: *ServerMetrics,
        loop_id: u8,
        failure: ?anyerror = null,

        fn run(ctx: *@This()) void {
            ctx.runInternal() catch |err| {
                std.log.err("metrics concurrent write failed: {}", .{err});
                ctx.failure = err;
            };
        }

        fn runInternal(ctx: *@This()) !void {
            for (0..iterations) |_| {
                ctx.metrics.recordMessageReceived(ctx.loop_id);
                ctx.metrics.recordDrainGroup(ctx.loop_id);
                ctx.metrics.recordWsFrame(ctx.loop_id, 8);
            }
        }
    };

    var contexts: [4]ThreadCtx = undefined;
    var threads: [4]std.Thread = undefined;
    for (&contexts, 0..) |*ctx, loop| {
        ctx.* = .{ .metrics = &m, .loop_id = @intCast(loop) };
        threads[loop] = try std.Thread.spawn(.{}, ThreadCtx.run, .{ctx});
    }
    // Scrape while the loops are writing.
    for (0..iterations / 10) |_| _ = m.snapshot();
    for (threads) |t| t.join();
    for (contexts) |ctx| if (ctx.failure) |err| return err;

    const s = m.snapshot();
    const expected: u64 = iterations * contexts.len;
    try testing.expectEqual(expected, s.messages_received_total);
    try testing.expectEqual(expected, s.drain_groups_total);
    try testing.expectEqual(expected, s.ws_frames_sent_total);
    try testing.expectEqual(expected * 8, s.ws_frame_bytes_total);
}
