const std = @import("std");

const Allocator = std.mem.Allocator;

pub const Response = struct {
    status: std.http.Status,
    body: []u8,

    pub fn deinit(self: *Response, allocator: Allocator) void {
        if (self.body.len > 0) {
            allocator.free(self.body);
        }
    }
};

pub const GetOptions = struct {
    timeout_ms: u64 = 10_000,
    max_body_bytes: usize = 1024 * 1024,
    follow_redirects: bool = true,
};

pub const ProbeOptions = struct {
    timeout_ms: u64 = 2_000,
    verify_ssl: bool = true,
};

const RequestOptions = struct {
    timeout_ms: u64,
    max_body_bytes: usize,
    follow_redirects: bool,
    verify_ssl: bool,
};

const FetchOutcome = union(enum) {
    ok: Response,
    err: anyerror,
};

const SelectOutcome = union(enum) {
    fetch: FetchOutcome,
    timer: void,
};

/// Performs a verified HTTP/HTTPS GET request bounded by `options.timeout_ms`.
pub fn get(
    io: std.Io,
    allocator: Allocator,
    url: []const u8,
    options: GetOptions,
) !Response {
    return execute(io, allocator, url, .{
        .timeout_ms = options.timeout_ms,
        .max_body_bytes = options.max_body_bytes,
        .follow_redirects = options.follow_redirects,
        .verify_ssl = true,
    });
}

/// Probes an HTTP/HTTPS endpoint for its status code without reading a response
/// body or following redirects. `verify_ssl = false` is intended strictly for
/// local loopback healthchecks.
pub fn probeStatus(
    io: std.Io,
    allocator: Allocator,
    url: []const u8,
    options: ProbeOptions,
) !std.http.Status {
    var response = try execute(io, allocator, url, .{
        .timeout_ms = options.timeout_ms,
        .max_body_bytes = 0,
        .follow_redirects = false,
        .verify_ssl = options.verify_ssl,
    });
    defer response.deinit(allocator);
    return response.status;
}

fn execute(
    io: std.Io,
    allocator: Allocator,
    url: []const u8,
    options: RequestOptions,
) !Response {
    var select_buf: [2]SelectOutcome = undefined;
    var select: std.Io.Select(SelectOutcome) = .init(io, &select_buf);
    defer while (select.cancel()) |rem| switch (rem) {
        .fetch => |outcome| switch (outcome) {
            .ok => |r| {
                var owned = r;
                owned.deinit(allocator);
            },
            .err => {},
        },
        .timer => {},
    };

    try select.concurrent(.fetch, getTask, .{ io, allocator, url, options });
    try select.concurrent(.timer, waitTimeout, .{ io, options.timeout_ms });

    return switch (try select.await()) {
        .fetch => |outcome| switch (outcome) {
            .ok => |r| r,
            .err => |err| err,
        },
        .timer => error.HttpTimeout,
    };
}

fn getTask(
    io: std.Io,
    allocator: Allocator,
    url: []const u8,
    options: RequestOptions,
) FetchOutcome {
    const response = getOnce(io, allocator, url, options) catch |err| return .{ .err = err };
    return .{ .ok = response };
}

/// Completes after `timeout_ms`, or early when the select cancels it because
/// the fetch finished first.
fn waitTimeout(io: std.Io, timeout_ms: u64) void {
    std.Io.sleep(io, .fromMilliseconds(@intCast(timeout_ms)), .awake) catch |err| switch (err) {
        error.Canceled => return,
    };
}

/// Validates and canonicalizes `uri.scheme` to lowercase `"http"` or `"https"`,
/// returning `true` for HTTPS. `std.http.Client` requires lowercase schemes.
pub fn canonicalizeScheme(uri: *std.Uri) !bool {
    if (std.ascii.eqlIgnoreCase(uri.scheme, "http")) {
        uri.scheme = "http";
        return false;
    }
    if (std.ascii.eqlIgnoreCase(uri.scheme, "https")) {
        uri.scheme = "https";
        return true;
    }
    return error.UnsupportedScheme;
}

fn getOnce(
    io: std.Io,
    allocator: Allocator,
    url: []const u8,
    options: RequestOptions,
) !Response {
    var uri = try std.Uri.parse(url);
    const is_https = try canonicalizeScheme(&uri);

    if (is_https and !options.verify_ssl) {
        return getHttpsUnverifiedStatus(io, allocator, uri);
    }

    var client: std.http.Client = .{ .allocator = allocator, .io = io };
    defer client.deinit();

    const redirect_behavior: std.http.Client.Request.RedirectBehavior = if (options.follow_redirects)
        @fromBackingInt(@intCast(3))
    else
        .unhandled;

    var req = try client.request(.GET, uri, .{
        .redirect_behavior = redirect_behavior,
        .keep_alive = false,
    });
    defer req.deinit();

    try req.sendBodiless();

    var redirect_buf: [8 * 1024]u8 = undefined;
    var response = try req.receiveHead(if (options.follow_redirects) &redirect_buf else &.{});

    if (options.max_body_bytes == 0) {
        return .{
            .status = response.head.status,
            .body = &.{},
        };
    }

    const decompress_buffer: []u8 = switch (response.head.content_encoding) {
        .identity => &.{},
        .zstd => try allocator.alloc(u8, std.compress.zstd.default_window_len),
        .deflate, .gzip => try allocator.alloc(u8, std.compress.flate.max_window_len),
        .compress => return error.UnsupportedCompressionMethod,
    };
    defer if (decompress_buffer.len > 0) allocator.free(decompress_buffer);

    var transfer_buf: [64]u8 = undefined;
    // SAFETY: readerDecompressing initializes this before any read.
    var decompress: std.http.Decompress = undefined;
    const reader = response.readerDecompressing(&transfer_buf, &decompress, decompress_buffer);
    const body = reader.allocRemaining(allocator, .limited(options.max_body_bytes)) catch |err| switch (err) {
        error.ReadFailed => return response.bodyErr() orelse error.ReadFailed,
        else => |e| return e,
    };

    return .{
        .status = response.head.status,
        .body = body,
    };
}

/// Probes an unverified local HTTPS endpoint (such as a self-signed loopback
/// healthcheck target) without verifying certificates or sending IP SNI.
fn getHttpsUnverifiedStatus(
    io: std.Io,
    allocator: Allocator,
    uri: std.Uri,
) !Response {
    const host_comp = uri.host orelse return error.MissingHost;
    var host_buf: [std.Io.net.HostName.max_len]u8 = undefined;
    const raw_host = host_comp.toRaw(&host_buf) catch return error.InvalidHost;
    const clean_host = if (raw_host.len >= 2 and raw_host[0] == '[' and raw_host[raw_host.len - 1] == ']')
        raw_host[1 .. raw_host.len - 1]
    else
        raw_host;
    if (clean_host.len == 0) return error.MissingHost;

    const port: u16 = uri.port orelse 443;
    const is_v6 = std.mem.indexOfScalar(u8, clean_host, ':') != null;
    var stream = if (is_v6) blk: {
        const ip_addr = try std.Io.net.IpAddress.parseIp6(clean_host, port);
        break :blk try ip_addr.connect(io, .{ .mode = .stream });
    } else blk: {
        const host_name = try std.Io.net.HostName.init(clean_host);
        break :blk try host_name.connect(io, port, .{ .mode = .stream });
    };
    defer stream.close(io);

    const min_len = std.crypto.tls.Client.min_buffer_len;
    const buf = try allocator.alloc(u8, min_len * 3 + 8192);
    defer allocator.free(buf);

    const socket_read_buf = buf[0..min_len];
    const tls_write_buf = buf[min_len .. min_len * 2];
    const tls_read_buf = buf[min_len * 2 .. min_len * 3 + 4096];
    const plaintext_write_buf = buf[min_len * 3 + 4096 ..];

    var stream_reader = stream.reader(io, socket_read_buf);
    var stream_writer = stream.writer(io, tls_write_buf);

    var entropy: [std.crypto.tls.Client.Options.entropy_len]u8 = undefined;
    io.random(&entropy);

    var tls_client = try std.crypto.tls.Client.init(
        &stream_reader.interface,
        &stream_writer.interface,
        .{
            .host = .no_verification,
            .ca = .no_verification,
            .read_buffer = tls_read_buf,
            .write_buffer = plaintext_write_buf,
            .entropy = &entropy,
            .realtime_now = std.Io.Clock.real.now(io),
            .allow_truncation_attacks = true,
        },
    );

    try tls_client.writer.writeAll("GET ");
    if (uri.path.isEmpty()) {
        try tls_client.writer.writeByte('/');
    } else {
        try tls_client.writer.print("{f}", .{std.fmt.alt(uri.path, .formatEscaped)});
    }
    if (uri.query) |query| {
        try tls_client.writer.print("?{f}", .{std.fmt.alt(query, .formatEscaped)});
    }
    try tls_client.writer.writeAll(" HTTP/1.1\r\nHost: ");
    if (is_v6) {
        if (port == 443) {
            try tls_client.writer.print("[{s}]", .{clean_host});
        } else {
            try tls_client.writer.print("[{s}]:{d}", .{ clean_host, port });
        }
    } else if (port == 443) {
        try tls_client.writer.writeAll(clean_host);
    } else {
        try tls_client.writer.print("{s}:{d}", .{ clean_host, port });
    }
    try tls_client.writer.writeAll("\r\nConnection: close\r\nUser-Agent: zyncbase-healthcheck\r\n\r\n");
    try tls_client.writer.flush();
    try stream_writer.interface.flush();

    const raw_line = try tls_client.reader.takeDelimiterExclusive('\n');
    const status = try parseStatusLine(std.mem.trimEnd(u8, raw_line, "\r"));
    return .{
        .status = status,
        .body = &.{},
    };
}

/// Parses an HTTP/1.x status line (for example `"HTTP/1.1 200 OK"`).
pub fn parseStatusLine(line: []const u8) !std.http.Status {
    if (!std.mem.startsWith(u8, line, "HTTP/1.")) return error.InvalidHttpResponse;
    const space_idx = std.mem.indexOfScalar(u8, line, ' ') orelse return error.InvalidHttpResponse;
    const rest = std.mem.trimStart(u8, line[space_idx..], " ");
    if (rest.len < 3) return error.InvalidHttpResponse;
    const code = std.fmt.parseInt(u16, rest[0..3], 10) catch return error.InvalidHttpResponse;
    if (code < 100 or code > 599) return error.InvalidHttpResponse;
    return @fromBackingInt(@intCast(code));
}
