const std = @import("std");

const origin_policy = @import("origin_policy.zig");

const testing = std.testing;
const OriginPolicy = origin_policy.OriginPolicy;

test "OriginPolicy: a missing Origin is allowed" {
    const strict: OriginPolicy = .{ .allowed = &.{}, .allow_localhost = false };
    try testing.expect(strict.allows(null));
}

test "OriginPolicy: listed origins match exactly, ignoring case" {
    const policy: OriginPolicy = .{ .allowed = &.{ "https://app.example.com", "http://example.com:8080" }, .allow_localhost = false };
    try testing.expect(policy.allows("https://app.example.com"));
    try testing.expect(policy.allows("HTTPS://App.Example.com"));
    try testing.expect(policy.allows("http://example.com:8080"));

    for ([_][]const u8{
        "https://evil.example.com",
        "http://app.example.com", // scheme differs
        "https://app.example.com:443", // explicit port differs
        "https://app.example.com.evil.test",
        "http://example.com", // port differs
        "null",
        "",
    }) |origin| {
        try testing.expect(!policy.allows(origin));
    }
}

test "OriginPolicy: localhost on any port and scheme only when enabled" {
    const local: OriginPolicy = .{ .allowed = &.{}, .allow_localhost = true };
    for ([_][]const u8{
        "http://localhost",
        "http://localhost:5173",
        "https://LOCALHOST:8443",
        "http://127.0.0.1:3000",
        "http://[::1]:8080",
        "https://[::1]",
    }) |origin| {
        try testing.expect(local.allows(origin));
    }
    for ([_][]const u8{
        "http://localhost.evil.test",
        "http://127.0.0.1.evil.test",
        "http://evil-localhost",
        "ws://localhost:8080",
        "http://localhost:notaport",
        "http://localhost:123456",
        "http://[::2]:8080",
    }) |origin| {
        try testing.expect(!local.allows(origin));
    }

    const remote: OriginPolicy = .{ .allowed = &.{}, .allow_localhost = false };
    try testing.expect(!remote.allows("http://localhost:5173"));
}

test "OriginPolicy: over-long origins are rejected" {
    const long = "https://" ++ &@as([(origin_policy.max_origin_len - "https://".len + 1):0]u8, @splat('a'));
    const policy: OriginPolicy = .{ .allowed = &.{long}, .allow_localhost = true };
    try testing.expect(!policy.allows(long));
}

test "isValidOrigin: accepts scheme, host and port only" {
    for ([_][]const u8{
        "https://app.example.com",
        "http://example.com:8080",
        "http://localhost:5173",
        "http://[::1]:8080",
        "HTTPS://Example.com",
    }) |origin| {
        try testing.expect(origin_policy.isValidOrigin(origin));
    }
    for ([_][]const u8{
        "",
        "example.com",
        "ftp://example.com",
        "https://",
        "https://example.com/",
        "https://example.com/app",
        "https://*.example.com",
        "*",
        "https://user@example.com",
        "https://example.com?x=1",
        "https://example.com:",
        "https://example.com:99999999",
        "https://example.com:65536",
        "https://exa mple.com",
        "https://a:b.example.com",
        "https://[]",
        "https://[gg]",
    }) |origin| {
        try testing.expect(!origin_policy.isValidOrigin(origin));
    }
}
