const std = @import("std");

const query_ast = @import("ast.zig");

const Condition = query_ast.Condition;
const OrClause = query_ast.OrClause;
const QueryFilter = query_ast.QueryFilter;

/// Computes a u64 structural hash of a QueryFilter.
/// The hash identifies the SQL template — it includes all structural
/// elements that affect the generated SQL string, but excludes literal
/// values (which are bound as ? parameters at execution time).
pub fn computeStructuralHash(table_index: usize, filter: *const QueryFilter) u64 {
    var hasher = std.hash.Wyhash.init(0);

    // 1. Table identity — the cached SQL includes the table name and schema.
    std.hash.autoHash(&hasher, table_index);

    // 2. Predicate state
    std.hash.autoHash(&hasher, filter.predicate.state);

    // 3. AND conditions (structural parts only)
    const conds = filter.predicate.conditions orelse @as([]const Condition, &.{});
    std.hash.autoHash(&hasher, conds.len);
    for (conds) |c| {
        hashConditionStructure(&hasher, c);
    }

    // 4. OR clauses (structural parts only)
    const clauses = filter.predicate.or_clauses orelse @as([]const OrClause, &.{});
    std.hash.autoHash(&hasher, clauses.len);
    for (clauses) |clause| {
        std.hash.autoHash(&hasher, clause.len);
        for (clause) |c| {
            hashConditionStructure(&hasher, c);
        }
    }

    // 5. Order by — descriptor count, then each field index + direction in order
    std.hash.autoHash(&hasher, filter.order_by.len);
    for (filter.order_by) |d| {
        std.hash.autoHash(&hasher, d.field_index);
        std.hash.autoHash(&hasher, d.desc);
    }

    // 6. Limit presence and value — the reader inlines LIMIT into the SQL.
    const has_limit = filter.limit != null;
    std.hash.autoHash(&hasher, has_limit);
    if (filter.limit) |limit| std.hash.autoHash(&hasher, limit);

    // 7. After presence (not values)
    const has_after = filter.after != null;
    std.hash.autoHash(&hasher, has_after);

    return hasher.final();
}

fn hashConditionStructure(hasher: *std.hash.Wyhash, c: Condition) void {
    std.hash.autoHash(hasher, c.field_index);
    std.hash.autoHash(hasher, c.op);
    std.hash.autoHash(hasher, c.field_type);
    std.hash.autoHash(hasher, c.items_type);

    // Array length for in/notIn — determines number of ? placeholders
    if (c.op == .in or c.op == .notIn) {
        if (c.value) |v| {
            if (v == .array) {
                std.hash.autoHash(hasher, v.array.len);
            }
        }
    }
}
