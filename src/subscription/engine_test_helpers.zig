const engine_mod = @import("engine.zig");
const predicate_trie = @import("predicate_trie.zig");

const CollectionKey = engine_mod.CollectionKey;
const SubscriptionEngine = engine_mod.SubscriptionEngine;
const SubscriptionGroup = engine_mod.SubscriptionGroup;
const PredicateTrie = predicate_trie.PredicateTrie;

pub fn groupCount(engine: *const SubscriptionEngine) u32 {
    var count: u32 = 0;
    for (&engine.stripes) |*stripe| count += stripe.groups.count();
    return count;
}

pub fn groupsByFilterCount(engine: *const SubscriptionEngine) u32 {
    var count: u32 = 0;
    for (&engine.stripes) |*stripe| count += stripe.groups_by_filter.count();
    return count;
}

pub fn groupById(engine: *SubscriptionEngine, group_id: u64) ?*SubscriptionGroup {
    for (&engine.stripes) |*stripe| {
        if (stripe.groups.getPtr(group_id)) |group| return group;
    }
    return null;
}

pub fn trieFor(engine: *SubscriptionEngine, key: CollectionKey) ?*PredicateTrie {
    const stripe = &engine.stripes[engine.stripeIndex(key.namespace_id, key.table_index)];
    return stripe.tries_by_collection.getPtr(key);
}
