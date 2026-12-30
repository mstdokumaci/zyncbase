const std = @import("std");

const subjects = @import("../authentication/subject.zig");
const msgpack = @import("../msgpack_utils.zig");
const schema_types = @import("../schema/types.zig");
const typed_codec = @import("../typed/codec.zig");
const typed_doc_id = @import("../typed/doc_id.zig");
const typed = @import("../typed/types.zig");
const pattern_mod = @import("pattern.zig");
const types = @import("types.zig");

const Allocator = std.mem.Allocator;
const Value = typed.Value;

pub const EvalContext = struct {
    allocator: Allocator,
    session_user_id: ?typed_doc_id.DocId = null,
    session_external_id: ?[]const u8 = null,
    session_claims: ?*const std.StringHashMapUnmanaged(typed.Value) = null,
    namespace_segments: ?[]const types.PatternSegment = null,
    namespace: ?[]const u8 = null,
    path_table: ?[]const u8 = null,
    value_payload: ?*const msgpack.Payload = null,
    value_table: ?*const schema_types.Table = null,
    presence_fields: ?[]const schema_types.PresenceField = null,
    action_fields: ?[]const schema_types.ActionField = null,
    doc_id: ?typed_doc_id.DocId = null,
    owner_doc_id: ?typed_doc_id.DocId = null,
};

pub const EvalResult = enum {
    allow,
    deny,
    needs_doc_predicate,
};

/// A resolved authorization operand plus its lifetime.
///
/// `borrowed` is a non-owning view into auth config, session, namespace, or path
/// state. `owned` is allocated while resolving authorization input, currently
/// for `$value.*` fields decoded from the incoming MessagePack payload.
///
/// Owned values must be deinitialized, or moved out with `intoOwned`, using the
/// same allocator that created them.
pub const ResolvedAuthValue = union(enum) {
    borrowed: Value,
    owned: Value,

    /// Returns a non-owning view. The caller must not deinitialize it.
    pub fn valueView(self: ResolvedAuthValue) Value {
        return switch (self) {
            .borrowed => |value| value,
            .owned => |value| value,
        };
    }

    /// Returns an owned value by cloning borrowed input or moving owned input.
    pub fn intoOwned(self: *ResolvedAuthValue, allocator: Allocator) !Value {
        return switch (self.*) {
            .borrowed => |value| try value.clone(allocator),
            .owned => |value| blk: {
                self.* = .{ .borrowed = .nil };
                break :blk value;
            },
        };
    }

    pub fn deinit(self: *ResolvedAuthValue, allocator: Allocator) void {
        switch (self.*) {
            .owned => |value| value.deinit(allocator),
            .borrowed => {},
        }
        self.* = .{ .borrowed = .nil };
    }
};

/// Evaluate a condition in RAM.
/// Returns .allow / .deny for fully resolvable conditions.
/// Returns .needs_doc_predicate if the condition references $doc variables.
pub fn evaluateCondition(condition: types.Condition, ctx: EvalContext) EvalResult {
    return evaluateConditionInternal(condition, ctx, false);
}

/// Strict evaluation: $doc references cause .deny (for commands where $doc is forbidden).
pub fn evaluateConditionStrict(condition: types.Condition, ctx: EvalContext) bool {
    return evaluateConditionInternal(condition, ctx, true) == .allow;
}

/// Evaluate a condition with $doc references resolved against a candidate document.
/// The candidate is composed from doc_id, owner_doc_id (injected), and incoming value_payload fields.
/// Returns true if the condition passes, false if it fails. An absent field resolves
/// as NULL, so Operator.compare's empty in/notIn rule still applies.
/// Zero-allocation: resolves $doc.field by looking up the incoming payload directly.
pub fn evaluateConditionWithDoc(condition: types.Condition, ctx: EvalContext) bool {
    return evaluateConditionWithDocInternal(condition, ctx);
}

fn evaluateConditionWithDocInternal(condition: types.Condition, ctx: EvalContext) bool {
    switch (condition) {
        .boolean => |b| return b,
        .logical_and => |conds| {
            for (conds) |cond| {
                if (!evaluateConditionWithDocInternal(cond, ctx)) return false;
            }
            return true;
        },
        .logical_or => |conds| {
            for (conds) |cond| {
                if (evaluateConditionWithDocInternal(cond, ctx)) return true;
            }
            return false;
        },
        .comparison => |comp| return evaluateComparisonWithDoc(comp, ctx),
    }
}

fn evaluateComparisonWithDoc(comp: types.Comparison, ctx: EvalContext) bool {
    var lhs = resolveDocOperand(comp.lhs, ctx);
    defer if (lhs) |*l| l.deinit(ctx.allocator);
    // An unresolved operand is NULL; Operator.compare still lets `notIn: []` through.
    const lhs_value: Value = if (lhs) |*l| l.valueView() else .nil;

    if (comp.op.isNullary()) return comp.op.compareNullary(lhs_value);

    const rhs_operand = comp.rhs orelse return false;
    var rhs = resolveOperand(rhs_operand, ctx) orelse return false;
    defer rhs.deinit(ctx.allocator);

    return comp.op.compare(lhs_value, rhs.valueView());
}

fn resolveDocOperand(var_ctx: types.ContextVar, ctx: EvalContext) ?ResolvedAuthValue {
    if (var_ctx.scope != .doc) {
        return resolveContextVar(var_ctx, ctx);
    }

    if (std.mem.eql(u8, var_ctx.field, "id")) {
        return if (ctx.doc_id) |id| .{ .borrowed = .{ .scalar = .{ .doc_id = id } } } else null;
    }
    if (std.mem.eql(u8, var_ctx.field, "owner_id")) {
        return if (ctx.owner_doc_id) |id| .{ .borrowed = .{ .scalar = .{ .doc_id = id } } } else null;
    }

    const table = ctx.value_table orelse return null;
    const field_index = table.fieldIndex(var_ctx.field) orelse return null;
    const field_meta = table.fields[field_index];

    if (field_meta.kind == .system) return null;

    return resolveIncomingValueField(var_ctx.field, ctx);
}

pub fn authorizeNamespace(
    allocator: Allocator,
    config: *const types.AuthConfig,
    namespace: []const u8,
    session_user_id: typed_doc_id.DocId,
    session_external_id: []const u8,
    session_claims: ?*const std.StringHashMapUnmanaged(typed.Value),
    is_presence: bool,
) !void {
    const match = pattern_mod.matchNamespaceRule(config, namespace) orelse return error.NamespaceUnauthorized;

    const ctx: EvalContext = .{
        .allocator = allocator,
        .session_user_id = session_user_id,
        .session_external_id = session_external_id,
        .session_claims = session_claims,
        .namespace_segments = match.segments,
        .namespace = namespace,
    };
    const filter = if (is_presence) match.presence_read else match.store_filter;
    if (!evaluateConditionStrict(filter, ctx)) return error.NamespaceUnauthorized;
}

fn evaluateConditionInternal(condition: types.Condition, ctx: EvalContext, strict: bool) EvalResult {
    switch (condition) {
        .boolean => |b| return if (b) .allow else .deny,
        .logical_and => |conds| return evaluateLogical(conds, .deny, .allow, ctx, strict),
        .logical_or => |conds| return evaluateLogical(conds, .allow, .deny, ctx, strict),
        .comparison => |comp| return evaluateComparison(comp, ctx, strict),
    }
}

fn evaluateLogical(
    conds: []const types.Condition,
    short_circuit: EvalResult,
    default_verdict: EvalResult,
    ctx: EvalContext,
    strict: bool,
) EvalResult {
    var has_injection = false;
    for (conds) |cond| {
        const result = evaluateConditionInternal(cond, ctx, strict);
        if (result == short_circuit) return short_circuit;
        if (result == .needs_doc_predicate) has_injection = true;
    }
    return if (has_injection and !strict) .needs_doc_predicate else default_verdict;
}

fn evaluateComparison(comp: types.Comparison, ctx: EvalContext, strict: bool) EvalResult {
    if (comp.lhs.scope == .doc) {
        return if (strict) .deny else .needs_doc_predicate;
    }

    var lhs = resolveContextVar(comp.lhs, ctx);
    defer if (lhs) |*l| l.deinit(ctx.allocator);
    // An unresolved operand is NULL; Operator.compare still lets `notIn: []` through.
    const lhs_value: Value = if (lhs) |*l| l.valueView() else .nil;

    if (comp.op.isNullary()) return if (comp.op.compareNullary(lhs_value)) .allow else .deny;

    const rhs_operand = comp.rhs orelse return .deny;
    var rhs = resolveOperand(rhs_operand, ctx) orelse return .deny;
    defer rhs.deinit(ctx.allocator);

    return if (comp.op.compare(lhs_value, rhs.valueView())) .allow else .deny;
}

fn resolveContextVar(var_ctx: types.ContextVar, ctx: EvalContext) ?ResolvedAuthValue {
    return switch (var_ctx.scope) {
        .session => resolveSessionVar(var_ctx, ctx),
        .namespace => blk: {
            const segments = ctx.namespace_segments orelse break :blk null;
            const namespace = ctx.namespace orelse break :blk null;
            const val = pattern_mod.findCaptureValue(segments, namespace, var_ctx.field) orelse break :blk null;
            break :blk .{ .borrowed = .{ .scalar = .{ .text = val } } };
        },
        .path => if (std.mem.eql(u8, var_ctx.field, "table"))
            if (ctx.path_table) |t| .{ .borrowed = .{ .scalar = .{ .text = t } } } else null
        else
            null,
        .value => resolveIncomingValueField(var_ctx.field, ctx),
        .doc => null,
    };
}

fn resolveSessionVar(var_ctx: types.ContextVar, ctx: EvalContext) ?ResolvedAuthValue {
    if (session_field_map.get(var_ctx.field)) |sf| switch (sf) {
        .userId => return if (ctx.session_user_id) |id|
            .{ .borrowed = .{ .scalar = .{ .doc_id = id } } }
        else
            null,
        .externalId => return if (ctx.session_external_id) |id|
            .{ .borrowed = .{ .scalar = .{ .text = id } } }
        else
            null,
        // The ticket exchange only admits these namespaces from their own
        // source; see authentication/subject.zig.
        .isService => return if (ctx.session_external_id) |id|
            .{ .borrowed = .{ .scalar = .{ .boolean = subjects.isService(id) } } }
        else
            null,
        .isAnonymous => return if (ctx.session_external_id) |id|
            .{ .borrowed = .{ .scalar = .{ .boolean = subjects.isAnonymous(id) } } }
        else
            null,
    };
    if (ctx.session_claims) |claims| {
        if (claims.get(var_ctx.field)) |value| {
            return .{ .borrowed = value };
        }
    }
    return null;
}

pub fn resolveOperand(value: types.Operand, ctx: EvalContext) ?ResolvedAuthValue {
    return switch (value) {
        .literal => |v| .{ .borrowed = v },
        .context_var => |cv| resolveContextVar(cv, ctx),
    };
}

fn resolveIncomingValueField(field: []const u8, ctx: EvalContext) ?ResolvedAuthValue {
    const payload = ctx.value_payload orelse return null;

    if (payload.* != .arr) return null;
    const sparse = payload.arr;

    if (ctx.presence_fields) |fields| {
        const field_index = for (fields, 0..) |f, idx| {
            if (std.mem.eql(u8, f.name, field)) break idx;
        } else return null;
        const field_type = fields[field_index].declared_type;

        // Wire protocol: duplicate field index in one sparse field array → last-wins.
        const raw_value = findLastValue(sparse, field_index) orelse return .{ .borrowed = .nil };
        const value = typed_codec.fromPayload(ctx.allocator, field_type, null, raw_value) catch return null; // zwanzig-disable-line: swallowed-error
        return .{ .owned = value };
    }

    if (ctx.action_fields) |fields| {
        const field_index = for (fields, 0..) |f, idx| {
            if (std.mem.eql(u8, f.name, field)) break idx;
        } else return null;
        const field_meta = fields[field_index];

        // Wire protocol: duplicate field index in one sparse field array → last-wins.
        const raw_value = findLastValue(sparse, field_index) orelse return .{ .borrowed = .nil };
        const value = typed_codec.fromPayload(ctx.allocator, field_meta.declared_type, field_meta.items_type, raw_value) catch return null; // zwanzig-disable-line: swallowed-error
        return .{ .owned = value };
    }

    const table = ctx.value_table orelse return null;

    const field_index = table.fieldIndex(field) orelse return null;
    const field_meta = table.fields[field_index];

    // Wire protocol: duplicate field index in one sparse field array → last-wins.
    const raw_value = findLastValue(sparse, field_index) orelse return .{ .borrowed = .nil };
    const value = typed_codec.fromPayload(ctx.allocator, field_meta.storage_type, field_meta.items_type, raw_value) catch return null; // zwanzig-disable-line: swallowed-error
    return .{ .owned = value };
}

/// Scan a sparse field array in reverse and return the value whose field index
/// matches.  Returns null if no match is found.  The flat layout is
/// `[field_index, value, field_index, value, ...]`.
///
/// Wire protocol rule: when a sparse field array contains duplicate field
/// indices, the last occurrence wins.  Reverse scanning satisfies this with
/// O(n) worst-case but early exit on the first match.
fn findLastValue(sparse: []const msgpack.Payload, field_index: usize) ?msgpack.Payload {
    if (sparse.len % 2 != 0) return null;
    var i: usize = sparse.len;
    while (i >= 2) {
        i -= 2;
        const idx = msgpack.extractPayloadUsize(sparse[i]) orelse continue;
        if (idx == field_index) return sparse[i + 1];
    }
    return null;
}

const SessionField = enum { userId, externalId, isService, isAnonymous };
const session_field_map = std.StaticStringMap(SessionField).initComptime(.{
    .{ "userId", .userId },
    .{ "externalId", .externalId },
    .{ "isService", .isService },
    .{ "isAnonymous", .isAnonymous },
});
