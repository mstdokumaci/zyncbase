const std = @import("std");

const types = @import("types.zig");

const Allocator = std.mem.Allocator;
const PatternSegment = types.PatternSegment;

/// Parse a pattern string into PatternSegments.
/// "tenant:{tenant_id}" -> [literal("tenant"), capture("tenant_id")]
pub fn parsePattern(allocator: Allocator, pattern: []const u8) ![]PatternSegment {
    var segments = std.ArrayList(PatternSegment).empty;
    errdefer {
        for (segments.items) |seg| seg.deinit(allocator);
        segments.deinit(allocator);
    }

    var iter = std.mem.splitScalar(u8, pattern, ':');
    while (iter.next()) |segment| {
        if (segment.len == 0) return error.InvalidPattern;
        if (segment[0] == '{' and segment[segment.len - 1] == '}') {
            const name = try allocator.dupe(u8, segment[1 .. segment.len - 1]);
            errdefer allocator.free(name);
            try segments.append(allocator, .{ .capture = name });
        } else {
            const literal = try allocator.dupe(u8, segment);
            errdefer allocator.free(literal);
            try segments.append(allocator, .{ .literal = literal });
        }
    }

    return segments.toOwnedSlice(allocator);
}

const CaptureSink = struct {
    allocator: Allocator,
    captures: *std.StringHashMapUnmanaged([]const u8),

    fn put(self: CaptureSink, name: []const u8, part: []const u8) !void {
        try self.captures.put(self.allocator, name, part);
    }
};

/// One segment loop shared by capture-producing and match-only callers.
/// Literal `"*"` matches any single segment.
fn matchNamespaceSegments(
    segments: []const PatternSegment,
    namespace: []const u8,
    sink: ?CaptureSink,
) !bool {
    var iter = std.mem.splitScalar(u8, namespace, ':');
    for (segments) |seg| {
        const part = iter.next() orelse return false;

        switch (seg) {
            .literal => |lit| if (!std.mem.eql(u8, lit, "*") and !std.mem.eql(u8, lit, part)) {
                return false;
            },
            .capture => |name| {
                if (part.len == 0) return false;
                if (sink) |s| try s.put(name, part);
            },
        }
    }
    return iter.next() == null;
}

/// True when the namespace matches the pattern segments. No captures are allocated.
pub fn matchesNamespace(segments: []const PatternSegment, namespace: []const u8) bool {
    return matchNamespaceSegments(segments, namespace, null) catch @panic("match-only namespace matching cannot allocate");
}

/// Match concrete namespace against segments (returns null if no match, PatternMatch on success).
/// E.g., "tenant:acme" vs [literal("tenant"), capture("tenant_id")] -> captures{"tenant_id": "acme"}.
/// Lifetime: borrows keys from `segments` (AuthConfig-owned) and values from `namespace` (do not use after either is freed).
/// Call `PatternMatch.deinit(allocator)` to release the internal hash map storage.
pub fn matchNamespace(
    allocator: Allocator,
    segments: []const PatternSegment,
    namespace: []const u8,
) !?types.PatternMatch {
    var captures = std.StringHashMapUnmanaged([]const u8){};
    const matched = matchNamespaceSegments(segments, namespace, .{
        .allocator = allocator,
        .captures = &captures,
    }) catch |err| {
        captures.deinit(allocator);
        return err;
    };
    if (!matched) {
        captures.deinit(allocator);
        return null;
    }
    return types.PatternMatch{ .captures = captures };
}

/// Find the first NamespaceRule whose pattern matches the given namespace string.
/// Caller must call deinit() on the returned match to free captures.
pub fn matchNamespaceRule(
    allocator: Allocator,
    config: *const types.AuthConfig,
    namespace: []const u8,
) !?types.AuthConfig.NamespaceRuleMatch {
    for (config.namespace_rules) |*rule| {
        if (try matchNamespace(allocator, rule.segments, namespace)) |match| {
            return .{ .rule = rule, .captures = match };
        }
    }
    return null;
}
