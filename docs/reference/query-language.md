---
title: Query Language
description: Filter operators, boolean composition, sorting semantics, and cursor pagination for Store queries and subscriptions.
---

# ZyncBase Query Language Reference

`client.store.query()` and `client.store.subscribe()` use the same filter and sort syntax. This document defines their operators, conditions, ordering, and pagination.

---

## Query Operators

### Equality Operators

```typescript
{
  where: {
    status: { eq: 'active' },      // Equal
    status: { ne: 'deleted' }      // Not equal
  }
}
```

**Operators:**
- `eq` - Equal to
- `ne` - Not equal to

---

### Comparison Operators

```typescript
{
  where: {
    age: { gt: 18 },               // Greater than
    age: { gte: 18 },              // Greater than or equal
    age: { lt: 65 },               // Less than
    age: { lte: 65 }               // Less than or equal
  }
}
```

**Operators:**
- `gt` - Greater than
- `gte` - Greater than or equal to
- `lt` - Less than
- `lte` - Less than or equal to

---

### String Operators

```typescript
{
  where: {
    name: { contains: 'john' },    // Contains substring
    name: { startsWith: 'J' },     // Starts with
    name: { endsWith: 'son' },     // Ends with
    email: { contains: '@example.com' }
  }
}
```

**Operators:**
- `contains` - Text contains the substring.
- `startsWith` - Text starts with the prefix.
- `endsWith` - Text ends with the suffix.

**Note:** For text, `contains`, `startsWith`, and `endsWith` ignore ASCII upper-case and lower-case letters. They match `john` against `John`.
`eq` and `ne` do not ignore case.
For non-ASCII text, normalize the data and the query text the same way if you need case-insensitive matching.

---

### Array Operators

```typescript
{
  where: {
    role: { in: ['admin', 'editor'] },      // In array
    role: { notIn: ['guest', 'banned'] }    // Not in array
  }
}
```

**Operators:**
- `in` - Value is in the provided array
- `notIn` - Value is not in the provided array

**Array operand semantics:**
- `in` / `notIn` treat operand arrays as sets (order-insensitive, duplicate-insensitive).
- Example: `['admin', 'editor']`, `['editor', 'admin']`, and `['admin', 'editor', 'admin']` are equivalent.

**Typed array field semantics:**
- For fields declared as `type: "array"`, `eq` / `ne` compare canonical sorted unique values.
- Element order and duplicate count are not treated as meaningful differences.

---

### Null Operators

```typescript
{
  where: {
    deleted_at: { isNull: true },           // Is null
    verified_at: { isNotNull: true }        // Is not null
  }
}
```

**Operators:**
- `isNull` - Field is null or undefined
- `isNotNull` - Field has a value (not null/undefined)

---

### Bytes Field Operators

```typescript
// Equal
{ where: { avatar: { eq: new Uint8Array([1, 2, 3]) } } }

// Not equal
{ where: { avatar: { ne: new Uint8Array([4, 5, 6]) } } }

// Is null
{ where: { avatar: { isNull: true } } }

// Is not null
{ where: { avatar: { isNotNull: true } } }
```

**Allowed operators for `bytes` fields:**
- `eq` - Exact byte match
- `ne` - Byte mismatch
- `isNull` - Missing or null
- `isNotNull` - Value exists

**Prohibited operations on `bytes` fields:**
- Comparison operators (`gt`, `gte`, `lt`, `lte`)
- Membership operators (`in`, `notIn`)
- String matching (`contains`, `startsWith`, `endsWith`)
- Sorting (`orderBy`)

---

## Combining Conditions

### Implicit AND

All conditions at the root level are automatically combined with AND:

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

---

### Explicit OR

Use the `or` key for OR conditions:

```typescript
// status = 'active' OR status = 'pending'
{
  where: {
    or: [
      { status: { eq: 'active' } },
      { status: { eq: 'pending' } }
    ]
  }
}
```

The `or` key takes an array of condition objects.

A query combines root-level AND conditions with one `or` array. Each array item is a single comparison. For more complex boolean logic, split the work across multiple queries.

---

### Complex Nested (AND + OR)

Combine implicit AND with explicit OR for complex queries:

```typescript
// age >= 18 AND (role = 'admin' OR role = 'editor')
{
  where: {
    age: { gte: 18 },
    or: [
      { role: { eq: 'admin' } },
      { role: { eq: 'editor' } }
    ]
  }
}
```

```typescript
// (status = 'active' OR status = 'pending') AND priority = 'high'
{
  where: {
    priority: { eq: 'high' },
    or: [
      { status: { eq: 'active' } },
      { status: { eq: 'pending' } }
    ]
  }
}
```

---

---

## Sorting

### Sort Syntax

Sorting always uses an ordered **array** of clauses. Array order defines precedence.

```typescript
{
  orderBy: [{ created_at: 'desc' }]
}
```

```typescript
{
  orderBy: [
    { priority: 'desc' },       // Sort by priority first
    { 'profile.rank': 'asc' }   // Then by nested rank
  ]
}
```

Each clause contains exactly one field and one direction. Nested fields use dot notation (`'profile.rank'`). Duplicate fields are rejected; up to 8 clauses are allowed.

**Sort directions:**
- `'asc'` - Ascending (A-Z, 0-9, oldest first)
- `'desc'` - Descending (Z-A, 9-0, newest first)

---

### Default Order

Omitting `orderBy` sorts by immutable `created_at` ascending. This is identical to requesting `orderBy: [{ created_at: 'asc' }]`.

The unique system fields `id` and `created_at` may be requested explicitly only as the final clause. If neither is final, the server appends hidden `created_at ASC` so every result order is deterministic and stable for pagination. An explicit final `id` remains supported and does not receive a redundant hidden clause.

---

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
  after: '...'    // Opaque token from previous nextCursor
}
```

`limit` must be an integer from 1 through 10,000. Without it, a query is capped at 10,000 rows; matching more rows fails with `RESPONSE_TOO_LARGE`. Responses also fail with that code when they exceed `security.maxQueryResponseSize` in [Server Configuration](./configuration.md#security-limits). A `where` clause may contain at most 64 conditions across its AND and OR parts. Each `in` or `notIn` operand may contain up to 1,024 values.

### Flow

1. Execute initial query with `limit`.
2. Save the `nextCursor` value from the result.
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

// Load 20 more historical items into the 'items' array
await sub.ready // hasMore is false until the first page is acknowledged
if (sub.hasMore) {
  await sub.loadMore()
}
```

---

## Examples

### Form Validation

Check if a username is already taken:

```typescript
const existing = await client.store.query('users', {
  where: { username: { eq: 'alice' } }
})

const isAvailable = existing.length === 0
```

---

### Date Range Query

Get events within a date range:

```typescript
const events = await client.store.query('events', {
  where: {
    created_at: { gte: startDate, lte: endDate },
    status: { eq: 'active' }
  },
  orderBy: [{ created_at: 'desc' }],
  limit: 50
})
```

---

### Multi-Status Filter

Get tasks that are either active or pending:

```typescript
const tasks = await client.store.query('tasks', {
  where: {
    or: [
      { status: { eq: 'active' } },
      { status: { eq: 'pending' } }
    ]
  },
  orderBy: [{ priority: 'desc' }]
})
```

---

### Role-Based Query

Get users with admin or editor roles who are active:

```typescript
const users = await client.store.query('users', {
  where: {
    status: { eq: 'active' },
    or: [
      { role: { eq: 'admin' } },
      { role: { eq: 'editor' } }
    ]
  }
})
```

---

### Search by Substring

Find users whose email contains a domain:

```typescript
const users = await client.store.query('users', {
  where: {
    email: { contains: '@example.com' }
  }
})
```

---

### Exclude Deleted Items

Get all items that haven't been soft-deleted:

```typescript
const items = await client.store.query('items', {
  where: {
    deleted_at: { isNull: true }
  }
})
```

---

### Complex Business Logic

Get high-priority tasks assigned to admins or editors that are not completed:

```typescript
const tasks = await client.store.query('tasks', {
  where: {
    priority: { eq: 'high' },
    status: { ne: 'completed' },
    or: [
      { assigned_role: { eq: 'admin' } },
      { assigned_role: { eq: 'editor' } }
    ]
  },
  orderBy: [{ created_at: 'desc' }],
  limit: 100
})
```

---

## Operator Reference Table

| Operator | Type | Description | Example |
|----------|------|-------------|---------|
| `eq` | Any | Equal to | `{ status: { eq: 'active' } }` |
| `ne` | Any | Not equal to | `{ status: { ne: 'deleted' } }` |
| `gt` | Number/Date | Greater than | `{ age: { gt: 18 } }` |
| `gte` | Number/Date | Greater than or equal | `{ age: { gte: 18 } }` |
| `lt` | Number/Date | Less than | `{ age: { lt: 65 } }` |
| `lte` | Number/Date | Less than or equal | `{ age: { lte: 65 } }` |
| `contains` | String | Contains substring | `{ name: { contains: 'john' } }` |
| `startsWith` | String | Starts with prefix | `{ name: { startsWith: 'J' } }` |
| `endsWith` | String | Ends with suffix | `{ name: { endsWith: 'son' } }` |
| `in` | Any | Value in array (operand treated as set) | `{ role: { in: ['admin', 'editor'] } }` |
| `notIn` | Any | Value not in array (operand treated as set) | `{ role: { notIn: ['guest'] } }` |
| `isNull` | Any | Is null/undefined | `{ deleted_at: { isNull: true } }` |
| `isNotNull` | Any | Has a value | `{ verified_at: { isNotNull: true } }` |

---

## Best Practices

### 1. Use implicit AND for simplicity

```typescript
// Good - clean and readable
{
  where: {
    age: { gte: 18 },
    status: { eq: 'active' }
  }
}

// Avoid - unnecessary complexity
{
  where: {
    and: [
      { age: { gte: 18 } },
      { status: { eq: 'active' } }
    ]
  }
}
```

---

### 2. Prefer `in` over multiple OR conditions

```typescript
// Good - concise
{
  where: {
    status: { in: ['active', 'pending', 'review'] }
  }
}

// Avoid - verbose
{
  where: {
    or: [
      { status: { eq: 'active' } },
      { status: { eq: 'pending' } },
      { status: { eq: 'review' } }
    ]
  }
}
```

---

### 3. Always paginate large result sets

```typescript
// Good - prevents memory issues
{
  where: { status: { eq: 'active' } },
  limit: 100
}

// Risky - could return thousands of items
{
  where: { status: { eq: 'active' } }
}
```

---

### 4. Use specific queries over broad ones

```typescript
// Good - targeted query
{
  where: {
    project_id: { eq: currentProject },
    status: { eq: 'active' }
  }
}

// Avoid - fetches too much data
{
  where: {
    status: { eq: 'active' }
  }
}
```

---

## Performance Considerations

### Indexed Fields

Queries perform best on indexed fields. Common fields to index:

- Primary keys (automatically indexed)
- Foreign keys (e.g., `user_id`, `project_id`)
- Status fields (e.g., `status`, `type`)
- Timestamp fields (e.g., `created_at`, `updated_at`)

Configure indexes in your `schema.json` file.

---

### Query Complexity

Simple queries are faster than complex ones:

- **Fast**: Single field equality (`{ status: { eq: 'active' } }`)
- **Medium**: Multiple AND conditions, range queries
- **Slower**: OR conditions, string operations (`contains`, `startsWith`)

---

### Real-time Subscriptions

For real-time subscriptions, keep queries focused:

```typescript
// Good - specific subscription
client.store.subscribe('tasks', {
  where: {
    project_id: { eq: currentProject },
    status: { eq: 'active' }
  }
}, callback)

// Avoid - too broad, updates frequently
client.store.subscribe('tasks', {
  where: {
    status: { ne: 'archived' }
  }
}, callback)
```

---

## Query shape

Queries target one path and support one root-level `or` group. An `or` group cannot contain another `or`. Query expressions focus on selecting rows; aggregates such as `count`, `sum`, and `avg`, and joins, are outside the query syntax.

## Building broader views

For views that combine related records or computed values:

1. **Denormalize related data** - Store fields together when they are queried together.
2. **Run multiple queries** - Fetch related paths separately.
3. **Filter client-side** - Apply complex predicates in the application.
4. **Store computed fields** - Pre-compute values on write.

---

## Related Reference Docs

- [Docs Overview](../index.md) - ZyncBase overview and package map
- [Store API](./store.md) - How to use queries in the SDK
- [Configuration](./configuration.md) - Schema and index configuration
- [Schema](./schema.md) - Collection fields and `indexed` declarations
- [Authorization](./authorization.md) - Query condition operators in rule conditions
