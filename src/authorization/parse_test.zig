const std = @import("std");

const query_ast = @import("../query/ast.zig");
const schema_parse = @import("../schema/parse.zig");
const auth_parse = @import("parse.zig");
const auth_helpers = @import("test_helpers.zig");
const auth_types = @import("types.zig");
const Diagnostics = @import("../diagnostics.zig").Diagnostics;

const testing = std.testing;

test "AuthConfig implicit defaults" {
    const allocator = std.testing.allocator;
    var config = try auth_helpers.implicitTestConfig(allocator);
    defer config.deinit();

    try testing.expect(config.namespace_rules.len >= 1);
    try testing.expect(config.store_rules.len >= 1);

    const wildcard_rule = config.storeRuleFor("nonexistent");
    try testing.expect(wildcard_rule != null);
    try testing.expect(wildcard_rule.?.is_wildcard);
}

test "AuthConfig parses custom namespace and store rules" {
    const allocator = std.testing.allocator;
    const json =
        \\{"namespaces":[{"pattern":"tenant:{tenant_id}","storeFilter":{"$session.userId":{"eq":"$session.userId"}},"presenceRead":true,"presenceWrite":false}],"store":[{"collection":"posts","read":true,"write":{"$doc.owner_id":{"eq":"$session.userId"}}}]}
    ;
    var config = try auth_helpers.initTestConfig(allocator, json);
    defer config.deinit();

    try testing.expect(config.namespace_rules.len == 1);
    try testing.expect(std.mem.eql(u8, config.namespace_rules[0].pattern, "tenant:{tenant_id}"));

    const posts_rule = config.storeRuleFor("posts");
    try testing.expect(posts_rule != null);
    try testing.expect(!posts_rule.?.is_wildcard);
}

test "AuthConfig rejects unknown root keys" {
    const allocator = std.testing.allocator;
    const json =
        \\{"namespaces":[],"store":[],"unknownKey":true}
    ;
    try testing.expectError(error.UnknownAuthKey, auth_helpers.initTestConfig(allocator, json));
}

test "AuthConfig rejects invalid comparison operator" {
    const allocator = std.testing.allocator;
    const json =
        \\{"namespaces":[],"store":[{"collection":"*","read":true,"write":{"$doc.owner_id":{"invalidOp":"value"}}}]}
    ;
    try testing.expectError(error.InvalidComparisonOperator, auth_helpers.initTestConfig(allocator, json));
}

test "AuthConfig parses empty boolean and float array literals" {
    const allocator = std.testing.allocator;
    const json =
        \\{"namespaces":[],"store":[{"collection":"*","read":{"and":[{"$session.externalId":{"in":[]}},{"$session.externalId":{"in":[true,false]}},{"$session.externalId":{"in":[2.5,1.5]}}]},"write":true}]}
    ;
    var config = try auth_helpers.initTestConfig(allocator, json);
    defer config.deinit();

    try testing.expect(config.store_rules[0].read == .logical_and);
    const conds = config.store_rules[0].read.logical_and;
    try testing.expectEqual(@as(usize, 3), conds.len);

    try testing.expect(conds[0] == .comparison);
    const empty = (conds[0].comparison.rhs orelse return error.TestExpectedValue).literal.array;
    try testing.expectEqual(@as(usize, 0), empty.len);

    try testing.expect(conds[1] == .comparison);
    const bools = (conds[1].comparison.rhs orelse return error.TestExpectedValue).literal.array;
    try testing.expectEqual(@as(usize, 2), bools.len);
    try testing.expect(bools[0] == .boolean);
    try testing.expect(!bools[0].boolean);
    try testing.expect(bools[1] == .boolean);
    try testing.expect(bools[1].boolean);

    try testing.expect(conds[2] == .comparison);
    const floats = (conds[2].comparison.rhs orelse return error.TestExpectedValue).literal.array;
    try testing.expectEqual(@as(usize, 2), floats.len);
    try testing.expect(floats[0] == .real);
    try testing.expectEqual(@as(f64, 1.5), floats[0].real);
    try testing.expect(floats[1] == .real);
    try testing.expectEqual(@as(f64, 2.5), floats[1].real);
}

test "parse accepts isNull string shorthand for $doc field" {
    const allocator = std.testing.allocator;
    const json =
        \\{"namespaces":[],"store":[{"collection":"test","read":true,"write":{"$doc.visibility":"isNull"}}]}
    ;
    var config = try auth_helpers.initTestConfig(allocator, json);
    defer config.deinit();

    const write_cond = config.store_rules[0].write;
    try testing.expect(write_cond == .comparison);
    try testing.expectEqual(query_ast.Operator.isNull, write_cond.comparison.op);
    try testing.expect(write_cond.comparison.rhs == null);
}

test "parse accepts isNotNull string shorthand for $doc field" {
    const allocator = std.testing.allocator;
    const json =
        \\{"namespaces":[],"store":[{"collection":"test","read":true,"write":{"$doc.visibility":"isNotNull"}}]}
    ;
    var config = try auth_helpers.initTestConfig(allocator, json);
    defer config.deinit();

    const write_cond = config.store_rules[0].write;
    try testing.expect(write_cond == .comparison);
    try testing.expectEqual(query_ast.Operator.isNotNull, write_cond.comparison.op);
    try testing.expect(write_cond.comparison.rhs == null);
}

test "parse rejects unknown string shorthand" {
    const allocator = std.testing.allocator;
    const json =
        \\{"namespaces":[],"store":[{"collection":"*","read":true,"write":{"$doc.f":"notAnOp"}}]}
    ;
    try testing.expectError(error.InvalidComparisonOperator, auth_helpers.initTestConfig(allocator, json));
}

test "parse accepts startsWith for $doc text field" {
    const allocator = std.testing.allocator;
    const json =
        \\{"namespaces":[],"store":[{"collection":"test","read":true,"write":{"$doc.visibility":{"startsWith":"pub"}}}]}
    ;
    var config = try auth_helpers.initTestConfig(allocator, json);
    defer config.deinit();

    const write_cond = config.store_rules[0].write;
    try testing.expect(write_cond == .comparison);
    try testing.expectEqual(query_ast.Operator.startsWith, write_cond.comparison.op);
    try testing.expect(write_cond.comparison.rhs != null);
    try testing.expect(write_cond.comparison.rhs.? == .literal);
}

test "parse accepts endsWith for $doc text field" {
    const allocator = std.testing.allocator;
    const json =
        \\{"namespaces":[],"store":[{"collection":"test","read":true,"write":{"$doc.visibility":{"endsWith":"_suffix"}}}]}
    ;
    var config = try auth_helpers.initTestConfig(allocator, json);
    defer config.deinit();

    const write_cond = config.store_rules[0].write;
    try testing.expect(write_cond == .comparison);
    try testing.expectEqual(query_ast.Operator.endsWith, write_cond.comparison.op);
}

const diagnostics_schema_json =
    \\{"version":"1.0.0",
    \\ "store":{"tasks":{"fields":{"title":{"type":"string"}}}},
    \\ "presence":{"user":{"cursor":{"type":"integer"}},"shared":{"topic":{"type":"string"}}},
    \\ "actions":{"checkout":{"params":{"amount":{"type":"integer"}}}}}
;

/// Parses `json` against `diagnostics_schema_json` with the test claims mapped.
fn parseWithDiagnostics(allocator: std.mem.Allocator, json: []const u8, diag: *Diagnostics) !auth_types.AuthConfig {
    var schema = try schema_parse.initFromJson(allocator, diagnostics_schema_json);
    defer schema.deinit();
    var claims = try auth_helpers.testClaims(allocator);
    defer claims.deinit(allocator);
    return auth_parse.initFromJson(allocator, json, &schema, .{ .claims = &claims, .diag = diag });
}

fn rules(comptime namespaces: []const u8, comptime store: []const u8, comptime actions: []const u8) []const u8 {
    return "{\"namespaces\":[" ++ namespaces ++ "],\"store\":[" ++ store ++ "],\"actions\":[" ++ actions ++ "]}";
}

const room = "{\"pattern\":\"room:{room_id}\",\"storeFilter\":true,\"presenceRead\":true,\"presenceWrite\":true}";

test "AuthConfig errors name the offending rule target or variable" {
    const allocator = std.testing.allocator;

    const cases = [_]struct { json: []const u8, expected: anyerror, line: []const u8 }{
        .{ .json = rules(room, "{\"collection\":\"taskz\",\"read\":true,\"write\":true}", ""), .expected = error.UnknownTable, .line = "unknown table \"taskz\"" },
        .{ .json = rules(room, "", "{\"action\":\"chekout\",\"invoke\":true,\"register\":true}"), .expected = error.UnknownAction, .line = "unknown action \"chekout\"" },
        .{
            .json = rules(room, "{\"collection\":\"tasks\",\"read\":true,\"write\":{\"$session.rol\":{\"eq\":\"admin\"}}}", ""),
            .expected = error.UnknownSessionVariable,
            .line = "unknown session variable \"$session.rol\"; map the claim in authentication.session.claims",
        },
        .{
            .json = rules("{\"pattern\":\"room:{room_id}\",\"storeFilter\":{\"$namespace.room\":{\"eq\":\"x\"}},\"presenceRead\":true,\"presenceWrite\":true}", "", ""),
            .expected = error.UnknownNamespaceCapture,
            .line = "unknown namespace capture \"$namespace.room\"",
        },
        .{
            // A namespace rule sees only its own pattern's captures.
            .json = rules(room ++ ",{\"pattern\":\"team:{team_id}\",\"storeFilter\":{\"$namespace.room_id\":{\"eq\":\"x\"}},\"presenceRead\":true,\"presenceWrite\":true}", "", ""),
            .expected = error.UnknownNamespaceCapture,
            .line = "unknown namespace capture \"$namespace.room_id\"",
        },
        .{
            .json = rules(room, "{\"collection\":\"tasks\",\"read\":{\"$value.title\":{\"eq\":\"x\"}},\"write\":true}", ""),
            .expected = error.VariableNotAvailable,
            .line = "\"$value\" is not available in \"read\"",
        },
        .{
            .json = rules(room, "{\"collection\":\"tasks\",\"read\":true,\"write\":{\"$value.titel\":{\"eq\":\"x\"}}}", ""),
            .expected = error.InvalidFieldName,
            .line = "unknown field \"$value.titel\"",
        },
        .{
            .json = rules(room, "{\"collection\":\"tasks\",\"read\":{\"$doc.titel\":{\"eq\":\"x\"}},\"write\":true}", ""),
            .expected = error.InvalidFieldName,
            .line = "unknown field \"$doc.titel\"",
        },
        .{
            .json = rules(room, "{\"collection\":\"tasks\",\"read\":{\"$session.userId\":{\"eq\":\"$doc.owner_id\"}},\"write\":true}", ""),
            .expected = error.InvalidContextVariable,
            .line = "\"$doc.owner_id\" can only appear on the left of a comparison",
        },
        .{
            .json = rules(room, "{\"collection\":\"tasks\",\"read\":{\"$path.tabel\":{\"eq\":\"tasks\"}},\"write\":true}", ""),
            .expected = error.InvalidContextVariable,
            .line = "unknown variable \"$path.tabel\"; only \"$path.table\" exists",
        },
        .{
            .json = rules("{\"pattern\":\"room:{room_id}\",\"storeFilter\":{\"$doc.title\":{\"eq\":\"x\"}},\"presenceRead\":true,\"presenceWrite\":true}", "", ""),
            .expected = error.VariableNotAvailable,
            .line = "\"$doc\" is not available in \"storeFilter\"",
        },
        .{
            .json = rules("{\"pattern\":\"room:{room_id}\",\"storeFilter\":true,\"presenceRead\":true,\"presenceWrite\":{\"$value.cursor\":{\"gte\":0}}}", "", ""),
            .expected = error.InvalidNamespaceRule,
            .line = "namespace rule \"room:{room_id}\": \"presenceWrite\" uses \"$value\", so set \"presenceSharedWrite\" explicitly",
        },
        .{
            .json = rules("{\"pattern\":\"room:{room_id}\",\"storeFilter\":true,\"presenceRead\":true,\"presenceWrite\":true,\"presenceSharedWrite\":{\"$value.cursor\":{\"gte\":0}}}", "", ""),
            .expected = error.InvalidFieldName,
            .line = "unknown field \"$value.cursor\"",
        },
        .{
            .json = rules(room, "", "{\"action\":\"checkout\",\"invoke\":{\"$value.amonut\":{\"lte\":100}},\"register\":true}"),
            .expected = error.InvalidFieldName,
            .line = "unknown field \"$value.amonut\"",
        },
        .{
            .json = rules(room, "", "{\"action\":\"checkout\",\"invoke\":true,\"register\":{\"$value.amount\":{\"lte\":100}}}"),
            .expected = error.VariableNotAvailable,
            .line = "\"$value\" is not available in \"register\"",
        },
        .{
            .json = rules(room, "{\"collection\":\"tasks\",\"read\":{\"and\":[]},\"write\":true}", ""),
            .expected = error.InvalidCondition,
            .line = "empty \"and\" group; use true or false instead",
        },
        .{
            .json = rules(room, "{\"collection\":\"tasks\",\"read\":{\"$session.role\":{\"equals\":\"admin\"}},\"write\":true}", ""),
            .expected = error.InvalidComparisonOperator,
            .line = "unknown operator \"equals\"",
        },
        .{
            .json = rules("{\"pattern\":\"room:{}\",\"storeFilter\":true,\"presenceRead\":true,\"presenceWrite\":true}", "", ""),
            .expected = error.InvalidPattern,
            .line = "invalid namespace pattern \"room:{}\"; a capture needs a name",
        },
        .{
            .json = rules("{\"pattern\":\"a:{x}:{x}\",\"storeFilter\":true,\"presenceRead\":true,\"presenceWrite\":true}", "", ""),
            .expected = error.InvalidPattern,
            .line = "invalid namespace pattern \"a:{x}:{x}\"; capture \"x\" appears twice",
        },
        .{ .json = "{\"namespaces\":[],\"store\":[]", .expected = error.UnexpectedEndOfInput, .line = ":1:28: unexpected end of JSON" },
    };

    for (cases) |case| {
        var diag = Diagnostics.init(allocator);
        defer diag.deinit();
        if (parseWithDiagnostics(allocator, case.json, &diag)) |config| {
            var owned = config;
            owned.deinit();
            std.debug.print("expected {s} for {s}\n", .{ @errorName(case.expected), case.json });
            return error.TestUnexpectedResult;
        } else |err| {
            try testing.expectEqual(case.expected, err);
        }
        try testing.expectEqual(@as(usize, 1), diag.items().len);
        try testing.expectEqualStrings(case.line, diag.items()[0]);
    }
}

test "AuthConfig accepts variables that resolve" {
    const allocator = std.testing.allocator;

    // Mapped claims, a capture from any pattern in store rules, schema fields
    // through $value and $doc, and explicit presence tiers.
    const json = rules(
        room ++ ",{\"pattern\":\"team:{team_id}\",\"storeFilter\":{\"$namespace.team_id\":{\"eq\":\"$session.team\"}},\"presenceRead\":true," ++
            "\"presenceWrite\":{\"$value.cursor\":{\"gte\":0}},\"presenceSharedWrite\":{\"$value.topic\":\"isNotNull\"}}",
        "{\"collection\":\"tasks\",\"read\":{\"$namespace.room_id\":{\"eq\":\"$session.role\"}}," ++
            "\"write\":{\"and\":[{\"$doc.owner_id\":{\"eq\":\"$session.userId\"}},{\"$value.title\":{\"ne\":\"\"}},{\"$path.table\":{\"eq\":\"tasks\"}}]}}",
        "{\"action\":\"checkout\",\"invoke\":{\"$value.amount\":{\"lte\":100}},\"register\":{\"$session.role\":{\"eq\":\"worker\"}}}",
    );
    var diag = Diagnostics.init(allocator);
    defer diag.deinit();
    var config = try parseWithDiagnostics(allocator, json, &diag);
    defer config.deinit();
    try testing.expectEqual(@as(usize, 0), diag.items().len);
}

test "wildcard store rule failures name the table" {
    const allocator = std.testing.allocator;

    // Only `tasks` lacks the field, so the failing table is unambiguous.
    var schema = try schema_parse.initFromJson(allocator,
        \\{"version":"1.0.0","store":{"users":{"fields":{"titel":{"type":"string"}}},"tasks":{"fields":{"title":{"type":"string"}}}}}
    );
    defer schema.deinit();

    var claims = try auth_helpers.testClaims(allocator);
    defer claims.deinit(allocator);

    var diag = Diagnostics.init(allocator);
    defer diag.deinit();

    const json = rules(room, "{\"collection\":\"*\",\"read\":true,\"write\":{\"$value.titel\":{\"eq\":\"x\"}}}", "");
    try testing.expectError(error.InvalidFieldName, auth_parse.initFromJson(allocator, json, &schema, .{ .claims = &claims, .diag = &diag }));
    try testing.expectEqual(@as(usize, 2), diag.items().len);
    try testing.expectEqualStrings("unknown field \"$value.titel\"", diag.items()[0]);
    try testing.expectEqualStrings("while checking wildcard store rule against table \"tasks\"", diag.items()[1]);
}
