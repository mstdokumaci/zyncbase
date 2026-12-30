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

/// One segment loop shared by rule matching and match-only callers.
/// Literal `"*"` matches any single segment.
fn matchNamespaceSegments(segments: []const PatternSegment, namespace: []const u8) bool {
    var iter = std.mem.splitScalar(u8, namespace, ':');
    for (segments) |seg| {
        const part = iter.next() orelse return false;
        if (part.len == 0) return false;

        switch (seg) {
            .literal => |lit| if (!std.mem.eql(u8, lit, "*") and !std.mem.eql(u8, lit, part)) {
                return false;
            },
            .capture => {},
        }
    }
    return iter.next() == null;
}

/// True when the namespace matches the pattern segments. No captures are allocated.
pub fn matchesNamespace(segments: []const PatternSegment, namespace: []const u8) bool {
    return matchNamespaceSegments(segments, namespace);
}

/// Find the first NamespaceRule whose pattern matches the given namespace string.
/// The returned pointer borrows AuthConfig, which must outlive the match use.
pub fn matchNamespaceRule(config: *const types.AuthConfig, namespace: []const u8) ?*const types.NamespaceRule {
    for (config.namespace_rules) |*rule| {
        if (matchNamespaceSegments(rule.segments, namespace)) {
            return rule;
        }
    }
    return null;
}

/// Resolve a `$namespace.<name>` reference against a matched pattern without
/// allocating. Values borrow `namespace`; missing captures return null.
/// Duplicate capture names resolve to the final occurrence (last-wins).
pub fn findCaptureValue(
    segments: []const PatternSegment,
    namespace: []const u8,
    name: []const u8,
) ?[]const u8 {
    var found: ?[]const u8 = null;
    var iter = std.mem.splitScalar(u8, namespace, ':');
    for (segments) |seg| {
        const part = iter.next() orelse return null;
        switch (seg) {
            .literal => {},
            .capture => |capture| if (std.mem.eql(u8, capture, name)) {
                found = part;
            },
        }
    }
    return found;
}
