const std = @import("std");

const uws = @import("../uwebsockets_wrapper.zig");
const CheckpointWorker = @import("../checkpoint_worker.zig").CheckpointWorker;
const StorageEngine = @import("../storage_engine.zig").StorageEngine;
const ServerMetrics = @import("metrics.zig").ServerMetrics;

const c = uws.c;

const json_buffer_size = 2048;
const prometheus_buffer_size = 4096;

pub const HttpContext = struct {
    ssl: bool,
    io: std.Io,
    metrics: *ServerMetrics,
    active_connection_count: *std.atomic.Value(usize),
    checkpoint_worker: *CheckpointWorker,
    storage_engine: *StorageEngine,
    active_subscriptions: *const std.atomic.Value(usize),
    /// Bearer token for GET /stats and GET /metrics; both return 404 when null.
    stats_token: ?[]const u8,
};

/// One scrape's worth of values, shared by the JSON and Prometheus renderers.
pub const StatsSnapshot = struct {
    uptime_seconds: i64,
    connections_active: usize,
    connections_total: u64,
    messages_received_total: u64,
    messages_sent_total: u64,
    send_drains_total: u64 = 0,
    drain_groups_total: u64 = 0,
    ws_frames_sent_total: u64 = 0,
    ws_frame_bytes_total: u64 = 0,
    errors_sent_total: u64,
    rate_limit_rejections_total: u64,
    write_rejections_total: u64,
    read_rejections_total: u64,
    subscription_rejections_total: u64,
    write_pending: usize,
    read_pending: usize,
    subscriptions_active: usize,
    last_checkpoint_time: i64,
    wal_size_bytes: usize,
    checkpoint_count: u64,
    failed_checkpoint_count: u64,
    last_checkpoint_duration_ms: u64,
};

fn snapshot(ctx: *HttpContext) StatsSnapshot {
    const metrics = ctx.metrics;
    const now = std.Io.Clock.real.now(ctx.io).toSeconds();
    const ckpt = ctx.checkpoint_worker.getMetrics();
    return .{
        .uptime_seconds = @max(0, now - metrics.started_at),
        .connections_active = ctx.active_connection_count.load(.acquire),
        .connections_total = metrics.connections_total.load(.monotonic),
        .messages_received_total = metrics.messages_received_total.load(.monotonic),
        .messages_sent_total = metrics.messages_sent_total.load(.monotonic),
        .send_drains_total = metrics.send_drains_total.load(.monotonic),
        .drain_groups_total = metrics.drain_groups_total.load(.monotonic),
        .ws_frames_sent_total = metrics.ws_frames_sent_total.load(.monotonic),
        .ws_frame_bytes_total = metrics.ws_frame_bytes_total.load(.monotonic),
        .errors_sent_total = metrics.errors_sent_total.load(.monotonic),
        .rate_limit_rejections_total = metrics.rate_limit_rejections_total.load(.monotonic),
        .write_rejections_total = metrics.write_rejections_total.load(.monotonic),
        .read_rejections_total = metrics.read_rejections_total.load(.monotonic),
        .subscription_rejections_total = metrics.subscription_rejections_total.load(.monotonic),
        .write_pending = ctx.storage_engine.write_worker.pendingOpCount(),
        .read_pending = ctx.storage_engine.read_request_queue.len(),
        .subscriptions_active = ctx.active_subscriptions.load(.monotonic),
        .last_checkpoint_time = ckpt.last_checkpoint_time,
        // Measured per scrape; the worker's cached value freezes while a
        // checkpoint is failing, which is exactly when the WAL grows.
        .wal_size_bytes = ctx.storage_engine.getWalSize() catch ckpt.wal_size_bytes,
        .checkpoint_count = ckpt.checkpoint_count,
        .failed_checkpoint_count = ckpt.failed_checkpoint_count,
        .last_checkpoint_duration_ms = ckpt.last_checkpoint_duration_ms,
    };
}

// ── Authentication ────────────────────────────────────────────────

pub const StatsAuth = enum { not_found, unauthorized, authorized };

fn bearerToken(authorization: ?[]const u8) ?[]const u8 {
    const header = authorization orelse return null;
    const scheme = "Bearer ";
    if (header.len < scheme.len) return null;
    if (!std.ascii.eqlIgnoreCase(header[0..scheme.len], scheme)) return null;
    return header[scheme.len..];
}

/// Constant-time for a given length and independent of the token length:
/// both sides are hashed to a fixed 32-byte digest before comparison.
fn tokenEql(expected: []const u8, provided: []const u8) bool {
    const Sha256 = std.crypto.hash.sha2.Sha256;
    var expected_digest: [32]u8 = undefined;
    var provided_digest: [32]u8 = undefined;
    Sha256.hash(expected, &expected_digest, .{});
    Sha256.hash(provided, &provided_digest, .{});
    return std.crypto.timing_safe.eql([32]u8, expected_digest, provided_digest);
}

pub fn statsAuth(configured: ?[]const u8, authorization: ?[]const u8) StatsAuth {
    const expected = configured orelse return .not_found;
    // An empty token must never authorize a header-less request.
    if (expected.len == 0) return .not_found;
    const provided = bearerToken(authorization) orelse return .unauthorized;
    return if (tokenEql(expected, provided)) .authorized else .unauthorized;
}

/// Writes the 404/401 response and returns false unless the request is authorized.
fn requireStatsAuth(ctx: *HttpContext, res: ?*c.uws_res_t, req: ?*c.uws_req_t) bool {
    const header = uws.requestHeader(req, "authorization");
    switch (statsAuth(ctx.stats_token, header)) {
        .authorized => return true,
        .not_found => {
            const res_nn = res orelse return false;
            const ssl: c_int = if (ctx.ssl) 1 else 0;
            c.uws_res_write_status(ssl, res_nn, "404 Not Found", "404 Not Found".len);
            c.uws_res_write_header(ssl, res_nn, "Cache-Control", "Cache-Control".len, "no-store", "no-store".len);
            c.uws_res_end(ssl, res_nn, "", 0, 0);
        },
        .unauthorized => {
            const res_nn = res orelse return false;
            const ssl: c_int = if (ctx.ssl) 1 else 0;
            c.uws_res_write_status(ssl, res_nn, "401 Unauthorized", "401 Unauthorized".len);
            c.uws_res_write_header(ssl, res_nn, "WWW-Authenticate", "WWW-Authenticate".len, "Bearer", "Bearer".len);
            c.uws_res_write_header(ssl, res_nn, "Cache-Control", "Cache-Control".len, "no-store", "no-store".len);
            c.uws_res_end(ssl, res_nn, "", 0, 0);
        },
    }
    return false;
}

// ── JSON ──────────────────────────────────────────────────────────

pub fn renderStatsJson(buf: []u8, s: StatsSnapshot) ![]const u8 {
    return std.fmt.bufPrint(buf,
        \\{{"uptime_seconds":{d},"connections":{{"active":{d},"total":{d}}},"messages":{{"received_total":{d},"sent_total":{d}}},"sends":{{"drains_total":{d},"groups_total":{d},"frames_total":{d},"frame_bytes_total":{d}}},"errors":{{"sent_total":{d},"rate_limit_rejections_total":{d},"write_rejections_total":{d},"read_rejections_total":{d},"subscription_rejections_total":{d}}},"queues":{{"write_pending":{d},"read_pending":{d}}},"subscriptions":{{"active":{d}}},"storage":{{"last_checkpoint_time":{d},"wal_size_bytes":{d},"checkpoint_count":{d},"failed_checkpoint_count":{d},"last_checkpoint_duration_ms":{d}}}}}
    , .{
        s.uptime_seconds,
        s.connections_active,
        s.connections_total,
        s.messages_received_total,
        s.messages_sent_total,
        s.send_drains_total,
        s.drain_groups_total,
        s.ws_frames_sent_total,
        s.ws_frame_bytes_total,
        s.errors_sent_total,
        s.rate_limit_rejections_total,
        s.write_rejections_total,
        s.read_rejections_total,
        s.subscription_rejections_total,
        s.write_pending,
        s.read_pending,
        s.subscriptions_active,
        s.last_checkpoint_time,
        s.wal_size_bytes,
        s.checkpoint_count,
        s.failed_checkpoint_count,
        s.last_checkpoint_duration_ms,
    });
}

/// GET /stats — server diagnostics as JSON. Requires the configured bearer token.
pub fn handleStats(res: ?*c.uws_res_t, req: ?*c.uws_req_t, user_data: ?*anyopaque) callconv(.c) void {
    const res_nn = res orelse return;
    const ctx: *HttpContext = @ptrCast(@alignCast(user_data orelse return));
    if (!requireStatsAuth(ctx, res, req)) return;
    const ssl: c_int = if (ctx.ssl) 1 else 0;

    // Fixed-size stack buffer — no allocation.
    var buf: [json_buffer_size]u8 = undefined;
    const body = renderStatsJson(&buf, snapshot(ctx)) catch {
        c.uws_res_write_status(ssl, res_nn, "500 Internal Server Error", "500 Internal Server Error".len);
        c.uws_res_end(ssl, res_nn, "metrics format error", "metrics format error".len, 0);
        return;
    };

    c.uws_res_write_status(ssl, res_nn, "200 OK", "200 OK".len);
    c.uws_res_write_header(ssl, res_nn, "Content-Type", "Content-Type".len, "application/json", "application/json".len);
    c.uws_res_write_header(ssl, res_nn, "Cache-Control", "Cache-Control".len, "no-store", "no-store".len);
    c.uws_res_end(ssl, res_nn, body.ptr, body.len, 0);
}

// ── Prometheus ───────────────────────────────────────────────────

const MetricKind = enum { counter, gauge };

fn writeMetric(w: *std.Io.Writer, name: []const u8, kind: MetricKind, help: []const u8, value: anytype) !void {
    try w.print("# HELP {s} {s}\n# TYPE {s} {s}\n{s} {d}\n", .{
        name, help, name, @tagName(kind), name, value,
    });
}

/// Prometheus text exposition (version 0.0.4): one metric per line, no labels.
pub fn renderPrometheus(w: *std.Io.Writer, s: StatsSnapshot) !void {
    try writeMetric(w, "zyncbase_uptime_seconds", .gauge, "Seconds since the server started.", s.uptime_seconds);
    try writeMetric(w, "zyncbase_connections_active", .gauge, "Currently open WebSocket connections.", s.connections_active);
    try writeMetric(w, "zyncbase_connections_opened_total", .counter, "WebSocket connections accepted since start.", s.connections_total);
    try writeMetric(w, "zyncbase_messages_received_total", .counter, "WebSocket messages processed since start.", s.messages_received_total);
    try writeMetric(w, "zyncbase_messages_sent_total", .counter, "Messages sent since start; a concatenated frame counts each message.", s.messages_sent_total);
    try writeMetric(w, "zyncbase_send_drains_total", .counter, "Send-queue drains that popped at least one entry.", s.send_drains_total);
    try writeMetric(w, "zyncbase_drain_groups_total", .counter, "Per-connection groups attempted during drains.", s.drain_groups_total);
    try writeMetric(w, "zyncbase_ws_frames_sent_total", .counter, "WebSocket frames handed to the transport from drain sends.", s.ws_frames_sent_total);
    try writeMetric(w, "zyncbase_ws_frame_bytes_total", .counter, "Payload bytes of drain-sent WebSocket frames.", s.ws_frame_bytes_total);
    try writeMetric(w, "zyncbase_error_responses_total", .counter, "Error responses sent to clients.", s.errors_sent_total);
    try writeMetric(w, "zyncbase_rate_limit_rejections_total", .counter, "Messages rejected by the rate limiter.", s.rate_limit_rejections_total);
    try writeMetric(w, "zyncbase_write_rejections_total", .counter, "Writes refused because the writer queue was full.", s.write_rejections_total);
    try writeMetric(w, "zyncbase_read_rejections_total", .counter, "Reads refused because the reader queue was full.", s.read_rejections_total);
    try writeMetric(w, "zyncbase_subscription_rejections_total", .counter, "Subscriptions refused by the per-connection or server cap.", s.subscription_rejections_total);
    try writeMetric(w, "zyncbase_write_queue_pending", .gauge, "Pending write operations.", s.write_pending);
    try writeMetric(w, "zyncbase_read_queue_pending", .gauge, "Pending read requests.", s.read_pending);
    try writeMetric(w, "zyncbase_subscriptions_active", .gauge, "Active store subscriptions.", s.subscriptions_active);
    try writeMetric(w, "zyncbase_wal_size_bytes", .gauge, "Current SQLite WAL size.", s.wal_size_bytes);
    try writeMetric(w, "zyncbase_checkpoints_total", .counter, "Successful checkpoints since start.", s.checkpoint_count);
    try writeMetric(w, "zyncbase_checkpoint_failures_total", .counter, "Failed checkpoints since start.", s.failed_checkpoint_count);
    try writeMetric(w, "zyncbase_last_checkpoint_timestamp_seconds", .gauge, "Unix timestamp of the last checkpoint.", s.last_checkpoint_time);
    try writeMetric(w, "zyncbase_last_checkpoint_duration_seconds", .gauge, "Duration of the last checkpoint.", @as(f64, @floatFromInt(s.last_checkpoint_duration_ms)) / 1000.0);
}

/// GET /metrics — Prometheus text exposition. Requires the configured bearer token.
pub fn handleMetrics(res: ?*c.uws_res_t, req: ?*c.uws_req_t, user_data: ?*anyopaque) callconv(.c) void {
    const res_nn = res orelse return;
    const ctx: *HttpContext = @ptrCast(@alignCast(user_data orelse return));
    if (!requireStatsAuth(ctx, res, req)) return;
    const ssl: c_int = if (ctx.ssl) 1 else 0;

    var buf: [prometheus_buffer_size]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    renderPrometheus(&w, snapshot(ctx)) catch {
        c.uws_res_write_status(ssl, res_nn, "500 Internal Server Error", "500 Internal Server Error".len);
        c.uws_res_end(ssl, res_nn, "metrics format error", "metrics format error".len, 0);
        return;
    };
    const body = w.buffered();

    const content_type = "text/plain; version=0.0.4; charset=utf-8";
    c.uws_res_write_status(ssl, res_nn, "200 OK", "200 OK".len);
    c.uws_res_write_header(ssl, res_nn, "Content-Type", "Content-Type".len, content_type, content_type.len);
    c.uws_res_write_header(ssl, res_nn, "Cache-Control", "Cache-Control".len, "no-store", "no-store".len);
    c.uws_res_end(ssl, res_nn, body.ptr, body.len, 0);
}

/// GET /health — liveness probe, unauthenticated.
/// Returns 200 with {"status":"ok"} if the event loop and storage writer are alive,
/// 503 with {"status":"unhealthy"} once the write engine has degraded (no recovery).
pub fn handleHealth(res: ?*c.uws_res_t, _: ?*c.uws_req_t, user_data: ?*anyopaque) callconv(.c) void {
    const res_nn = res orelse return;
    const ctx: *HttpContext = @ptrCast(@alignCast(user_data orelse return));
    const ssl: c_int = if (ctx.ssl) 1 else 0;

    const healthy = ctx.storage_engine.isHealthy();
    const status = if (healthy) "200 OK" else "503 Service Unavailable";
    const body = if (healthy) "{\"status\":\"ok\"}" else "{\"status\":\"unhealthy\"}";
    c.uws_res_write_status(ssl, res_nn, status.ptr, status.len);
    c.uws_res_write_header(ssl, res_nn, "Content-Type", "Content-Type".len, "application/json", "application/json".len);
    c.uws_res_end(ssl, res_nn, body.ptr, body.len, 0);
}
