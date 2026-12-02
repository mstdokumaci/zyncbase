# Query Grammar and SQL Translation

**Drivers**: [ADR-009](../architecture/adrs.md#adr-009-integer-routing-architecture), [ADR-013](../architecture/adrs.md#adr-013-query-language), [Cursor Pagination](./cursor-pagination.md), [Storage](./storage.md)

This document specifies the pipeline that parses wire-encoded query tuples, normalizes them into an Abstract Syntax Tree (AST), and lowers them to parameterized SQLite statements.

---

## Source Files

| File | Responsibility |
|------|----------------|
| `src/query/ast.zig` | Defines Zig AST representation for query filters, sort descriptors, and operators. |
| `src/query/parser.zig` | Deserializes MessagePack tuples into query ASTs, validating fields against schemas. |
| `src/query/hasher.zig`, `src/query/hash_context.zig` | Structural hashing/equality for parsed query filters and conditions. |
| `src/query/eval.zig` | Evaluates AST predicates in-memory (used by authorization and sub engines). |
| `src/storage_engine/filter_sql.zig` | Lowers query predicates to SQLite parameterized `WHERE` clauses. |
| `src/storage_engine/reader.zig` | Prepares and binds SQLite query statements, executing pagination and queries. |

## Important Types

| Type | Dependencies | Responsibility |
|------|--------------|----------------|
| `QueryFilter` | `FilterPredicate`, owned `SortDescriptor` slice | Complete query descriptor mapping filter bounds and canonical order options. |
| `FilterPredicate` | `Condition` arrays, `PredicateState` | Combines AND groups and at most one OR group, tracking simplified match states. |
| `Condition` | field schema index, `Operator`, value | Individual condition tuple (field index, operator, typed operand). |
| `SortDescriptor` | field schema index, direction | Minimal sort identity (`field_index`, `desc`); field types are derived from schema metadata at use sites. |
| `Operator` | enum | Supported relational operators (e.g. `eq`, `contains`, `in`, `isNull`). |

---

## Wire Encoding Protocol

Queries use compact integer tuples on the wire to minimize message size.

### Operator Codes

| Code | Operator | Code | Operator | Code | Operator |
|:---:|:---|:---:|:---|:---:|:---|
| **0** | `eq` | **5** | `lte` | **10** | `notIn` |
| **1** | `ne` | **6** | `contains` | **11** | `isNull` |
| **2** | `gt` | **7** | `startsWith` | **12** | `isNotNull` |
| **3** | `lt` | **8** | `endsWith` | | |
| **4** | `gte` | **9** | `in` | | |

### Positional Tuple Forms

- **Condition Tuple**: `[field_index: int, op: int, value: any]`. Value is omitted (size 2 array) for `isNull` / `isNotNull`.
- **Sort Tuple**: `[field_index: int, desc: int]` where `desc` is `0` (ascending) or `1` (descending).
- **Sort Clause Array**: `orderBy` is an ordered array of sort tuples. Array order defines precedence; 1 through 8 client clauses are accepted.

### Sort Validation Rules

The Zig parser is authoritative (wire clients are untrusted):

| Input | Result |
|:---|:---|
| `orderBy` omitted | Canonical `[created_at ASC]` |
| 0 or more than 8 clauses | `InvalidSortFormat` |
| Malformed tuple, unknown field, invalid direction flag | `InvalidSortFormat` / `InvalidFieldName` |
| Duplicate field across clauses | `InvalidSortFormat` |
| Array-typed or bytes-typed sort field | `UnsupportedSortFieldType` (`INVALID_MESSAGE`) |
| Unique system field (`id` or `created_at`) in any position except the final clause | `InvalidSortFormat` |

### Canonical Internal Order

After parsing every `QueryFilter` owns a non-empty descriptor slice ending with a unique required system field. Non-unique explicit orders receive hidden `created_at ASC`; explicit final `id` or `created_at` is already total:

```text
[]                                  -> [created_at ASC]
[priority DESC]                     -> [priority DESC, created_at ASC]
[priority DESC, created_at DESC]    -> [priority DESC, created_at DESC]
[priority DESC, id DESC]            -> [priority DESC, id DESC]
```

Canonicalization makes logically equivalent requests share subscription groups and prepared statements.

---

## SDK-to-Wire Transformation Examples

| SDK Input Example | Wire Output Representation | Mapped Indexes & Operators |
|:---|:---|:---|
| `{ age: { gte: 18 }, status: { eq: 'active' } }` | `[[3, 4, 18], [4, 0, "active"]]` | `age = index 3`, `status = index 4` |
| `{ priority: { eq: 'high' }, or: [ { status: { eq: 'active' } }, { status: { eq: 'pending' } } ] }` | `[[[2, 0, "high"]], [[4, 0, "active"], [4, 0, "pending"]]]` (conditions, orConditions slots) | `priority = index 2`, `status = index 4` |
| `{ deleted_at: { isNull: true } }` | `[[[5, 11]], []]` (conditions, orConditions slots) | `deleted_at = index 5` |
| `{ role: { in: ['admin', 'editor'] } }` | `[[[6, 9, ["admin", "editor"]]], []]` (conditions, orConditions slots) | `role = index 6` |
| `{ address: { city: { eq: 'NYC' } } }` | `[[[7, 0, "NYC"]], []]` (conditions, orConditions slots) | Flat column: `address__city = index 7` |
| `{ orderBy: [{ priority: 'asc' }, { created_at: 'desc' }], limit: 50, after: '...' }` | `[[[2, 0], [8, 1]], 50, "..."]` (orderBy, limit, after slots) | `priority = index 2`, `created_at = index 8` |

### Full Wire Message Layout (`StoreQuery`)

```json
[20, 6, 0, [[3, 4, 18], [4, 0, "active"]], [[6, 0, "admin"], [6, 0, "editor"]], [[2, 0], [8, 1]], 50, "eyJpZCI6..."]
```

`20` is the numeric wire ID for `StoreQuery` from the [Message Type Registry](./wire-protocol.md#message-type-registry); `6` is the request `id`. The remaining eight positions are `table_index`, `conditions`, `orConditions`, `orderBy`, `limit`, and `after`; absent `orderBy`/`limit`/`after` are `nil`.

---

## Flattening & Storage Invariants

- **Nested Objects**: Client-facing nested JSON keys are flattened using `__` delimiters. SQLite query logic runs against flat column representations (e.g., `address__city`), avoiding SQLite dynamic JSON extractors (`json_extract`) on the query path.
- **Prepared Statements**: All inputs must be bound to parameterized queries (`?`). User inputs are never concatenated directly into SQL strings.

---

## SQLite Operator Translation

The AST conditions map directly to SQLite query clauses and parameters during translation in `src/storage_engine/filter_sql.zig`:

### Scalar Fields

| AST Operator | SQLite WHERE Clause Fragment |
|--------------|------------------------------|
| `eq`         | `column_name = ?` |
| `ne`         | `column_name != ?` |
| `gt`         | `column_name > ?` |
| `lt`         | `column_name < ?` |
| `gte`        | `column_name >= ?` |
| `lte`        | `column_name <= ?` |
| `startsWith` | `column_name LIKE ? || '%'` |
| `endsWith`   | `column_name LIKE '%' || ?` |
| `contains`   | `column_name LIKE '%' || ? || '%' ESCAPE '\'` |
| `in`         | `column_name IN (?, ?, ...)` |
| `notIn`      | `column_name NOT IN (?, ?, ...)` |
| `isNull`     | `column_name IS NULL` |
| `isNotNull`  | `column_name IS NOT NULL` |

### Array Columns

Array columns use JSONB storage. The SQL renderer handles membership with `json_each` and compares equality against the stored encoding:

| AST Operator | Action on Array Field | SQLite Subquery / Clause Mapping |
|----------|-----------------------|----------------------------------|
| `contains`| Array contains element | `EXISTS (SELECT 1 FROM json_each(column_name) WHERE value = ?)` |
| `eq`     | Encoded array equality | `column_name = ?` |
| `isNull` | Undefined/Missing array | `column_name IS NULL` |
| `isNotNull`| Exists | `column_name IS NOT NULL` |

### Bytes Fields

Bytes fields (`BLOB`) support exact equality and nullability operators:

| AST Operator | SQLite WHERE Clause Fragment |
|--------------|------------------------------|
| `eq`         | `column_name = ?` |
| `ne`         | `column_name != ?` |
| `isNull`     | `column_name IS NULL` |
| `isNotNull`  | `column_name IS NOT NULL` |

Relational ordering (`gt`, `gte`, `lt`, `lte`), membership (`in`, `notIn`), string pattern matching (`contains`, `startsWith`, `endsWith`), and sorting (`orderBy`) are prohibited for `bytes` fields.

---

## Write Preconditions

Conditional writes use the same condition tuples as read filters, parsed by `parseWritePrecondition` and rendered by the same `filter_sql.renderAndClause` (ADR-023).

| Rule | Behavior |
|------|----------|
| Shape | Fixed two-element tuple `[conditions, orConditions]`; each slot is a condition array or `nil` when absent. |
| Arity | Exactly two elements; `orderBy`, `limit`, and `after` have no slot. |
| OR group | At most one flat OR group, identical to read queries. |
| Limit | At most 32 conditions across AND and OR. |
| Empty | Rejected: a precondition must contain at least one condition. |
| Always true | Rejected after normalization; a conditional write must be a real condition. |
| Evaluation | Against the existing row, inside the writer transaction. `UPDATE ... SET x=? WHERE x=?` sees the pre-update value. |
| Authorization | Rendered as a separate SQL fragment. The writer classifies auth before the client predicate so `if` cannot be a value oracle. |

`isNull`, `isNotNull`, comparison, membership, array, text, and byte operators are all available under the same per-field-type rules as reads.

## Predicate Normalization Rules

Filters are simplified prior to execution based on logical invariants:

| Condition Pattern | Normalized Form |
|:---|:---|
| `field IN []` | `match_none` |
| `field NOT IN []` | `match_all` |
| `match_none` in AND group | Entire filter simplified to `match_none` |
| `match_all` in AND group | Discarded from evaluation |
| `match_all` in OR group | OR group simplified to `match_all` |
| `match_none` in OR group | Discarded from evaluation |

- **Logical Order**: AND group and OR group are joined as `AND`: `conditions AND (or_conditions[0] OR or_conditions[1]...)`.

---

## Related Specifications

- [Cursor Pagination](./cursor-pagination.md)
- [Storage](./storage.md)
- [Schema Grammar](./schema-grammar.md)
