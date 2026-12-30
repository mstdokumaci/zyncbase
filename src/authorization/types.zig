const std = @import("std");

const query_ast = @import("../query/ast.zig");
const typed = @import("../typed/types.zig");

const Allocator = std.mem.Allocator;
const Value = typed.Value;

/// One captured `{name}` segment of a matched namespace pattern.
/// `name` borrows the `AuthConfig` pattern segment; `value` borrows the
/// connection-owned namespace string. Neither is individually freed.
pub const NamespaceCapture = struct {
    name: []const u8,
    value: []const u8,
};

/// Pre-bound result of matching one connection namespace against
/// `AuthConfig.namespace_rules`, computed once per scope and reused by every
/// operation in that scope.
///
/// - `populated == false`: no binding was computed; callers run the legacy
///   match-and-build path (manually constructed tests, uninitialized conns).
/// - `populated == true, rule == null`: the namespace was checked and matched
///   no rule; this is an authoritative `NamespaceUnauthorized`.
/// - `rule != null`: `captures` are filled in pattern order. Duplicate capture
///   names keep every occurrence; name lookups scan from the end (last-wins).
///
/// The `captures` slice is owned by the connection (allocated with its
/// allocator) and released on scope reset/deinit. Capture values borrow the
/// connection-owned namespace and must not outlive it.
pub const NamespaceBinding = struct {
    populated: bool = false,
    rule: ?*const NamespaceRule = null,
    captures: []NamespaceCapture = &.{},

    pub fn deinit(self: *NamespaceBinding, allocator: Allocator) void {
        if (self.captures.len != 0) allocator.free(self.captures);
        self.* = .{};
    }
};

pub const AuthConfig = struct {
    allocator: Allocator,
    namespace_rules: []NamespaceRule,
    store_rules: []StoreRule,
    action_rules: []ActionRule = &.{},

    pub fn deinit(self: *AuthConfig) void {
        for (self.namespace_rules) |*rule| rule.deinit(self.allocator);
        self.allocator.free(self.namespace_rules);
        for (self.store_rules) |*rule| rule.deinit(self.allocator);
        self.allocator.free(self.store_rules);
        for (self.action_rules) |*rule| rule.deinit(self.allocator);
        self.allocator.free(self.action_rules);
    }

    /// Find the StoreRule for a given collection name.
    /// Returns the first exact match, then wildcard, then null.
    pub fn storeRuleFor(self: *const AuthConfig, collection: []const u8) ?*const StoreRule {
        var found: ?*const StoreRule = null;
        for (self.store_rules) |*rule| {
            if (std.mem.eql(u8, rule.collection, collection)) return rule;
            if (rule.is_wildcard) found = rule;
        }
        return found;
    }

    /// Find the ActionRule for a given action name.
    /// Returns the first exact match, then wildcard, then null.
    pub fn actionRuleFor(self: *const AuthConfig, action: []const u8) ?*const ActionRule {
        var found: ?*const ActionRule = null;
        for (self.action_rules) |*rule| {
            if (std.mem.eql(u8, rule.action, action)) return rule;
            if (rule.is_wildcard) found = rule;
        }
        return found;
    }

    pub const NamespaceRuleMatch = struct {
        rule: *const NamespaceRule,
        /// Pattern-ordered captures, allocated with the match allocator.
        captures: []NamespaceCapture,

        pub fn deinit(self: *NamespaceRuleMatch, allocator: Allocator) void {
            if (self.captures.len != 0) allocator.free(self.captures);
        }
    };
};

pub const NamespaceRule = struct {
    pattern: []const u8,
    segments: []PatternSegment,
    store_filter: Condition,
    presence_read: Condition,
    presence_write: Condition,
    presence_shared_write: Condition,

    pub fn deinit(self: *NamespaceRule, allocator: Allocator) void {
        allocator.free(self.pattern);
        for (self.segments) |seg| seg.deinit(allocator);
        allocator.free(self.segments);
        self.store_filter.deinit(allocator);
        self.presence_read.deinit(allocator);
        self.presence_write.deinit(allocator);
        self.presence_shared_write.deinit(allocator);
    }
};

pub const PatternSegment = union(enum) {
    literal: []const u8,
    capture: []const u8,

    pub fn deinit(self: PatternSegment, allocator: Allocator) void {
        switch (self) {
            .literal => |s| allocator.free(s),
            .capture => |s| allocator.free(s),
        }
    }
};

pub const StoreRule = struct {
    collection: []const u8,
    is_wildcard: bool,
    read: Condition,
    write: Condition,

    pub fn deinit(self: *StoreRule, allocator: Allocator) void {
        allocator.free(self.collection);
        self.read.deinit(allocator);
        self.write.deinit(allocator);
    }
};

pub const ActionRule = struct {
    action: []const u8,
    is_wildcard: bool,
    invoke: Condition,

    pub fn deinit(self: *ActionRule, allocator: Allocator) void {
        allocator.free(self.action);
        self.invoke.deinit(allocator);
    }
};

pub const Condition = union(enum) {
    boolean: bool,
    logical_and: []Condition,
    logical_or: []Condition,
    comparison: Comparison,

    pub fn deinit(self: Condition, allocator: Allocator) void {
        var mutable = self;
        switch (mutable) {
            .logical_and => |conds| {
                for (conds) |*cond| cond.deinit(allocator);
                allocator.free(conds);
            },
            .logical_or => |conds| {
                for (conds) |*cond| cond.deinit(allocator);
                allocator.free(conds);
            },
            .comparison => |*comp| comp.deinit(allocator),
            else => {},
        }
    }
};

pub const Comparison = struct {
    lhs: ContextVar,
    op: query_ast.Operator,
    rhs: ?Operand,

    pub fn deinit(self: *Comparison, allocator: Allocator) void {
        self.lhs.deinit(allocator);
        if (self.rhs) |rhs| rhs.deinit(allocator);
    }
};

pub const ContextVar = struct {
    scope: VarScope,
    field: []const u8,

    pub fn deinit(self: ContextVar, allocator: Allocator) void {
        allocator.free(self.field);
    }
};

pub const VarScope = enum {
    session,
    namespace,
    path,
    value,
    doc,
};

pub const Operand = union(enum) {
    literal: Value,
    context_var: ContextVar,

    pub fn deinit(self: Operand, allocator: Allocator) void {
        switch (self) {
            .literal => |v| v.deinit(allocator),
            .context_var => |cv| cv.deinit(allocator),
        }
    }
};
