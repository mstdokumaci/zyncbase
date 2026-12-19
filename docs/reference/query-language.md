---
title: Query Language
description: Filter operators, boolean composition, sorting semantics, and cursor pagination for Store queries and subscriptions.
---

# ZyncBase Query Language Reference

`client.store.query()` and `client.store.subscribe()` use the same filter and sort syntax. This document defines their operators, conditions, ordering, and pagination.

---

## Query shape

A query targets one collection:

```typescript
client.store.query('tasks', { where, orderBy, limit, after })
```

`where` combines conditions in exactly two ways:

- **Root conditions are ANDed.** Every field at the root of `where` must match.
- **One optional `or` group.** The result is `root AND (branch1 OR branch2 OR ...)`, where each branch is **exactly one comparison**: one field with one operator. A branch with zero or several comparisons is rejected, and `or` cannot be nested inside a branch.

A field appears once at the root. To combine several operators on the same field, put them in one object — each operator is a separate condition, all ANDed:

```typescript
// 18 <= age <= 65 AND status = 'active'
{
  where: {
    age: { gte: 18, lte: 65 },
    status: { eq: 'active' }
  }
}
```

Server-enforced limits:

- At most 64 conditions across the root and the `or` branches (`MESSAGE_TOO_LARGE` beyond that).
- Each `in` / `notIn` operand holds at most 1,024 values.
- `orderBy` holds 1–8 clauses, with no duplicate fields.
- `limit` is an integer from 1 to 10,000.

A bare value is shorthand for `eq`:

```typescript
{ where: { status: 'active' } } // same as { status: { eq: 'active' } }
```

---

## Operators

| Operator | Applies to | Description | Example |
|----------|------------|-------------|---------|
| `eq` | Any | Equal to | `{ status: { eq: 'active' } }` |
| `ne` | Any | Not equal to | `{ status: { ne: 'deleted' } }` |
| `gt` | Number / timestamp | Greater than | `{ age: { gt: 18 } }` |
| `gte` | Number / timestamp | Greater than or equal | `{ age: { gte: 18 } }` |
| `lt` | Number / timestamp | Less than | `{ age: { lt: 65 } }` |
| `lte` | Number / timestamp | Less than or equal | `{ age: { lte: 65 } }` |
| `contains` | Text | Contains substring (ASCII case-insensitive) | `{ name: { contains: 'john' } }` |
| `startsWith` | Text | Starts with prefix (ASCII case-insensitive) | `{ name: { startsWith: 'J' } }` |
| `endsWith` | Text | Ends with suffix (ASCII case-insensitive) | `{ name: { endsWith: 'son' } }` |
| `contains` | Array field | Array contains the element | `{ tags: { contains: 'urgent' } }` |
| `in` | Scalar fields | Value is in the operand array | `{ role: { in: ['admin', 'editor'] } }` |
| `notIn` | Scalar fields | Value is not in the operand array | `{ role: { notIn: ['guest'] } }` |
| `isNull` | Any | Field is null or missing | `{ deleted_at: { isNull: true } }` |
| `isNotNull` | Any | Field has a value | `{ verified_at: { isNotNull: true } }` |

Notes:

- `contains`, `startsWith`, and `endsWith` ignore ASCII letter case (`john` matches `John`); `eq` and `ne` do not. For non-ASCII text, normalize the stored data and the query text the same way if you need case-insensitive matching.
- `in` / `notIn` treat the operand as a set: order and duplicates do not matter, so `['admin', 'editor']` and `['editor', 'admin', 'admin']` are the same query. They are rejected on `array` and `bytes` fields; to match any of several whole values on those fields, use `or` of `eq` comparisons instead.
- On fields declared `type: "array"`, `contains` tests element membership, while `eq` / `ne` compare the whole array as canonical sorted unique values — element order and duplicate count are not differences.
- On `bytes` fields, only `eq`, `ne`, `isNull`, and `isNotNull` are allowed. Comparison, membership, and string operators are rejected, and `bytes` fields cannot be sorted.

---

## Combining conditions

### Implicit AND

Root fields are ANDed together. Use `in` when one field should match any of several values:

```typescript
// age >= 18 AND status = 'active' AND role IN ['admin', 'editor']
{
  where: {
    age: { gte: 18 },
    status: { eq: 'active' },
    role: { in: ['admin', 'editor'] }
  }
}
```

### `in` or `or`?

Reach for `or` only when no single operator expresses the condition:

- **Same field, several candidate values → `in`** (on scalar fields; `in` is rejected on `array` and `bytes` fields, where `or` of `eq` is the way to list whole values). An `or` group with one `eq` per value is otherwise the same query written longer:

  ```typescript
  // Equivalent queries; prefer the first
  { where: { status: { in: ['active', 'pending'] } } }

  { where: { or: [{ status: { eq: 'active' } }, { status: { eq: 'pending' } }] } }
  ```

- **Different fields, disjoint ranges, or different operators → `or`.** These cannot merge into one operator object, because operators on one field are ANDed:

```typescript
// Open tasks that are high priority OR due before now
{
  where: {
    status: { ne: 'done' },
    or: [
      { priority: { eq: 'high' } },
      { due_at: { lt: now } }
    ]
  }
}
```

```typescript
// Everything in the current tenant that I own OR that is public
{
  where: {
    tenant_id: { eq: currentTenantId },
    or: [
      { owner_id: { eq: currentUserId } },
      { visibility: { eq: 'public' } }
    ]
  }
}
```

```typescript
// Minors and seniors: ONE field, two ranges.
// { age: { lt: 18, gte: 65 } } would AND the ranges and match nothing.
{
  where: {
    or: [
      { age: { lt: 18 } },
      { age: { gte: 65 } }
    ]
  }
}
```

Each branch is a single comparison, so an OR of ANDs (for example "admins who are active, or editors who are on leave") is outside the query syntax. Split such logic across multiple queries and combine the results in the application.

---

## Sorting

Sorting always uses an ordered **array** of clauses. Array order defines precedence, and each clause contains exactly one field and one direction. Nested fields use dot notation (`'profile.rank'`). Duplicate fields are rejected; up to 8 clauses are allowed. Array-typed and `bytes` fields cannot be sorted.

```typescript
{
  orderBy: [
    { priority: 'desc' },       // Sort by priority first
    { 'profile.rank': 'asc' }   // Then by nested rank
  ]
}
```

**Sort directions:**
- `'asc'` - Ascending (A-Z, 0-9, oldest first)
- `'desc'` - Descending (Z-A, 9-0, newest first)

### Default Order

Omitting `orderBy` sorts by immutable `created_at` ascending. This is identical to requesting `orderBy: [{ created_at: 'asc' }]`.

The unique system fields `id` and `created_at` may be requested explicitly only as the final clause. If neither is final, the server appends hidden `created_at ASC` so every result order is deterministic and stable for pagination. An explicit final `id` remains supported and does not receive a redundant hidden clause.

### Sort Semantics

The server and SDK implement one ordering contract:

| Value | Ascending order | Descending order |
|---|---|---|
| null/missing | always last | always last |
| integer/real | numeric | reverse numeric |
| boolean | `false`, then `true` | `true`, then `false` |
| text | UTF-8 byte order | reverse byte order |
| document/reference ID | ID order | reverse ID order |

---

## Pagination

Queries use cursor pagination. A cursor marks a position in the sort order; each page reads current data rather than a shared snapshot. Inserts, removals, or changes to filter or sort fields between requests can change which records appear on later pages.

The SDK reads `where`, `orderBy`, `limit`, and `after`. The filter and sort syntax is defined above; other option properties are ignored.

### Basic Pagination

```typescript
{
  limit: 50,      // Max results to return
  after: '...'    // Opaque token from the previous page's nextCursor
}
```

`limit` must be an integer from 1 through 10,000. Without it, a query is capped at 10,000 rows; matching more rows fails with `RESPONSE_TOO_LARGE`. Responses also fail with that code when they exceed `security.maxQueryResponseSize` in [Server Configuration](./configuration.md#security-limits).

### Flow

1. Execute the initial query with `limit`.
2. Save the `nextCursor` value from the result (the result is the row array, with `nextCursor` attached).
3. Pass that `nextCursor` as the `after` parameter for the next page.

```typescript
// Page 1
const items = await client.store.query('items', {
  limit: 20
})

// Page 2
const page2 = await client.store.query('items', {
  limit: 20,
  after: items.nextCursor
})
```

---

### Infinite Scroll Subscriptions

When subscribing to a query, ZyncBase manages a live window. You can load older data into this window without breaking the real-time sync.

```typescript
const sub = client.store.subscribe('items', {
  orderBy: [{ created_at: 'desc' }],
  limit: 20
}, (items) => {
  render(items)
})

// Load 20 more historical items into the subscribed array
await sub.ready // hasMore is false until the first page is acknowledged
if (sub.hasMore) {
  await sub.loadMore()
}
```

---

## Building broader views

Queries target one collection and express selection only: no aggregates (`count`, `sum`, `avg`), joins, or OR-of-ANDs. For views that combine related records or computed values:

1. **Denormalize related data** - Store fields together when they are queried together.
2. **Run multiple queries** - Fetch related collections separately.
3. **Filter client-side** - Apply complex predicates in the application.
4. **Store computed fields** - Pre-compute values on write.

---

## Related Reference Docs

- [Docs Overview](../index.md) - ZyncBase overview and package map
- [Store API](./store.md) - How to use queries in the SDK
- [Configuration](./configuration.md) - Schema and index configuration
- [Schema](./schema.md) - Collection fields and `indexed` declarations
- [Authorization](./authorization.md) - Query condition operators in rule conditions
