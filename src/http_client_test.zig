const std = @import("std");

const http_client = @import("http_client.zig");

test "parseStatusLine parses valid HTTP/1.x status lines and rejects malformed ones" {
    try std.testing.expectEqual(std.http.Status.ok, try http_client.parseStatusLine("HTTP/1.1 200 OK"));
    try std.testing.expectEqual(std.http.Status.service_unavailable, try http_client.parseStatusLine("HTTP/1.0 503 Service Unavailable"));
    try std.testing.expectEqual(std.http.Status.not_found, try http_client.parseStatusLine("HTTP/1.1   404"));

    try std.testing.expectError(error.InvalidHttpResponse, http_client.parseStatusLine("HTTP/2 200"));
    try std.testing.expectError(error.InvalidHttpResponse, http_client.parseStatusLine("HTTP/1.1"));
    try std.testing.expectError(error.InvalidHttpResponse, http_client.parseStatusLine("HTTP/1.1 abc OK"));
    try std.testing.expectError(error.InvalidHttpResponse, http_client.parseStatusLine("HTTP/1.1 099 Bad"));
    try std.testing.expectError(error.InvalidHttpResponse, http_client.parseStatusLine("HTTP/1.1 600 Bad"));
}

test "http_client rejects unsupported URI schemes" {
    try std.testing.expectError(error.UnsupportedScheme, http_client.get(
        std.testing.io,
        std.testing.allocator,
        "ws://127.0.0.1:3000/health",
        .{ .timeout_ms = 500 },
    ));
    try std.testing.expectError(error.UnsupportedScheme, http_client.probeStatus(
        std.testing.io,
        std.testing.allocator,
        "ws://127.0.0.1:3000/health",
        .{ .timeout_ms = 500 },
    ));
}
