const std = @import("std");

const msgpack = @import("msgpack");

const query_ast = @import("../query/ast.zig");
const schema_helpers = @import("../schema/test_helpers.zig");
const schema_types = @import("../schema/types.zig");
const filter_sql = @import("../storage_engine/filter_sql.zig");
const typed_doc_id = @import("../typed/doc_id.zig");
const auth_parse = @import("parse.zig");
const auth_pattern = @import("pattern.zig");
const auth_presence = @import("presence.zig");
const auth_store = @import("store.zig");
const auth_helpers = @import("test_helpers.zig");
const auth_types = @import("types.zig");

const Allocator = std.mem.Allocator;
const testing = std.testing;
const FilterPredicate = query_ast.FilterPredicate;

const test_json =
    \\{"namespaces":[
    \\  {"pattern":"tenant:{tenant}","storeFilter":true,"presenceRead":true,"presenceWrite":true},
    \\  {"pattern":"tenant:{tenant}:region:{region}","storeFilter":true,"presenceRead":true,"presenceWrite":true}
    \\],"store":[]}
;

test "namespace captures: ordered fill, last-wins, and rule parity" {
    const allocator = std.heap.smp_allocator;

    // Ordered capture fill in pattern order.
    const segs = try auth_pattern.parsePattern(allocator, "tenant:{tenant}:region:{region}");
    defer {
        for (segs) |s| s.deinit(allocator);
        allocator.free(segs);
    }
    const caps = (try auth_pattern.matchNamespace(allocator, segs, "tenant:acme:region:eu")) orelse
        return error.TestExpectedValue;
    defer allocator.free(caps);
    try testing.expectEqual(@as(usize, 2), caps.len);
    try testing.expectEqualStrings("tenant", caps[0].name);
    try testing.expectEqualStrings("acme", caps[0].value);
    try testing.expectEqualStrings("region", caps[1].name);
    try testing.expectEqualStrings("eu", caps[1].value);

    // Duplicate capture names keep every occurrence; lookup resolves last-wins.
    const dup_segs = try auth_pattern.parsePattern(allocator, "{x}:{x}");
    defer {
        for (dup_segs) |s| s.deinit(allocator);
        allocator.free(dup_segs);
    }
    const dup = (try auth_pattern.matchNamespace(allocator, dup_segs, "a:b")) orelse
        return error.TestExpectedValue;
    defer allocator.free(dup);
    try testing.expectEqual(@as(usize, 2), dup.len);
    try testing.expectEqualStrings("b", auth_pattern.findCaptureValue(dup, "x").?);
    try testing.expect(auth_pattern.findCaptureValue(dup, "missing") == null);

    // bindNamespace and matchNamespaceRule select the same rule and captures.
    var schema = try schema_helpers.createTestSchema(allocator, &.{});
    defer schema.deinit();
    var config = try auth_parse.initFromJson(allocator, test_json, &schema, .{});
    defer config.deinit();

    for ([_][]const u8{ "tenant:acme", "tenant:acme:region:eu", "tenant:globex:region:us", "public" }) |ns| {
        var legacy = try auth_pattern.matchNamespaceRule(allocator, &config, ns);
        defer if (legacy) |*m| m.deinit(allocator);
        var bound = try auth_pattern.bindNamespace(allocator, &config, ns);
        defer bound.deinit(allocator);

        if (legacy == null) {
            try testing.expect(bound.populated);
            try testing.expect(bound.rule == null);
            try testing.expectEqual(@as(usize, 0), bound.captures.len);
        } else {
            const m = legacy.?;
            try testing.expect(bound.rule == m.rule);
            try testing.expectEqual(m.captures.len, bound.captures.len);
            for (m.captures, bound.captures) |old_c, new_c| {
                try testing.expectEqualStrings(old_c.name, new_c.name);
                try testing.expectEqualStrings(old_c.value, new_c.value);
            }
        }
    }
}

test "resolveNamespace: populated binding is authoritative and skips the namespace arg" {
    const allocator = std.heap.smp_allocator;
    var schema = try schema_helpers.createTestSchema(allocator, &.{});
    defer schema.deinit();
    var config = try auth_parse.initFromJson(allocator, test_json, &schema, .{});
    defer config.deinit();

    // Populated rule binding ignores the passed namespace entirely.
    var bound = try auth_pattern.bindNamespace(allocator, &config, "tenant:acme");
    defer bound.deinit(allocator);
    var resolved = try auth_pattern.resolveNamespace(allocator, &config, "tenant:different", &bound);
    defer resolved.deinit(allocator);
    try testing.expectEqualStrings("acme", resolved.captures[0].value);

    // Populated null-rule binding is an authoritative deny, no legacy fallback.
    const deny_binding = auth_types.NamespaceBinding{ .populated = true, .rule = null };
    try testing.expectError(
        error.NamespaceUnauthorized,
        auth_pattern.resolveNamespace(allocator, &config, "tenant:acme", &deny_binding),
    );

    // Unpopulated binding falls back to the namespace match.
    const empty_binding = auth_types.NamespaceBinding{};
    var fallback = try auth_pattern.resolveNamespace(allocator, &config, "tenant:acme", &empty_binding);
    defer fallback.deinit(allocator);
    try testing.expectEqualStrings("acme", fallback.captures[0].value);

    // Null binding also uses the legacy path.
    var legacy = try auth_pattern.resolveNamespace(allocator, &config, "tenant:acme", null);
    defer legacy.deinit(allocator);
    try testing.expectEqualStrings("acme", legacy.captures[0].value);
}

const GuardOutcome = union(enum) {
    guard: ?FilterPredicate,
    err: anyerror,
};

fn runWrite(allocator: Allocator, input: auth_store.StoreWriteInput) GuardOutcome {
    if (auth_store.authorizeStoreWrite(allocator, input)) |guard| {
        return .{ .guard = guard };
    } else |err| {
        return .{ .err = err };
    }
}

fn runRead(allocator: Allocator, input: auth_store.StoreReadInput) GuardOutcome {
    if (auth_store.authorizeStoreRead(allocator, input)) |guard| {
        return .{ .guard = guard };
    } else |err| {
        return .{ .err = err };
    }
}

fn freeGuard(allocator: Allocator, outcome: GuardOutcome) void {
    switch (outcome) {
        .guard => |g| if (g) |p| {
            var tmp = p;
            tmp.deinit(allocator);
        },
        .err => {},
    }
}

fn compareOutcomes(
    allocator: Allocator,
    table: *const schema_types.Table,
    legacy: GuardOutcome,
    bound: GuardOutcome,
) !void {
    switch (legacy) {
        .err => |e1| switch (bound) {
            .err => |e2| try testing.expectEqualStrings(@errorName(e1), @errorName(e2)),
            .guard => {
                freeGuard(allocator, bound);
                return error.TestExpectedError;
            },
        },
        .guard => |g1| switch (bound) {
            .err => {
                freeGuard(allocator, legacy);
                return error.TestUnexpectedError;
            },
            .guard => |g2| {
                if (g1 != null and g2 != null) {
                    const p1 = g1.?;
                    const p2 = g2.?;
                    const r1 = try filter_sql.renderAndClause(allocator, table, &p1);
                    const r2 = try filter_sql.renderAndClause(allocator, table, &p2);
                    if (r1 == null and r2 == null) {
                        // Both guards constant-folded to no SQL clause.
                    } else {
                        try testing.expect(r1 != null and r2 != null);
                        var a = r1.?;
                        defer a.deinit(allocator);
                        var b = r2.?;
                        defer b.deinit(allocator);
                        try testing.expectEqualStrings(a.sql, b.sql);
                        try testing.expectEqual(a.values.len, b.values.len);
                        for (a.values, b.values) |v1, v2| {
                            try testing.expect(v1.eql(v2));
                        }
                    }
                } else {
                    try testing.expect(g1 == null and g2 == null);
                }
            },
        },
    }
    freeGuard(allocator, legacy);
    freeGuard(allocator, bound);
}

const write_rules = [_][]const u8{
    \\{"$namespace.tenant":{"eq":"acme"}}
    ,
    \\{"$namespace.tenant":{"in":["acme","globex"]}}
    ,
    \\{"$namespace.tenant":{"notIn":["nobody"]}}
    ,
    \\{"$namespace.tenant":"isNotNull"}
    ,
    \\{"$session.externalId":{"eq":"test-client"}}
    ,
    \\{"$doc.status":{"in":["open","pending"]}}
    ,
    \\{"$doc.status":{"notIn":["archived"]}}
    ,
    \\{"$doc.status":"isNotNull"}
    ,
    \\{"$value.title":{"eq":"hello"}}
    ,
    \\{"and":[{"$namespace.tenant":{"eq":"acme"}},{"or":[{"$doc.status":{"eq":"open"}},{"$value.title":{"eq":"hello"}}]}]}
    ,
};

const read_rules = [_][]const u8{
    \\{"$namespace.tenant":{"eq":"acme"}}
    ,
    \\{"$doc.status":{"in":["open","pending"]}}
    ,
    \\{"and":[{"$namespace.tenant":{"in":["acme"]}},{"or":[{"$doc.status":"isNotNull"},{"$doc.status":{"eq":"open"}}]}]}
    ,
};

fn parityConfig(allocator: Allocator, schema: *const schema_types.Schema, read_rule: []const u8, write_rule: []const u8) !auth_types.AuthConfig {
    const json = try std.fmt.allocPrint(allocator,
        \\{{"namespaces":[{{"pattern":"tenant:{{tenant}}","storeFilter":true,"presenceRead":true,"presenceWrite":true}}],
        \\ "store":[{{"collection":"docs","read":{s},"write":{s}}}]}}
    , .{ read_rule, write_rule });
    defer allocator.free(json);
    return auth_parse.initFromJson(allocator, json, schema, .{});
}

test "store authorization: pre-bound and legacy paths return identical guards" {
    const allocator = std.heap.smp_allocator;
    var schema = try schema_helpers.createTestSchema(allocator, &.{
        .{ .name = "docs", .fields = &.{ "title", "status", "owner", "tenant" } },
    });
    defer schema.deinit();
    const table = schema.table("docs") orelse return error.UnknownTable;
    const title_idx = table.fieldIndex("title") orelse return error.UnknownField;
    const status_idx = table.fieldIndex("status") orelse return error.UnknownField;
    const user_id = try typed_doc_id.generateUuidV7(std.testing.io);

    // `value.free` owns the array slice and the two string bodies.
    var value_items = try allocator.alloc(msgpack.Payload, 4);
    value_items[0] = msgpack.Payload.uintToPayload(title_idx);
    value_items[1] = try msgpack.Payload.strToPayload("hello", allocator);
    value_items[2] = msgpack.Payload.uintToPayload(status_idx);
    value_items[3] = try msgpack.Payload.strToPayload("open", allocator);
    const value = msgpack.Payload{ .arr = value_items };
    defer value.free(allocator);

    for (write_rules) |rule| {
        var config = try parityConfig(allocator, &schema, "true", rule);
        defer config.deinit();

        for ([_][]const u8{ "tenant:acme", "tenant:globex", "public" }) |ns| {
            const base: auth_store.StoreWriteInput = .{
                .config = &config,
                .table = table,
                .session_user_id = user_id,
                .session_external_id = "test-client",
                .namespace = ns,
                .doc_id = 1,
                .value = &value,
                .is_create = true,
            };

            const legacy = runWrite(allocator, base);

            var binding = try auth_pattern.bindNamespace(allocator, &config, ns);
            defer binding.deinit(allocator);
            var bound_input = base;
            bound_input.namespace_binding = &binding;
            const bound = runWrite(allocator, bound_input);

            try compareOutcomes(allocator, table, legacy, bound);
        }
    }

    for (read_rules) |rule| {
        var config = try parityConfig(allocator, &schema, rule, "true");
        defer config.deinit();

        const base: auth_store.StoreReadInput = .{
            .config = &config,
            .table = table,
            .session_user_id = user_id,
            .session_external_id = "test-client",
            .namespace = "tenant:acme",
        };
        const legacy = runRead(allocator, base);

        var binding = try auth_pattern.bindNamespace(allocator, &config, "tenant:acme");
        defer binding.deinit(allocator);
        var bound_input = base;
        bound_input.namespace_binding = &binding;
        const bound = runRead(allocator, bound_input);

        try compareOutcomes(allocator, table, legacy, bound);
    }
}

test "presence authorization: pre-bound and legacy agree on allow and deny" {
    const allocator = std.heap.smp_allocator;

    const json =
        \\{"namespaces":[{"pattern":"room:{room}","storeFilter":true,"presenceRead":true,
        \\  "presenceWrite":{"$namespace.room":{"eq":"lobby"}}}],"store":[]}
    ;
    // initTestConfig owns and frees its own schema; the returned config is
    // self-contained, matching authorization/presence_test.zig.
    var config = try auth_helpers.initTestConfig(allocator, json);
    defer config.deinit();

    const fields = [_]schema_types.PresenceField{
        .{ .name = "status", .declared_type = .text },
    };
    var status_value = try msgpack.Payload.strToPayload("online", allocator);
    defer status_value.free(allocator);
    var patch_items = [_]msgpack.Payload{
        msgpack.Payload.uintToPayload(0),
        status_value,
    };
    const patch = msgpack.Payload{ .arr = &patch_items };
    const user_id = try typed_doc_id.generateUuidV7(std.testing.io);

    for ([_]struct { ns: []const u8, allow: bool }{
        .{ .ns = "room:lobby", .allow = true },
        .{ .ns = "room:other", .allow = false },
        .{ .ns = "public", .allow = false },
    }) |case| {
        const legacy = auth_presence.authorizePresenceWrite(
            allocator,
            &config,
            case.ns,
            user_id,
            "external-1",
            null,
            &fields,
            &patch,
            false,
            null,
        );
        var binding = try auth_pattern.bindNamespace(allocator, &config, case.ns);
        defer binding.deinit(allocator);
        const bound = auth_presence.authorizePresenceWrite(
            allocator,
            &config,
            case.ns,
            user_id,
            "external-1",
            null,
            &fields,
            &patch,
            false,
            &binding,
        );

        if (case.allow) {
            try legacy;
            try bound;
        } else {
            try testing.expectError(error.NamespaceUnauthorized, legacy);
            try testing.expectError(error.NamespaceUnauthorized, bound);
        }
    }
}
