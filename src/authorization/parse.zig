const std = @import("std");

const diagnostics = @import("../diagnostics.zig");
const json_read = @import("../json/read.zig");
const query_ast = @import("../query/ast.zig");
const schema_types = @import("../schema/types.zig");
const typed = @import("../typed/types.zig");
const doc_predicate = @import("doc_predicate.zig");
const pattern_mod = @import("pattern.zig");
const types = @import("types.zig");

const Allocator = std.mem.Allocator;
const Diagnostics = diagnostics.Diagnostics;
const fail = diagnostics.fail;
const ScalarValue = typed.ScalarValue;
const Value = typed.Value;

/// `authentication.session.claims`: JWT claim name → `$session` variable name.
pub const ClaimsMapping = std.StringHashMapUnmanaged([]const u8);

pub const LoadOptions = struct {
    /// Claims projected into the session. Rules may only use their `$session` names.
    claims: ?*const ClaimsMapping = null,
    diag: ?*Diagnostics = null,
};

/// Parse authorization.json text into an AuthConfig.
pub fn initFromJson(
    allocator: Allocator,
    json_text: []const u8,
    schema: *const schema_types.Schema,
    options: LoadOptions,
) !types.AuthConfig {
    const diag = options.diag;
    var parsed = try json_read.parseValue(allocator, json_text, diag);
    defer parsed.deinit();

    const root = parsed.value;
    if (root != .object) return fail(diag, error.InvalidAuthConfig, "the root must be an object", .{});

    try json_read.rejectUnknownKeys(diag, error.UnknownAuthKey, &.{ "namespaces", "store", "actions" }, root.object);

    const namespaces_val = (json_read.getArray(diag, root.object, "namespaces") catch return error.InvalidAuthConfig) orelse
        return fail(diag, error.MissingNamespaces, "missing \"namespaces\"", .{});

    const store_val = (json_read.getArray(diag, root.object, "store") catch return error.InvalidAuthConfig) orelse
        return fail(diag, error.MissingStore, "missing \"store\"", .{});

    var namespace_rules = std.ArrayListUnmanaged(types.NamespaceRule).empty;
    errdefer {
        for (namespace_rules.items) |*rule| rule.deinit(allocator);
        namespace_rules.deinit(allocator);
    }
    try namespace_rules.ensureTotalCapacityPrecise(allocator, namespaces_val.items.len);

    for (namespaces_val.items) |ns_val| {
        var rule = try parseNamespaceRule(allocator, diag, ns_val);
        errdefer rule.deinit(allocator);
        try namespace_rules.append(allocator, rule);
    }

    var store_rules = std.ArrayListUnmanaged(types.StoreRule).empty;
    errdefer {
        for (store_rules.items) |*rule| rule.deinit(allocator);
        store_rules.deinit(allocator);
    }
    try store_rules.ensureTotalCapacityPrecise(allocator, store_val.items.len);

    var wildcard_index: ?usize = null;
    for (store_val.items) |st_val| {
        var rule = try parseStoreRule(allocator, diag, st_val);
        errdefer rule.deinit(allocator);
        if (rule.is_wildcard) wildcard_index = store_rules.items.len;
        try store_rules.append(allocator, rule);
    }

    const actions_val = (json_read.getArray(diag, root.object, "actions") catch return error.InvalidAuthConfig) orelse null;

    var action_rules = std.ArrayListUnmanaged(types.ActionRule).empty;
    errdefer {
        for (action_rules.items) |*rule| rule.deinit(allocator);
        action_rules.deinit(allocator);
    }
    if (actions_val) |rules| {
        try action_rules.ensureTotalCapacityPrecise(allocator, rules.items.len);
        for (rules.items) |action_val| {
            var rule = try parseActionRule(allocator, diag, action_val);
            errdefer rule.deinit(allocator);
            try action_rules.append(allocator, rule);
        }
    }

    var config = types.AuthConfig{
        .allocator = allocator,
        .namespace_rules = try namespace_rules.toOwnedSlice(allocator),
        .store_rules = try store_rules.toOwnedSlice(allocator),
        .action_rules = try action_rules.toOwnedSlice(allocator),
        .wildcard_store_index = wildcard_index,
    };
    errdefer config.deinit();

    try validateConfig(&config, schema, options);
    return config;
}

/// Checks every rule against the schema and the session claims: targets must
/// exist, and every variable must be available in its rule property and name
/// something that can resolve. An unresolvable variable would otherwise make
/// the rule silently never match.
pub fn validateConfig(config: *const types.AuthConfig, schema: *const schema_types.Schema, options: LoadOptions) !void {
    const diag = options.diag;
    const base = VarContext{
        .property = "",
        .allowed = .initMany(&.{ .session, .namespace }),
        .claims = options.claims,
        .namespace_rules = config.namespace_rules,
    };

    for (config.namespace_rules) |*rule| {
        var ctx = base;
        ctx.own_pattern = rule.segments;
        try checkProperty(diag, rule.store_filter, ctx, "storeFilter", &.{}, .none);
        try checkProperty(diag, rule.presence_read, ctx, "presenceRead", &.{}, .none);
        try checkProperty(diag, rule.presence_write, ctx, "presenceWrite", &.{.value}, .{ .presence = schema.presence_user_fields });
        try checkProperty(diag, rule.presence_shared_write, ctx, "presenceSharedWrite", &.{.value}, .{ .presence = schema.presence_shared_fields });
    }

    for (config.store_rules) |rule| {
        if (rule.is_wildcard) {
            for (schema.tables) |*table| validateStoreRule(diag, rule, table, base) catch |err| {
                diagnostics.note(diag, "while checking wildcard store rule against table \"{s}\"", .{table.name});
                return err;
            };
        } else {
            const table = schema.table(rule.collection) orelse
                return fail(diag, error.UnknownTable, "unknown table \"{s}\"", .{rule.collection});
            try validateStoreRule(diag, rule, table, base);
        }
    }

    for (config.action_rules) |rule| {
        try checkProperty(diag, rule.register, base, "register", &.{}, .none);
        if (rule.is_wildcard) {
            if (schema.actions.len == 0) try checkProperty(diag, rule.invoke, base, "invoke", &.{.value}, .unchecked);
            for (schema.actions) |action| {
                try checkProperty(diag, rule.invoke, base, "invoke", &.{.value}, .{ .action = action.params });
            }
        } else {
            const action = schema.action(rule.action) orelse
                return fail(diag, error.UnknownAction, "unknown action \"{s}\"", .{rule.action});
            try checkProperty(diag, rule.invoke, base, "invoke", &.{.value}, .{ .action = action.params });
        }
    }
}

fn validateStoreRule(diag: ?*Diagnostics, rule: types.StoreRule, table: *const schema_types.Table, base: VarContext) !void {
    var ctx = base;
    ctx.doc_table = table;
    try checkProperty(diag, rule.read, ctx, "read", &.{ .path, .doc }, .none);
    try checkProperty(diag, rule.write, ctx, "write", &.{ .path, .doc, .value }, .{ .table = table });
    try validateDocConditions(diag, rule.read, table, "read");
    try validateDocConditions(diag, rule.write, table, "write");
}

/// Type and shape checks for `$doc` comparisons, which become SQL filters.
fn validateDocConditions(diag: ?*Diagnostics, condition: types.Condition, table: *const schema_types.Table, property: []const u8) !void {
    doc_predicate.validateDocPredicate(condition, table) catch |err| {
        switch (err) {
            error.InvalidValue => diagnostics.note(diag, "a value compared with a \"$doc\" field in \"{s}\" for \"{s}\" does not match the field type", .{ property, table.name }),
            error.UnsupportedOperatorForFieldType => diagnostics.note(diag, "an operator on a \"$doc\" field in \"{s}\" for \"{s}\" does not apply to the field type", .{ property, table.name }),
            error.UnsupportedAuthorizationPredicate => diagnostics.note(diag, "\"$doc\" conditions in \"{s}\" for \"{s}\" combine \"or\" in a way that cannot become a filter", .{ property, table.name }),
            error.InvalidContextVariable => diagnostics.note(diag, "a \"$doc\" field in \"{s}\" for \"{s}\" can only be compared with a literal, $session.userId, $session.externalId, $namespace, $path.table, or $value", .{ property, table.name }),
            else => {},
        }
        return err;
    };
}

const ValueFields = union(enum) {
    /// `$value` is not available in the property.
    none,
    /// `$value` is available, but there is nothing to check names against.
    unchecked,
    table: *const schema_types.Table,
    presence: []const schema_types.PresenceField,
    action: []const schema_types.ActionField,
};

const VarContext = struct {
    property: []const u8,
    allowed: std.EnumSet(types.VarScope),
    claims: ?*const ClaimsMapping,
    namespace_rules: []const types.NamespaceRule,
    /// Namespace rules see only their own captures; store and action rules see
    /// the captures of whichever pattern matched, so any pattern's captures.
    own_pattern: ?[]const types.PatternSegment = null,
    value_fields: ValueFields = .none,
    doc_table: ?*const schema_types.Table = null,
};

const Side = enum { lhs, rhs };

fn checkProperty(
    diag: ?*Diagnostics,
    condition: types.Condition,
    base: VarContext,
    property: []const u8,
    extra: []const types.VarScope,
    value_fields: ValueFields,
) !void {
    var ctx = base;
    ctx.property = property;
    ctx.value_fields = value_fields;
    for (extra) |scope| ctx.allowed.insert(scope);
    try checkCondition(diag, condition, ctx);
}

fn checkCondition(diag: ?*Diagnostics, condition: types.Condition, ctx: VarContext) anyerror!void {
    switch (condition) {
        .boolean => {},
        .logical_and, .logical_or => |conds| for (conds) |cond| try checkCondition(diag, cond, ctx),
        .comparison => |comp| {
            try checkVar(diag, comp.lhs, ctx, .lhs);
            if (comp.rhs) |rhs| switch (rhs) {
                .context_var => |var_ref| try checkVar(diag, var_ref, ctx, .rhs),
                .literal => {},
            };
        },
    }
}

fn checkVar(diag: ?*Diagnostics, var_ref: types.ContextVar, ctx: VarContext, side: Side) !void {
    if (!ctx.allowed.contains(var_ref.scope)) {
        return fail(diag, error.VariableNotAvailable, "\"${s}\" is not available in \"{s}\"", .{ @tagName(var_ref.scope), ctx.property });
    }
    switch (var_ref.scope) {
        .session => if (!isSessionName(var_ref.field, ctx.claims)) {
            return fail(diag, error.UnknownSessionVariable, "unknown session variable \"$session.{s}\"; map the claim in authentication.session.claims", .{var_ref.field});
        },
        .namespace => if (!isCaptureName(var_ref.field, ctx)) {
            return fail(diag, error.UnknownNamespaceCapture, "unknown namespace capture \"$namespace.{s}\"", .{var_ref.field});
        },
        .path => if (!std.mem.eql(u8, var_ref.field, "table")) {
            return fail(diag, error.InvalidContextVariable, "unknown variable \"$path.{s}\"; only \"$path.table\" exists", .{var_ref.field});
        },
        .value => if (!isValueField(var_ref.field, ctx.value_fields)) {
            return fail(diag, error.InvalidFieldName, "unknown field \"$value.{s}\"", .{var_ref.field});
        },
        .doc => {
            if (side == .rhs) {
                return fail(diag, error.InvalidContextVariable, "\"$doc.{s}\" can only appear on the left of a comparison", .{var_ref.field});
            }
            const table = ctx.doc_table orelse unreachable; // `$doc` is only allowed in store rules.
            if (table.fieldIndex(var_ref.field) == null) {
                return fail(diag, error.InvalidFieldName, "unknown field \"$doc.{s}\"", .{var_ref.field});
            }
        },
    }
}

fn isSessionName(name: []const u8, claims: ?*const ClaimsMapping) bool {
    for ([_][]const u8{ "userId", "externalId", "isService", "isAnonymous" }) |builtin| {
        if (std.mem.eql(u8, name, builtin)) return true;
    }
    const mapping = claims orelse return false;
    var it = mapping.valueIterator();
    while (it.next()) |session_name| {
        if (std.mem.eql(u8, session_name.*, name)) return true;
    }
    return false;
}

fn isCaptureName(name: []const u8, ctx: VarContext) bool {
    if (ctx.own_pattern) |segments| return hasCapture(segments, name);
    for (ctx.namespace_rules) |rule| {
        if (hasCapture(rule.segments, name)) return true;
    }
    return false;
}

fn hasCapture(segments: []const types.PatternSegment, name: []const u8) bool {
    for (segments) |segment| switch (segment) {
        .capture => |capture| if (std.mem.eql(u8, capture, name)) return true,
        .literal => {},
    };
    return false;
}

fn isValueField(name: []const u8, fields: ValueFields) bool {
    return switch (fields) {
        .none => false,
        .unchecked => true,
        .table => |table| table.fieldIndex(name) != null,
        .presence => |list| for (list) |field| {
            if (std.mem.eql(u8, field.name, name)) break true;
        } else false,
        .action => |list| for (list) |field| {
            if (std.mem.eql(u8, field.name, name)) break true;
        } else false,
    };
}

fn usesScope(condition: types.Condition, scope: types.VarScope) bool {
    return switch (condition) {
        .boolean => false,
        .logical_and, .logical_or => |conds| for (conds) |cond| {
            if (usesScope(cond, scope)) break true;
        } else false,
        .comparison => |comp| comp.lhs.scope == scope or
            (comp.rhs != null and comp.rhs.? == .context_var and comp.rhs.?.context_var.scope == scope),
    };
}

fn parseNamespaceRule(allocator: Allocator, diag: ?*Diagnostics, value: std.json.Value) !types.NamespaceRule {
    if (value != .object) return fail(diag, error.InvalidNamespaceRule, "namespace rules must be objects", .{});
    const obj = value.object;
    try json_read.rejectUnknownKeys(diag, error.UnknownAuthKey, &.{ "pattern", "storeFilter", "presenceRead", "presenceWrite", "presenceSharedWrite" }, obj);

    const pattern_val = (json_read.getString(diag, obj, "pattern") catch return error.InvalidNamespaceRule) orelse
        return fail(diag, error.InvalidNamespaceRule, "a namespace rule is missing \"pattern\"", .{});
    const pattern = try allocator.dupe(u8, pattern_val);
    errdefer allocator.free(pattern);
    const segments = pattern_mod.parsePattern(allocator, pattern_val) catch |err| {
        if (err == error.InvalidPattern) diagnostics.note(diag, "invalid namespace pattern \"{s}\"; segments must not be empty", .{pattern_val});
        return err;
    };
    errdefer {
        for (segments) |seg| seg.deinit(allocator);
        allocator.free(segments);
    }
    try validateCaptures(diag, pattern_val, segments);

    const store_filter = try parseRequiredCondition(allocator, diag, pattern_val, obj, "storeFilter");
    errdefer store_filter.deinit(allocator);
    const presence_read = try parseRequiredCondition(allocator, diag, pattern_val, obj, "presenceRead");
    errdefer presence_read.deinit(allocator);
    const presence_write = try parseRequiredCondition(allocator, diag, pattern_val, obj, "presenceWrite");
    errdefer presence_write.deinit(allocator);
    // An omitted presenceSharedWrite reuses presenceWrite, but `$value` there
    // names user presence fields, which shared state does not have.
    if (obj.get("presenceSharedWrite") == null and usesScope(presence_write, .value)) {
        return fail(diag, error.InvalidNamespaceRule, "namespace rule \"{s}\": \"presenceWrite\" uses \"$value\", so set \"presenceSharedWrite\" explicitly", .{pattern_val});
    }
    const presence_shared_write_val = obj.get("presenceSharedWrite") orelse obj.get("presenceWrite").?;
    const presence_shared_write = try parseCondition(allocator, diag, presence_shared_write_val);
    errdefer presence_shared_write.deinit(allocator);

    return types.NamespaceRule{
        .pattern = pattern,
        .segments = segments,
        .store_filter = store_filter,
        .presence_read = presence_read,
        .presence_write = presence_write,
        .presence_shared_write = presence_shared_write,
    };
}

fn validateCaptures(diag: ?*Diagnostics, pattern: []const u8, segments: []const types.PatternSegment) !void {
    for (segments, 0..) |segment, i| {
        const name = switch (segment) {
            .capture => |capture| capture,
            .literal => continue,
        };
        if (name.len == 0) {
            return fail(diag, error.InvalidPattern, "invalid namespace pattern \"{s}\"; a capture needs a name", .{pattern});
        }
        if (hasCapture(segments[0..i], name)) {
            return fail(diag, error.InvalidPattern, "invalid namespace pattern \"{s}\"; capture \"{s}\" appears twice", .{ pattern, name });
        }
    }
}

fn parseStoreRule(allocator: Allocator, diag: ?*Diagnostics, value: std.json.Value) !types.StoreRule {
    if (value != .object) return fail(diag, error.InvalidStoreRule, "store rules must be objects", .{});
    const obj = value.object;
    try json_read.rejectUnknownKeys(diag, error.UnknownAuthKey, &.{ "collection", "read", "write" }, obj);

    const collection_val = (json_read.getString(diag, obj, "collection") catch return error.InvalidStoreRule) orelse
        return fail(diag, error.InvalidStoreRule, "a store rule is missing \"collection\"", .{});
    const collection = try allocator.dupe(u8, collection_val);
    errdefer allocator.free(collection);

    const read = try parseCondition(allocator, diag, obj.get("read") orelse
        return fail(diag, error.InvalidStoreRule, "store rule \"{s}\" is missing \"read\"", .{collection_val}));
    errdefer read.deinit(allocator);
    const write = try parseCondition(allocator, diag, obj.get("write") orelse
        return fail(diag, error.InvalidStoreRule, "store rule \"{s}\" is missing \"write\"", .{collection_val}));
    errdefer write.deinit(allocator);

    return types.StoreRule{
        .collection = collection,
        .is_wildcard = std.mem.eql(u8, collection_val, "*"),
        .read = read,
        .write = write,
    };
}

fn parseActionRule(allocator: Allocator, diag: ?*Diagnostics, value: std.json.Value) !types.ActionRule {
    if (value != .object) return fail(diag, error.InvalidActionRule, "action rules must be objects", .{});
    const obj = value.object;
    try json_read.rejectUnknownKeys(diag, error.UnknownAuthKey, &.{ "action", "invoke", "register" }, obj);

    const action_val = (json_read.getString(diag, obj, "action") catch return error.InvalidActionRule) orelse
        return fail(diag, error.InvalidActionRule, "an action rule is missing \"action\"", .{});
    const action = try allocator.dupe(u8, action_val);
    errdefer allocator.free(action);

    const invoke = try parseCondition(allocator, diag, obj.get("invoke") orelse
        return fail(diag, error.InvalidActionRule, "action rule \"{s}\" is missing \"invoke\"", .{action_val}));
    errdefer invoke.deinit(allocator);
    const register = try parseCondition(allocator, diag, obj.get("register") orelse
        return fail(diag, error.InvalidActionRule, "action rule \"{s}\" is missing \"register\"", .{action_val}));
    errdefer register.deinit(allocator);

    return types.ActionRule{
        .action = action,
        .is_wildcard = std.mem.eql(u8, action_val, "*"),
        .invoke = invoke,
        .register = register,
    };
}

fn parseRequiredCondition(allocator: Allocator, diag: ?*Diagnostics, pattern: []const u8, obj: std.json.ObjectMap, key: []const u8) !types.Condition {
    const val = obj.get(key) orelse
        return fail(diag, error.InvalidNamespaceRule, "namespace rule \"{s}\" is missing \"{s}\"", .{ pattern, key });
    return parseCondition(allocator, diag, val);
}

fn parseCondition(allocator: Allocator, diag: ?*Diagnostics, value: std.json.Value) !types.Condition {
    switch (value) {
        .bool => |b| return .{ .boolean = b },
        .object => |obj| {
            inline for (.{ "and", "or" }) |op| {
                if (obj.get(op)) |group_val| {
                    if (obj.count() != 1) {
                        return fail(diag, error.InvalidCondition, "\"" ++ op ++ "\" must be the only key in its object", .{});
                    }
                    const conds = try parseLogicalOpArray(allocator, diag, op, group_val);
                    return if (comptime std.mem.eql(u8, op, "and")) .{ .logical_and = conds } else .{ .logical_or = conds };
                }
            }

            // Must be a single-key comparison
            if (obj.count() != 1) return fail(diag, error.InvalidComparison, "a comparison must have exactly one key", .{});
            var it = obj.iterator();
            const entry = it.next() orelse return error.InvalidComparison;
            const lhs_str = entry.key_ptr.*;
            const rhs_val = entry.value_ptr.*;
            if (lhs_str.len == 0 or lhs_str[0] != '$') {
                return fail(diag, error.InvalidContextVariable, "\"{s}\" is not a variable; comparisons start with \"$\"", .{lhs_str});
            }

            return try parseComparison(allocator, diag, lhs_str, rhs_val);
        },
        else => return fail(diag, error.InvalidCondition, "a condition must be true, false, or an object", .{}),
    }
}

// anyerror breaks mutual recursion with parseCondition
fn parseLogicalOpArray(allocator: Allocator, diag: ?*Diagnostics, comptime op: []const u8, val: std.json.Value) anyerror![]types.Condition {
    if (val != .array) return fail(diag, error.InvalidCondition, "\"" ++ op ++ "\" must be an array", .{});
    const arr = val.array.items;
    if (arr.len == 0) return fail(diag, error.InvalidCondition, "empty \"" ++ op ++ "\" group; use true or false instead", .{});
    const conds = try allocator.alloc(types.Condition, arr.len);
    var initialized: usize = 0;
    errdefer {
        for (conds[0..initialized]) |*cond| cond.deinit(allocator);
        allocator.free(conds);
    }
    for (arr, 0..) |item, i| {
        conds[i] = try parseCondition(allocator, diag, item);
        initialized += 1;
    }
    return conds;
}

fn parseComparison(allocator: Allocator, diag: ?*Diagnostics, lhs_str: []const u8, rhs_val: std.json.Value) !types.Condition {
    const lhs = try parseContextVar(allocator, diag, lhs_str);
    errdefer lhs.deinit(allocator);

    // Nullary operators: { "$doc.field": "isNull" }
    // The RHS value is the operator name as a plain string — no operand.
    if (rhs_val == .string) {
        const op = try parseNullaryOp(diag, rhs_val.string);
        return .{ .comparison = .{ .lhs = lhs, .op = op, .rhs = null } };
    }

    // Binary operators: { "$doc.field": { "eq": value } }
    if (rhs_val != .object or rhs_val.object.count() != 1) {
        return fail(diag, error.InvalidComparison, "comparison on \"{s}\" needs exactly one operator, like {{\"eq\": value}}", .{lhs_str});
    }

    var it = rhs_val.object.iterator();
    const op_entry = it.next() orelse return error.InvalidComparison;
    const op_str = op_entry.key_ptr.*;
    const op = try parseBinaryOp(diag, op_str);

    const rhs = parseOperand(allocator, diag, op_entry.value_ptr.*) catch |err| {
        if (err == error.InvalidValue) diagnostics.note(diag, "invalid value in comparison on \"{s}\"", .{lhs_str});
        return err;
    };
    errdefer rhs.deinit(allocator);

    return .{ .comparison = .{ .lhs = lhs, .op = op, .rhs = rhs } };
}

fn parseContextVar(allocator: Allocator, diag: ?*Diagnostics, raw: []const u8) !types.ContextVar {
    if (raw.len < 2 or raw[0] != '$') return fail(diag, error.InvalidContextVariable, "invalid variable \"{s}\"", .{raw});
    const rest = raw[1..];
    const dot = std.mem.indexOfScalar(u8, rest, '.');
    const scope_str = if (dot) |d| rest[0..d] else rest;
    const scope = std.meta.stringToEnum(types.VarScope, scope_str) orelse
        return fail(diag, error.InvalidContextVariable, "invalid variable \"{s}\"; use $session, $namespace, $path, $value, or $doc", .{raw});
    if (scope == .doc and dot == null) {
        return fail(diag, error.InvalidContextVariable, "invalid variable \"{s}\"; name a field, like \"$doc.owner_id\"", .{raw});
    }
    const field = if (dot) |d| try allocator.dupe(u8, rest[d + 1 ..]) else try allocator.dupe(u8, "");
    return .{ .scope = scope, .field = field };
}

fn parseNullaryOp(diag: ?*Diagnostics, op_str: []const u8) !query_ast.Operator {
    const map = std.StaticStringMap(query_ast.Operator).initComptime(.{
        .{ "isNull", .isNull },
        .{ "isNotNull", .isNotNull },
    });
    return map.get(op_str) orelse unknownOperator(diag, op_str);
}

fn parseBinaryOp(diag: ?*Diagnostics, op_str: []const u8) !query_ast.Operator {
    const map = std.StaticStringMap(query_ast.Operator).initComptime(.{
        .{ "eq", .eq },
        .{ "ne", .ne },
        .{ "gt", .gt },
        .{ "gte", .gte },
        .{ "lt", .lt },
        .{ "lte", .lte },
        .{ "in", .in },
        .{ "notIn", .notIn },
        .{ "contains", .contains },
        .{ "startsWith", .startsWith },
        .{ "endsWith", .endsWith },
    });
    return map.get(op_str) orelse unknownOperator(diag, op_str);
}

fn unknownOperator(diag: ?*Diagnostics, op_str: []const u8) error{InvalidComparisonOperator} {
    return fail(diag, error.InvalidComparisonOperator, "unknown operator \"{s}\"", .{op_str});
}

fn parseOperand(allocator: Allocator, diag: ?*Diagnostics, value: std.json.Value) !types.Operand {
    switch (value) {
        .string => |s| {
            if (s.len > 0 and s[0] == '$') {
                const ctx_var = try parseContextVar(allocator, diag, s);
                return .{ .context_var = ctx_var };
            }
            return .{ .literal = .{ .scalar = .{ .text = try allocator.dupe(u8, s) } } };
        },
        .integer => |i| return .{ .literal = .{ .scalar = .{ .integer = i } } },
        .float => |f| return .{ .literal = .{ .scalar = .{ .real = f } } },
        .bool => |b| return .{ .literal = .{ .scalar = .{ .boolean = b } } },
        .array => |arr| return parseArrayLiteral(allocator, arr.items),
        else => return error.InvalidValue,
    }
}

fn parseArrayLiteral(allocator: Allocator, values: []const std.json.Value) !types.Operand {
    const items = try allocator.alloc(ScalarValue, values.len);
    var initialized: usize = 0;
    var items_owned = true;
    errdefer if (items_owned) {
        for (items[0..initialized]) |item| item.deinit(allocator);
        allocator.free(items);
    };

    if (values.len > 0) {
        const expected_tag = std.meta.activeTag(values[0]);
        for (values, 0..) |item, i| {
            if (std.meta.activeTag(item) != expected_tag) return error.InvalidValue;
            items[i] = try parseScalarArrayItem(allocator, item);
            initialized += 1;
        }
    }

    items_owned = false;
    var result = Value{ .array = items };
    errdefer result.deinit(allocator);
    try result.sortedSet(allocator);
    return .{ .literal = result };
}

fn parseScalarArrayItem(allocator: Allocator, value: std.json.Value) !ScalarValue {
    return switch (value) {
        .string => |s| .{ .text = try allocator.dupe(u8, s) },
        .integer => |i| .{ .integer = i },
        .float => |f| .{ .real = f },
        .bool => |b| .{ .boolean = b },
        else => error.InvalidValue,
    };
}
