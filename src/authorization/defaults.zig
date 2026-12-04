const std = @import("std");

const schema_types = @import("../schema/types.zig");
const parse = @import("parse.zig");
const types = @import("types.zig");

const Allocator = std.mem.Allocator;
const ActionRule = types.ActionRule;
const AuthConfig = types.AuthConfig;
const Condition = types.Condition;
const NamespaceRule = types.NamespaceRule;
const PatternSegment = types.PatternSegment;
const StoreRule = types.StoreRule;

/// Returns a pre-built AuthConfig from the implicit defaults.
/// Caller owns the returned config and must call deinit().
pub fn implicitConfig(allocator: Allocator, schema: *const schema_types.Schema) !AuthConfig {
    const ns_rules = try allocator.alloc(NamespaceRule, 1);
    var ns_rules_len: usize = 0;
    errdefer {
        for (ns_rules[0..ns_rules_len]) |*rule| rule.deinit(allocator);
        allocator.free(ns_rules);
    }

    ns_rules[0] = try makePublicNamespaceRule(allocator);
    ns_rules_len = 1;

    const st_rules = try allocator.alloc(StoreRule, 1);
    var st_rules_len: usize = 0;
    errdefer {
        for (st_rules[0..st_rules_len]) |*rule| rule.deinit(allocator);
        allocator.free(st_rules);
    }

    st_rules[0] = try makeWildcardStoreRule(allocator);
    st_rules_len = 1;

    const ac_rules = try allocator.alloc(ActionRule, 1);
    var ac_rules_len: usize = 0;
    errdefer {
        for (ac_rules[0..ac_rules_len]) |*rule| rule.deinit(allocator);
        allocator.free(ac_rules);
    }

    ac_rules[0] = try makeWildcardActionRule(allocator);
    ac_rules_len = 1;

    var config = AuthConfig{
        .allocator = allocator,
        .namespace_rules = ns_rules,
        .store_rules = st_rules,
        .action_rules = ac_rules,
        .wildcard_store_index = 0,
    };

    try parse.validateConfig(&config, schema, .{});
    return config;
}

fn makePublicNamespaceRule(allocator: Allocator) !NamespaceRule {
    const pattern = try allocator.dupe(u8, "public");
    errdefer allocator.free(pattern);

    const segments = try allocator.alloc(PatternSegment, 1);
    errdefer allocator.free(segments);
    segments[0] = .{ .literal = try allocator.dupe(u8, "public") };
    errdefer allocator.free(segments[0].literal);

    return .{
        .pattern = pattern,
        .segments = segments,
        .store_filter = .{ .boolean = true },
        .presence_read = .{ .boolean = true },
        .presence_write = .{ .boolean = true },
        .presence_shared_write = .{ .boolean = true },
    };
}

fn makeWildcardActionRule(allocator: Allocator) !ActionRule {
    const action = try allocator.dupe(u8, "*");
    errdefer allocator.free(action);

    return .{
        .action = action,
        .is_wildcard = true,
        .invoke = .{ .boolean = true },
        .register = .{ .boolean = false },
    };
}

fn makeWildcardStoreRule(allocator: Allocator) !StoreRule {
    const collection = try allocator.dupe(u8, "*");
    errdefer allocator.free(collection);

    const owner_id_field = try allocator.dupe(u8, "owner_id");
    errdefer allocator.free(owner_id_field);

    const user_id_field = try allocator.dupe(u8, "userId");
    errdefer allocator.free(user_id_field);

    const write_cond = Condition{
        .comparison = .{
            .lhs = .{ .scope = .doc, .field = owner_id_field },
            .op = .eq,
            .rhs = .{ .context_var = .{ .scope = .session, .field = user_id_field } },
        },
    };

    return .{
        .collection = collection,
        .is_wildcard = true,
        .read = .{ .boolean = true },
        .write = write_cond,
    };
}
