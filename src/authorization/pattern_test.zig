const std = @import("std");

const authorization_pattern = @import("pattern.zig");
const auth_helpers = @import("test_helpers.zig");

const testing = std.testing;

test "parsePattern splits literals and captures" {
    const allocator = std.testing.allocator;
    const segments = try authorization_pattern.parsePattern(allocator, "tenant:{tenant_id}");
    defer {
        for (segments) |seg| seg.deinit(allocator);
        allocator.free(segments);
    }

    try testing.expect(segments.len == 2);
    try testing.expect(segments[0] == .literal);
    try testing.expect(std.mem.eql(u8, segments[0].literal, "tenant"));
    try testing.expect(segments[1] == .capture);
    try testing.expect(std.mem.eql(u8, segments[1].capture, "tenant_id"));
}

test "matchNamespace matches literals and resolves captures on demand" {
    const allocator = std.testing.allocator;
    const segments = try authorization_pattern.parsePattern(allocator, "tenant:{tenant_id}:user:{user_id}");
    defer {
        for (segments) |seg| seg.deinit(allocator);
        allocator.free(segments);
    }

    const namespace = "tenant:acme:user:123";
    try testing.expect(authorization_pattern.matchesNamespace(segments, namespace));
    try testing.expectEqualStrings("acme", authorization_pattern.findCaptureValue(segments, namespace, "tenant_id").?);
    try testing.expectEqualStrings("123", authorization_pattern.findCaptureValue(segments, namespace, "user_id").?);
    try testing.expect(authorization_pattern.findCaptureValue(segments, namespace, "missing") == null);
}

test "matchNamespace returns false on mismatch" {
    const allocator = std.testing.allocator;
    const segments = try authorization_pattern.parsePattern(allocator, "tenant:{tenant_id}");
    defer {
        for (segments) |seg| seg.deinit(allocator);
        allocator.free(segments);
    }

    try testing.expect(!authorization_pattern.matchesNamespace(segments, "org:acme"));
}

test "matchNamespace wildcard matches one segment" {
    const allocator = std.testing.allocator;
    const segments = try authorization_pattern.parsePattern(allocator, "*");
    defer {
        for (segments) |seg| seg.deinit(allocator);
        allocator.free(segments);
    }

    try testing.expect(authorization_pattern.matchesNamespace(segments, "default"));
    try testing.expect(!authorization_pattern.matchesNamespace(segments, "tenant:acme"));
    try testing.expect(!authorization_pattern.matchesNamespace(segments, ""));

    const room_segments = try authorization_pattern.parsePattern(allocator, "room:*");
    defer {
        for (room_segments) |seg| seg.deinit(allocator);
        allocator.free(room_segments);
    }
    try testing.expect(!authorization_pattern.matchesNamespace(room_segments, "room:"));
}

test "findCaptureValue keeps last-wins semantics for duplicate names" {
    const allocator = std.testing.allocator;
    const segments = try authorization_pattern.parsePattern(allocator, "{x}:{x}");
    defer {
        for (segments) |seg| seg.deinit(allocator);
        allocator.free(segments);
    }

    try testing.expectEqualStrings("b", authorization_pattern.findCaptureValue(segments, "a:b", "x").?);
}

test "namespaceRuleFor finds first matching rule and resolves its captures" {
    const allocator = std.testing.allocator;
    const json =
        \\{"namespaces":[{"pattern":"public","storeFilter":true,"presenceRead":true,"presenceWrite":true},{"pattern":"tenant:{tenant_id}","storeFilter":true,"presenceRead":true,"presenceWrite":true}],"store":[]}
    ;
    var config = try auth_helpers.initTestConfig(allocator, json);
    defer config.deinit();

    const match = authorization_pattern.matchNamespaceRule(&config, "tenant:acme") orelse return error.TestExpectedValue;
    try testing.expect(std.mem.eql(u8, match.pattern, "tenant:{tenant_id}"));
    try testing.expectEqualStrings("acme", authorization_pattern.findCaptureValue(match.segments, "tenant:acme", "tenant_id").?);
}

test "namespaceRuleFor returns null when no match" {
    const allocator = std.testing.allocator;
    var config = try auth_helpers.implicitTestConfig(allocator);
    defer config.deinit();

    const match = authorization_pattern.matchNamespaceRule(&config, "unknown:something");
    try testing.expect(match == null);
}
