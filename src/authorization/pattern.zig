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

/// Number of `{capture}` segments in a parsed pattern. The capture slice for a
/// rule is sized exactly to this so matching itself never allocates.
pub fn captureCount(segments: []const PatternSegment) usize {
    var n: usize = 0;
    for (segments) |seg| {
        if (seg == .capture) n += 1;
    }
    return n;
}

/// One segment loop shared by capture-producing and match-only callers.
/// Literal `"*"` matches any single segment. On a match, captures are written
/// in pattern order into `captures`, which must have `captureCount(segments)`
/// entries. Returns false (without a partial-result guarantee) on mismatch.
fn matchNamespaceSegments(
    segments: []const PatternSegment,
    namespace: []const u8,
    captures: ?[]types.NamespaceCapture,
) bool {
    var capture_index: usize = 0;
    var iter = std.mem.splitScalar(u8, namespace, ':');
    for (segments) |seg| {
        const part = iter.next() orelse return false;
        if (part.len == 0) return false;

        switch (seg) {
            .literal => |lit| if (!std.mem.eql(u8, lit, "*") and !std.mem.eql(u8, lit, part)) {
                return false;
            },
            .capture => |name| {
                if (captures) |out| {
                    out[capture_index] = .{ .name = name, .value = part };
                    capture_index += 1;
                }
            },
        }
    }
    return iter.next() == null;
}

/// True when the namespace matches the pattern segments. No captures are allocated.
pub fn matchesNamespace(segments: []const PatternSegment, namespace: []const u8) bool {
    return matchNamespaceSegments(segments, namespace, null);
}

/// Match concrete namespace against segments (returns null if no match).
/// E.g., "tenant:acme" vs [literal("tenant"), capture("tenant_id")] yields one
/// capture `{ "tenant_id", "acme" }`. Capture names borrow `segments`
/// (AuthConfig-owned) and values borrow `namespace`. Free the returned slice
/// with the same allocator.
pub fn matchNamespace(
    allocator: Allocator,
    segments: []const PatternSegment,
    namespace: []const u8,
) !?[]types.NamespaceCapture {
    // Always allocate (even at zero captures) so callers free the result
    // unconditionally with `allocator.free`.
    const captures = try allocator.alloc(types.NamespaceCapture, captureCount(segments));
    if (!matchNamespaceSegments(segments, namespace, captures)) {
        allocator.free(captures);
        return null;
    }
    return captures;
}

/// Find the first NamespaceRule whose pattern matches the given namespace string.
/// Caller must call deinit() on the returned match to free its capture slice.
pub fn matchNamespaceRule(
    allocator: Allocator,
    config: *const types.AuthConfig,
    namespace: []const u8,
) !?types.AuthConfig.NamespaceRuleMatch {
    for (config.namespace_rules) |*rule| {
        const count = captureCount(rule.segments);
        if (count == 0) {
            // Capture-free rule: match without a result buffer.
            if (matchNamespaceSegments(rule.segments, namespace, null)) {
                return .{ .rule = rule, .captures = &.{} };
            }
            continue;
        }
        const captures = try allocator.alloc(types.NamespaceCapture, count);
        if (matchNamespaceSegments(rule.segments, namespace, captures)) {
            return .{ .rule = rule, .captures = captures };
        }
        allocator.free(captures);
    }
    return null;
}

/// Compute the persistent connection binding for a committed namespace.
/// Allocates the capture slice with `allocator` (the connection allocator);
/// capture values borrow `namespace`, which must stay alive as long as the
/// binding. A namespace matching no rule yields a populated binding with a
/// null rule (authoritative deny), not an error.
pub fn bindNamespace(
    allocator: Allocator,
    config: *const types.AuthConfig,
    namespace: []const u8,
) !types.NamespaceBinding {
    for (config.namespace_rules) |*rule| {
        const count = captureCount(rule.segments);
        if (count == 0) {
            if (matchNamespaceSegments(rule.segments, namespace, null)) {
                return .{ .populated = true, .rule = rule, .captures = &.{} };
            }
            continue;
        }
        const captures = try allocator.alloc(types.NamespaceCapture, count);
        if (matchNamespaceSegments(rule.segments, namespace, captures)) {
            return .{ .populated = true, .rule = rule, .captures = captures };
        }
        allocator.free(captures);
    }
    return .{ .populated = true, .rule = null, .captures = &.{} };
}

/// A namespace rule plus captures resolved for one authorization call. When
/// the connection supplied a populated binding, this is a zero-allocation
/// view of it; otherwise it owns a freshly matched fallback and must be
/// deinitialized.
pub const ResolvedNamespace = struct {
    rule: *const types.NamespaceRule,
    captures: []const types.NamespaceCapture,
    fallback: ?types.AuthConfig.NamespaceRuleMatch = null,

    pub fn deinit(self: *ResolvedNamespace, allocator: Allocator) void {
        if (self.fallback) |*m| m.deinit(allocator);
    }
};

/// Use the pre-bound connection binding when it is populated; otherwise run
/// the legacy match-and-build path. A populated binding with a null rule is an
/// authoritative `NamespaceUnauthorized` and never falls back.
pub fn resolveNamespace(
    allocator: Allocator,
    config: *const types.AuthConfig,
    namespace: []const u8,
    binding: ?*const types.NamespaceBinding,
) !ResolvedNamespace {
    if (binding) |b| {
        if (b.populated) {
            const rule = b.rule orelse return error.NamespaceUnauthorized;
            return .{ .rule = rule, .captures = b.captures };
        }
    }
    const m = (try matchNamespaceRule(allocator, config, namespace)) orelse return error.NamespaceUnauthorized;
    return .{ .rule = m.rule, .captures = m.captures, .fallback = m };
}

/// Last-wins lookup over pattern-ordered captures. Duplicate names resolve to
/// the final occurrence, matching the old hash-map overwrite behavior.
pub fn findCaptureValue(captures: []const types.NamespaceCapture, name: []const u8) ?[]const u8 {
    var i = captures.len;
    while (i > 0) {
        i -= 1;
        if (std.mem.eql(u8, captures[i].name, name)) return captures[i].value;
    }
    return null;
}
