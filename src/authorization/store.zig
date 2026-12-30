const std = @import("std");

const msgpack = @import("msgpack");

const query_ast = @import("../query/ast.zig");
const schema_types = @import("../schema/types.zig");
const typed_doc_id = @import("../typed/doc_id.zig");
const typed = @import("../typed/types.zig");
const doc_predicate_mod = @import("doc_predicate.zig");
const evaluate_mod = @import("evaluate.zig");
const pattern_mod = @import("pattern.zig");
const types = @import("types.zig");

const Allocator = std.mem.Allocator;

pub const StoreReadInput = struct {
    config: *const types.AuthConfig,
    table: *const schema_types.Table,
    session_user_id: typed_doc_id.DocId,
    session_external_id: ?[]const u8 = null,
    session_claims: ?*const std.StringHashMapUnmanaged(typed.Value) = null,
    /// Connection namespace (the fallback match key). Must be the same string
    /// the binding's captures borrow from. Ignored while `namespace_binding`
    /// is populated; used by the legacy match when it is null/unpopulated.
    namespace: []const u8,
    /// Pre-bound connection namespace match; null/unpopulated runs the legacy
    /// match-and-build path for manually constructed contexts.
    namespace_binding: ?*const types.NamespaceBinding = null,
};

pub const StoreWriteInput = struct {
    config: *const types.AuthConfig,
    table: *const schema_types.Table,
    session_user_id: typed_doc_id.DocId,
    session_external_id: ?[]const u8 = null,
    session_claims: ?*const std.StringHashMapUnmanaged(typed.Value) = null,
    /// See `StoreReadInput.namespace`.
    namespace: []const u8,
    /// See `StoreReadInput.namespace_binding`.
    namespace_binding: ?*const types.NamespaceBinding = null,
    doc_id: typed_doc_id.DocId,
    value: ?*const msgpack.Payload = null,
    is_create: bool,
};

pub fn authorizeStoreRead(
    allocator: Allocator,
    input: StoreReadInput,
) !?query_ast.FilterPredicate {
    var ns = try pattern_mod.resolveNamespace(allocator, input.config, input.namespace, input.namespace_binding);
    defer ns.deinit(allocator);

    const store_rule = input.config.storeRuleFor(input.table.name) orelse return error.AccessDenied;

    const ctx: evaluate_mod.EvalContext = .{
        .allocator = allocator,
        .session_user_id = input.session_user_id,
        .session_external_id = input.session_external_id,
        .session_claims = input.session_claims,
        .namespace_captures = ns.captures,
        .path_table = input.table.name,
    };

    return try doc_predicate_mod.buildDocPredicate(store_rule.read, ctx, input.table);
}

pub fn authorizeStoreWrite(
    allocator: Allocator,
    input: StoreWriteInput,
) !?query_ast.FilterPredicate {
    var ns = try pattern_mod.resolveNamespace(allocator, input.config, input.namespace, input.namespace_binding);
    defer ns.deinit(allocator);

    const store_rule = input.config.storeRuleFor(input.table.name) orelse return error.AccessDenied;

    const ctx: evaluate_mod.EvalContext = .{
        .allocator = allocator,
        .session_user_id = input.session_user_id,
        .session_external_id = input.session_external_id,
        .session_claims = input.session_claims,
        .namespace_captures = ns.captures,
        .path_table = input.table.name,
        .value_payload = input.value,
        .value_table = input.table,
        .doc_id = input.doc_id,
        .owner_doc_id = input.session_user_id,
    };

    return try doc_predicate_mod.authorizeWriteCondition(store_rule.write, ctx, input.table, input.is_create);
}
