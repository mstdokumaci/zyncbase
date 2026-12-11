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

test "canonicalizeScheme accepts HTTP/HTTPS case-insensitively and rejects others" {
    var lower_http = try std.Uri.parse("http://127.0.0.1:3000/health");
    try std.testing.expect(!try http_client.canonicalizeScheme(&lower_http));
    try std.testing.expectEqualStrings("http", lower_http.scheme);

    var upper_http = try std.Uri.parse("HTTP://127.0.0.1:3000/health");
    try std.testing.expect(!try http_client.canonicalizeScheme(&upper_http));
    try std.testing.expectEqualStrings("http", upper_http.scheme);

    var mixed_https = try std.Uri.parse("HtTpS://example.com/jwks.json");
    try std.testing.expect(try http_client.canonicalizeScheme(&mixed_https));
    try std.testing.expectEqualStrings("https", mixed_https.scheme);

    var upper_ws = try std.Uri.parse("WS://127.0.0.1:3000/health");
    try std.testing.expectError(error.UnsupportedScheme, http_client.canonicalizeScheme(&upper_ws));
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
        "WS://127.0.0.1:3000/health",
        .{ .timeout_ms = 500 },
    ));
}
