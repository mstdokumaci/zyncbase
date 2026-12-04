const std = @import("std");

const msgpack = @import("msgpack");

const query_ast = @import("../query/ast.zig");
const schema_helpers = @import("../schema/test_helpers.zig");
const typed_doc_id = @import("../typed/doc_id.zig");
const typed = @import("../typed/types.zig");
const authorization_evaluate = @import("evaluate.zig");
const auth_helpers = @import("test_helpers.zig");
const authorization_types = @import("types.zig");

const testing = std.testing;
const ScalarValue = typed.ScalarValue;
const EvalContext = authorization_evaluate.EvalContext;

// ─── RAM Evaluator Tests ────────────────────────────────────────────────────

test "evaluateCondition boolean true allows" {
    const result = authorization_evaluate.evaluateCondition(.{ .boolean = true }, .{ .allocator = std.testing.allocator });
    try testing.expect(result == .allow);
}

test "evaluateCondition boolean false denies" {
    const result = authorization_evaluate.evaluateCondition(.{ .boolean = false }, .{ .allocator = std.testing.allocator });
    try testing.expect(result == .deny);
}

test "evaluateCondition $doc reference returns needs_doc_predicate" {
    const allocator = std.testing.allocator;
    const cond = authorization_types.Condition{ .comparison = .{
        .lhs = .{ .scope = .doc, .field = try allocator.dupe(u8, "owner_id") },
        .op = .eq,
        .rhs = .{ .literal = .{ .scalar = .{ .text = try allocator.dupe(u8, "test") } } },
    } };
    defer cond.deinit(allocator);

    const result = authorization_evaluate.evaluateCondition(cond, .{ .allocator = allocator });
    try testing.expect(result == .needs_doc_predicate);
}

test "evaluateCondition $session.userId comparison" {
    const allocator = std.testing.allocator;
    const cond = authorization_types.Condition{ .comparison = .{
        .lhs = .{ .scope = .session, .field = try allocator.dupe(u8, "userId") },
        .op = .eq,
        .rhs = .{ .context_var = .{ .scope = .session, .field = try allocator.dupe(u8, "userId") } },
    } };
    defer cond.deinit(allocator);

    const test_id = try typed_doc_id.generateUuidV7(std.testing.io);
    const ctx = EvalContext{
        .allocator = allocator,
        .session_user_id = test_id,
    };
    const result = authorization_evaluate.evaluateCondition(cond, ctx);
    try testing.expect(result == .allow);
}

test "evaluateCondition $namespace capture lookup" {
    const allocator = std.testing.allocator;
    const cond = authorization_types.Condition{ .comparison = .{
        .lhs = .{ .scope = .namespace, .field = try allocator.dupe(u8, "tenant_id") },
        .op = .eq,
        .rhs = .{ .literal = .{ .scalar = .{ .text = try allocator.dupe(u8, "acme") } } },
    } };
    defer cond.deinit(allocator);

    var captures = std.StringHashMapUnmanaged([]const u8){};
    defer captures.deinit(allocator);
    try captures.put(allocator, "tenant_id", "acme");

    const ctx = EvalContext{
        .allocator = allocator,
        .namespace_captures = &captures,
    };
    const result = authorization_evaluate.evaluateCondition(cond, ctx);
    try testing.expect(result == .allow);
}

test "evaluateCondition logical_and short-circuits on deny" {
    const allocator = std.testing.allocator;
    const conds = try allocator.alloc(authorization_types.Condition, 2);
    conds[0] = .{ .boolean = true };
    conds[1] = .{ .boolean = false };

    const cond = authorization_types.Condition{ .logical_and = conds };
    defer cond.deinit(allocator);

    const result = authorization_evaluate.evaluateCondition(cond, .{ .allocator = allocator });
    try testing.expect(result == .deny);
}

test "evaluateCondition logical_or short-circuits on allow" {
    const allocator = std.testing.allocator;
    const conds = try allocator.alloc(authorization_types.Condition, 2);
    conds[0] = .{ .boolean = false };
    conds[1] = .{ .boolean = true };

    const cond = authorization_types.Condition{ .logical_or = conds };
    defer cond.deinit(allocator);

    const result = authorization_evaluate.evaluateCondition(cond, .{ .allocator = allocator });
    try testing.expect(result == .allow);
}

test "evaluateCondition in works with array" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const arena_allocator = arena.allocator();

    const arr = try arena_allocator.alloc(ScalarValue, 2);
    arr[0] = .{ .text = try arena_allocator.dupe(u8, "acme") };
    arr[1] = .{ .text = try arena_allocator.dupe(u8, "globex") };

    const cond = authorization_types.Condition{ .comparison = .{
        .lhs = .{ .scope = .namespace, .field = try arena_allocator.dupe(u8, "tenant_id") },
        .op = .in,
        .rhs = .{ .literal = .{ .array = arr } },
    } };
    // No defer deinit — all memory is arena-owned

    var captures = std.StringHashMapUnmanaged([]const u8){};
    defer captures.deinit(allocator);
    try captures.put(allocator, "tenant_id", "acme");

    const ctx = EvalContext{
        .allocator = arena_allocator,
        .namespace_captures = &captures,
    };
    const result = authorization_evaluate.evaluateCondition(cond, ctx);
    try testing.expect(result == .allow);
}

// ─── Namespace Rule Lookup Tests ────────────────────────────────────────────

test "authorizeNamespace enforces storeFilter" {
    const allocator = std.testing.allocator;
    const json =
        \\{"namespaces":[{"pattern":"tenant:{tenant_id}","storeFilter":{"$namespace.tenant_id":{"eq":"acme"}},"presenceRead":true,"presenceWrite":true}],"store":[]}
    ;
    var config = try auth_helpers.initTestConfig(allocator, json);
    defer config.deinit();

    const user_id = try typed_doc_id.generateUuidV7(std.testing.io);
    try authorization_evaluate.authorizeNamespace(allocator, &config, "tenant:acme", user_id, "external-1", null, false);
    try testing.expectError(error.NamespaceUnauthorized, authorization_evaluate.authorizeNamespace(allocator, &config, "tenant:globex", user_id, "external-1", null, false));
    try testing.expectError(error.NamespaceUnauthorized, authorization_evaluate.authorizeNamespace(allocator, &config, "public", user_id, "external-1", null, false));
}

test "authorizeNamespace enforces presenceRead" {
    const allocator = std.testing.allocator;
    const json =
        \\{"namespaces":[{"pattern":"room:{room_id}","storeFilter":true,"presenceRead":true,"presenceWrite":true}],"store":[]}
    ;
    var config = try auth_helpers.initTestConfig(allocator, json);
    defer config.deinit();

    const user_id = try typed_doc_id.generateUuidV7(std.testing.io);
    try authorization_evaluate.authorizeNamespace(allocator, &config, "room:lobby", user_id, "external-1", null, true);
    try testing.expectError(error.NamespaceUnauthorized, authorization_evaluate.authorizeNamespace(allocator, &config, "unknown:xyz", user_id, "external-1", null, true));
}

test "authorizeNamespace denies when presenceRead is false" {
    const allocator = std.testing.allocator;
    const json =
        \\{"namespaces":[{"pattern":"private:{id}","storeFilter":true,"presenceRead":false,"presenceWrite":true}],"store":[]}
    ;
    var config = try auth_helpers.initTestConfig(allocator, json);
    defer config.deinit();

    const user_id = try typed_doc_id.generateUuidV7(std.testing.io);
    try testing.expectError(error.NamespaceUnauthorized, authorization_evaluate.authorizeNamespace(allocator, &config, "private:secret", user_id, "external-1", null, true));
}

test "authorizeNamespace resolves $session.isService and $session.isAnonymous from the subject" {
    const allocator = std.testing.allocator;
    const json =
        \\{"namespaces":[
        \\  {"pattern":"internal:{id}","storeFilter":{"$session.isService":{"eq":true}},"presenceRead":true,"presenceWrite":true},
        \\  {"pattern":"members:{id}","storeFilter":{"$session.isAnonymous":{"eq":false}},"presenceRead":true,"presenceWrite":true}
        \\],"store":[]}
    ;
    var config = try auth_helpers.initTestConfig(allocator, json);
    defer config.deinit();
    const user_id = try typed_doc_id.generateUuidV7(std.testing.io);
    const service = "service:compactor";
    const anonymous = "anon:0123456789abcdef0123456789abcdef";
    const member = "auth0|abc123";

    try authorization_evaluate.authorizeNamespace(allocator, &config, "internal:1", user_id, service, null, false);
    try testing.expectError(error.NamespaceUnauthorized, authorization_evaluate.authorizeNamespace(allocator, &config, "internal:1", user_id, member, null, false));
    try testing.expectError(error.NamespaceUnauthorized, authorization_evaluate.authorizeNamespace(allocator, &config, "internal:1", user_id, anonymous, null, false));

    try authorization_evaluate.authorizeNamespace(allocator, &config, "members:1", user_id, member, null, false);
    try authorization_evaluate.authorizeNamespace(allocator, &config, "members:1", user_id, service, null, false);
    try testing.expectError(error.NamespaceUnauthorized, authorization_evaluate.authorizeNamespace(allocator, &config, "members:1", user_id, anonymous, null, false));
}

test "ResolvedAuthValue intoOwned moves owned value and makes deinit no-op" {
    const allocator = std.testing.allocator;

    const text = try allocator.dupe(u8, "private");
    const original_ptr = text.ptr;
    var resolved: authorization_evaluate.ResolvedAuthValue = .{ .owned = .{ .scalar = .{ .text = text } } };

    var owned_value = try resolved.intoOwned(allocator);
    defer owned_value.deinit(allocator);

    try testing.expect(owned_value == .scalar);
    try testing.expect(owned_value.scalar == .text);
    try testing.expect(owned_value.scalar.text.ptr == original_ptr);
    try testing.expectEqual(std.meta.activeTag(authorization_evaluate.ResolvedAuthValue{ .borrowed = .nil }), std.meta.activeTag(resolved));

    resolved.deinit(allocator);
}

// ─── Create Auth Tests (evaluateConditionWithDoc) ───────────────────────────

test "evaluateConditionWithDoc allows $doc.owner_id == $session.userId when owner matches" {
    const allocator = std.testing.allocator;
    const json =
        \\{"namespaces":[],"store":[{"collection":"test","read":true,"write":{"$doc.owner_id":{"eq":"$session.userId"}}}]}
    ;
    var config = try auth_helpers.initTestConfig(allocator, json);
    defer config.deinit();

    const test_id = try typed_doc_id.generateUuidV7(std.testing.io);
    const ctx = EvalContext{
        .allocator = allocator,
        .session_user_id = test_id,
        .owner_doc_id = test_id,
    };

    const result = authorization_evaluate.evaluateConditionWithDoc(config.store_rules[0].write, ctx);
    try testing.expect(result);
}

test "evaluateConditionWithDoc denies $doc.owner_id == $session.userId when owner differs" {
    const allocator = std.testing.allocator;
    const json =
        \\{"namespaces":[],"store":[{"collection":"test","read":true,"write":{"$doc.owner_id":{"eq":"$session.userId"}}}]}
    ;
    var config = try auth_helpers.initTestConfig(allocator, json);
    defer config.deinit();

    const session_id = try typed_doc_id.generateUuidV7(std.testing.io);
    const other_id = try typed_doc_id.generateUuidV7(std.testing.io);
    const ctx = EvalContext{
        .allocator = allocator,
        .session_user_id = session_id,
        .owner_doc_id = other_id,
    };

    const result = authorization_evaluate.evaluateConditionWithDoc(config.store_rules[0].write, ctx);
    try testing.expect(!result);
}

test "evaluateConditionWithDoc denies when $doc field is absent from candidate" {
    const allocator = std.testing.allocator;

    var table = schema_helpers.makeSingleRuntimeTable(allocator, "test", &[_]schema_helpers.TestFieldDef{
        .{ .name = "status", .field_type = .text },
    });
    defer table.deinit(allocator);

    const status_field = try allocator.dupe(u8, "status");
    const condition = authorization_types.Condition{ .comparison = .{
        .lhs = .{ .scope = .doc, .field = status_field },
        .op = .eq,
        .rhs = .{ .literal = .{ .scalar = .{ .text = try allocator.dupe(u8, "draft") } } },
    } };
    defer condition.deinit(allocator);

    var payload = msgpack.Payload{ .arr = try allocator.alloc(msgpack.Payload, 0) };
    defer payload.free(allocator);

    const ctx = EvalContext{
        .allocator = allocator,
        .session_user_id = try typed_doc_id.generateUuidV7(std.testing.io),
        .doc_id = try typed_doc_id.generateUuidV7(std.testing.io),
        .owner_doc_id = try typed_doc_id.generateUuidV7(std.testing.io),
        .value_payload = &payload,
        .value_table = &table,
    };

    const result = authorization_evaluate.evaluateConditionWithDoc(condition, ctx);
    try testing.expect(!result);
}

test "evaluateConditionWithDoc applies empty membership lists to an absent field" {
    const allocator = std.testing.allocator;

    var table = schema_helpers.makeSingleRuntimeTable(allocator, "test", &[_]schema_helpers.TestFieldDef{
        .{ .name = "status", .field_type = .text },
    });
    defer table.deinit(allocator);

    var payload = msgpack.Payload{ .arr = try allocator.alloc(msgpack.Payload, 0) };
    defer payload.free(allocator);

    const ctx = EvalContext{
        .allocator = allocator,
        .session_user_id = try typed_doc_id.generateUuidV7(std.testing.io),
        .doc_id = try typed_doc_id.generateUuidV7(std.testing.io),
        .owner_doc_id = try typed_doc_id.generateUuidV7(std.testing.io),
        .value_payload = &payload,
        .value_table = &table,
    };

    const not_in_cond = authorization_types.Condition{ .comparison = .{
        .lhs = .{ .scope = .doc, .field = try allocator.dupe(u8, "status") },
        .op = .notIn,
        .rhs = .{ .literal = .{ .array = try allocator.alloc(ScalarValue, 0) } },
    } };
    defer not_in_cond.deinit(allocator);
    const not_in_allowed = authorization_evaluate.evaluateConditionWithDoc(not_in_cond, ctx);
    try testing.expect(not_in_allowed);

    const in_cond = authorization_types.Condition{ .comparison = .{
        .lhs = .{ .scope = .doc, .field = try allocator.dupe(u8, "status") },
        .op = .in,
        .rhs = .{ .literal = .{ .array = try allocator.alloc(ScalarValue, 0) } },
    } };
    defer in_cond.deinit(allocator);
    const in_allowed = authorization_evaluate.evaluateConditionWithDoc(in_cond, ctx);
    try testing.expect(!in_allowed);

    const empty: typed.Value = .{ .array = try allocator.alloc(ScalarValue, 0) };
    defer empty.deinit(allocator);
    try testing.expectEqual(query_ast.Operator.notIn.compare(.nil, empty), not_in_allowed);
    try testing.expectEqual(query_ast.Operator.in.compare(.nil, empty), in_allowed);
}

test "evaluateConditionWithDoc allows $doc.status == draft when status is draft" {
    const allocator = std.testing.allocator;

    var table = schema_helpers.makeSingleRuntimeTable(allocator, "test", &[_]schema_helpers.TestFieldDef{
        .{ .name = "status", .field_type = .text },
    });
    defer table.deinit(allocator);

    const status_field = try allocator.dupe(u8, "status");
    const condition = authorization_types.Condition{ .comparison = .{
        .lhs = .{ .scope = .doc, .field = status_field },
        .op = .eq,
        .rhs = .{ .literal = .{ .scalar = .{ .text = try allocator.dupe(u8, "draft") } } },
    } };
    defer condition.deinit(allocator);

    const status_idx = table.fieldIndex("status").?; // zwanzig-disable-line: optional-unwrap
    var items = try allocator.alloc(msgpack.Payload, 2);
    items[0] = msgpack.Payload.uintToPayload(status_idx);
    items[1] = try msgpack.Payload.strToPayload("draft", allocator);
    var payload = msgpack.Payload{ .arr = items };
    defer payload.free(allocator);

    const ctx = EvalContext{
        .allocator = allocator,
        .session_user_id = try typed_doc_id.generateUuidV7(std.testing.io),
        .doc_id = try typed_doc_id.generateUuidV7(std.testing.io),
        .owner_doc_id = try typed_doc_id.generateUuidV7(std.testing.io),
        .value_payload = &payload,
        .value_table = &table,
    };

    const result = authorization_evaluate.evaluateConditionWithDoc(condition, ctx);
    try testing.expect(result);
}

test "evaluateConditionWithDoc denies $doc.status == draft when status is published" {
    const allocator = std.testing.allocator;

    var table = schema_helpers.makeSingleRuntimeTable(allocator, "test", &[_]schema_helpers.TestFieldDef{
        .{ .name = "status", .field_type = .text },
    });
    defer table.deinit(allocator);

    const status_field = try allocator.dupe(u8, "status");
    const condition = authorization_types.Condition{ .comparison = .{
        .lhs = .{ .scope = .doc, .field = status_field },
        .op = .eq,
        .rhs = .{ .literal = .{ .scalar = .{ .text = try allocator.dupe(u8, "draft") } } },
    } };
    defer condition.deinit(allocator);

    const status_idx = table.fieldIndex("status").?; // zwanzig-disable-line: optional-unwrap
    var items = try allocator.alloc(msgpack.Payload, 2);
    items[0] = msgpack.Payload.uintToPayload(status_idx);
    items[1] = try msgpack.Payload.strToPayload("published", allocator);
    var payload = msgpack.Payload{ .arr = items };
    defer payload.free(allocator);

    const ctx = EvalContext{
        .allocator = allocator,
        .session_user_id = try typed_doc_id.generateUuidV7(std.testing.io),
        .doc_id = try typed_doc_id.generateUuidV7(std.testing.io),
        .owner_doc_id = try typed_doc_id.generateUuidV7(std.testing.io),
        .value_payload = &payload,
        .value_table = &table,
    };

    const result = authorization_evaluate.evaluateConditionWithDoc(condition, ctx);
    try testing.expect(!result);
}

test "duplicate field index in value pair-array resolves to last-wins" {
    const allocator = std.testing.allocator;

    var table = schema_helpers.makeSingleRuntimeTable(allocator, "test", &[_]schema_helpers.TestFieldDef{
        .{ .name = "status", .field_type = .text },
    });
    defer table.deinit(allocator);

    const status_idx = table.fieldIndex("status").?; // zwanzig-disable-line: optional-unwrap

    // Build a flat sparse field array with a duplicate field index:
    // [idx, "first", idx, "second"]
    var items = try allocator.alloc(msgpack.Payload, 4);
    items[0] = msgpack.Payload.uintToPayload(status_idx);
    items[1] = try msgpack.Payload.strToPayload("first", allocator);
    items[2] = msgpack.Payload.uintToPayload(status_idx);
    items[3] = try msgpack.Payload.strToPayload("second", allocator);
    var payload = msgpack.Payload{ .arr = items };
    defer payload.free(allocator);

    // Condition: $value.status == "second" (should pass with last-wins)
    const status_field = try allocator.dupe(u8, "status");
    const condition = authorization_types.Condition{ .comparison = .{
        .lhs = .{ .scope = .value, .field = status_field },
        .op = .eq,
        .rhs = .{ .literal = .{ .scalar = .{ .text = try allocator.dupe(u8, "second") } } },
    } };
    defer condition.deinit(allocator);

    const ctx = EvalContext{
        .allocator = allocator,
        .session_user_id = try typed_doc_id.generateUuidV7(std.testing.io),
        .doc_id = try typed_doc_id.generateUuidV7(std.testing.io),
        .owner_doc_id = try typed_doc_id.generateUuidV7(std.testing.io),
        .value_payload = &payload,
        .value_table = &table,
    };

    const result = authorization_evaluate.evaluateConditionWithDoc(condition, ctx);
    try testing.expect(result);
}

// ─── New operator tests ───────────────────────────────────────────────────────

test "evaluateCondition: isNull allows when session field is absent" {
    const allocator = std.testing.allocator;

    const condition = authorization_types.Condition{ .comparison = .{
        .lhs = .{ .scope = .session, .field = "userId" },
        .op = .isNull,
        .rhs = null,
    } };

    const ctx = EvalContext{ .allocator = allocator, .session_user_id = null };
    try testing.expectEqual(.allow, authorization_evaluate.evaluateCondition(condition, ctx));
}

test "evaluateCondition: isNull denies when session field is present" {
    const allocator = std.testing.allocator;

    const test_id = try typed_doc_id.generateUuidV7(std.testing.io);
    const condition = authorization_types.Condition{ .comparison = .{
        .lhs = .{ .scope = .session, .field = "userId" },
        .op = .isNull,
        .rhs = null,
    } };

    const ctx = EvalContext{ .allocator = allocator, .session_user_id = test_id };
    try testing.expectEqual(.deny, authorization_evaluate.evaluateCondition(condition, ctx));
}

test "evaluateCondition: isNotNull allows when session field is present" {
    const allocator = std.testing.allocator;

    const test_id = try typed_doc_id.generateUuidV7(std.testing.io);
    const condition = authorization_types.Condition{ .comparison = .{
        .lhs = .{ .scope = .session, .field = "userId" },
        .op = .isNotNull,
        .rhs = null,
    } };

    const ctx = EvalContext{ .allocator = allocator, .session_user_id = test_id };
    try testing.expectEqual(.allow, authorization_evaluate.evaluateCondition(condition, ctx));
}

test "evaluateCondition applies empty membership lists to a missing session claim" {
    const allocator = std.testing.allocator;
    const ctx = EvalContext{ .allocator = allocator };

    const not_in_cond = authorization_types.Condition{ .comparison = .{
        .lhs = .{ .scope = .session, .field = try allocator.dupe(u8, "role") },
        .op = .notIn,
        .rhs = .{ .literal = .{ .array = try allocator.alloc(ScalarValue, 0) } },
    } };
    defer not_in_cond.deinit(allocator);
    const not_in_result = authorization_evaluate.evaluateCondition(not_in_cond, ctx);
    try testing.expectEqual(.allow, not_in_result);

    const in_cond = authorization_types.Condition{ .comparison = .{
        .lhs = .{ .scope = .session, .field = try allocator.dupe(u8, "role") },
        .op = .in,
        .rhs = .{ .literal = .{ .array = try allocator.alloc(ScalarValue, 0) } },
    } };
    defer in_cond.deinit(allocator);
    const in_result = authorization_evaluate.evaluateCondition(in_cond, ctx);
    try testing.expectEqual(.deny, in_result);

    const empty: typed.Value = .{ .array = try allocator.alloc(ScalarValue, 0) };
    defer empty.deinit(allocator);
    try testing.expectEqual(query_ast.Operator.notIn.compare(.nil, empty), not_in_result == .allow);
    try testing.expectEqual(query_ast.Operator.in.compare(.nil, empty), in_result == .allow);
}
