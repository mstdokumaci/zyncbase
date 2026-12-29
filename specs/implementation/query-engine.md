# Query Engine

**Drivers**: [ADR-013](../architecture/adrs.md#adr-013-query-language), [ADR-014](../architecture/adrs.md#adr-014-unified-subscription-engine), [Query Grammar](./query-grammar.md), [Cursor Pagination](./cursor-pagination.md), [Storage](./storage.md)

The query engine converts SDK query requests into a typed AST, validates them against the loaded schema, lowers storage-backed reads to SQLite SQL, and reuses the same predicate semantics for in-memory subscription filtering.

## Source Files

| File | Responsibility |
|------|----------------|
| `src/query/ast.zig` | Canonical query AST: operators, conditions, sort descriptors, predicates, filters. |
| `src/query/parser.zig` | MessagePack query decoding, schema field resolution, cursor encode/decode helpers. |
| `src/query/hasher.zig`, `src/query/hash_context.zig` | Structural query hashing/equality for subscription grouping and SQL-template reuse. |
| `src/storage_engine/filter_sql.zig` | AST-to-SQL predicate lowering and bound value ownership. |
| `src/sql/build.zig` | SELECT, namespace, cursor, and ordering SQL helpers. |
| `src/storage_engine/reader.zig` | Query execution and row decoding. |
| `src/query/eval.zig` | In-memory predicate evaluation for subscription matching. |
| `src/subscription/engine.zig` | Subscription grouping, query retention, and record-change matching. |
| `src/subscription/predicate_trie.zig` | Trie-based equality, bounded membership, and range index used by subscription matching. |
| `src/store_service.zig` | Store-facing query, subscribe, and load-more operations. |

## Important Types

| Type | Dependencies | Responsibility |
|------|--------------|----------------|
| `QueryFilter` | `FilterPredicate`, owned `SortDescriptor` slice | Full read/subscription query contract after parsing; owns the canonical order slice. |
| `FilterPredicate` | `PredicateState`, `Condition` | Logical predicate tree for SQL lowering and in-memory evaluation. |
| `Condition` | `Operator`, typed operands | One field/operator/value comparison. |
| `SortDescriptor` | schema field index, direction | Minimal sort identity; descriptor slices are canonical, non-empty, and end with a unique required system field. |
| `Cursor` | ordered owned values | Cursor values in canonical sort order; the last value is normally integer `created_at`, or document ID for an explicit final `id` sort. |
| `ParserError` | wire/schema validation | Internal parser failure set mapped through public error taxonomy. |
| `RenderedPredicate` | SQL fragment, bound values | Result of lowering AST predicates for SQLite. |
| `SubscriptionEngine` | `QueryFilter`, `RecordChange` | Keeps active queries and evaluates committed changes. |
| `PredicateTrie` | normalized `Condition` keys | Indexes AND equality, bounded IN membership, and 1D range conditions so committed changes can prune candidate subscriptions before residual evaluation. |
| `CursorResult` | records, next cursor | Store-service result for paginated reads. |

## Responsibilities

- Decode wire query tuples into typed operators and operands.
- Validate table/field names, operator compatibility, sort clauses (1..8, unique, sortable types, unique system fields final), and cursor shape.
- Canonicalize every parsed order to a non-empty descriptor slice ending with `created_at`, unless an explicit final `id` is already total.
- Preserve one semantic model for storage reads and subscription filtering.
- Generate stable multi-clause ordering and lexicographic, null-safe cursor predicates for paginated reads.
- Apply authorization predicates before storage execution.
- Retain subscription queries in a form that can be evaluated against committed changes.

## Query Flow

1. `MessageHandler` extracts the wire request and requires a ready store scope.
2. Authorization builds an optional read predicate for the current session.
3. `parser.zig` parses the requested filter/sort/limit/cursor into `QueryFilter`.
4. `store_service.zig` passes the filter and auth predicate to storage.
5. Storage lowers predicates through `filter_sql.zig` and executes the SELECT.
6. Results are encoded by `wire.encodeQuery`.
7. Subscriptions retain the parsed query and use `eval.zig` for committed changes.

## Evaluation Semantics

SQL lowering (`filter_sql.zig`) and in-memory evaluation (`eval.zig`) implement the same rules, so a subscription snapshot and its deltas select the same rows.

- **NULL fields.** A field that is NULL (or absent from the record) matches only `isNull`. Every other operator, `ne` and non-empty `notIn` included, evaluates to false — SQL's three-valued comparison, where `NULL != x` is not true. An empty `notIn` list is the exception: normalization removes `notIn([])` as trivially true, so the resulting filter includes rows with NULL fields. `Operator.compare` applies this rule to both sides of every in-memory comparison, which authorization's RAM checks share ([Authorization Condition Grammar](../../docs/reference/authorization.md#condition-grammar)).
- **NULL operands.** The parser rejects a `null` operand (`NullOperandUnsupported`); `isNull` / `isNotNull` are the only way to test for NULL.
- **Array equality.** Arrays are stored as JSONB in sorted-set form, and an array `eq` / `ne` operand is parsed into the same form and bound through `jsonb(?)`, so SQL compares like for like.

### Client Evaluation

The SDK evaluates the same rules for its optimistic overlay (ADR-018): `sdk/typescript/client/src/filter_eval.ts` decides whether a locally changed record belongs in a view. A filter matches when every `conditions` entry holds and, when `orConditions` is present, at least one of them holds.

| Operator | Holds when the field is non-null and… |
|---|---|
| `eq` / `ne` | equal / not equal, exactly: text is case-sensitive, numbers compare by value (`0` equals `-0`), arrays compare as sorted sets |
| `gt` / `gte` / `lt` / `lte` | ordered: numbers numerically, text by UTF-8 bytes, booleans `false < true`, document ids in packed order (short ids before UUIDv7) |
| `startsWith` / `endsWith` / `contains` on text | the substring test holds after folding ASCII `A`–`Z` only; other letters compare exactly; an empty operand matches |
| `contains` on an array | the array has an element exactly equal to the operand |
| `in` / `notIn` | the value is / is not a member; `in []` holds for no row and `notIn []` for every row, NULL included |
| `isNull` / `isNotNull` | the field is / is not NULL or absent (no non-null requirement) |

The vectors in `sdk/typescript/client/src/filter_eval.vectors.ts` are the conformance suite: `filter_eval.test.ts` runs them against the evaluator, and the e2e suite `tests/e2e/src/test-filter-conformance.ts` runs them against a live server's snapshot (SQL) and delta (in-memory) paths.

## Invariants

- Query grammar is owned by [Query Grammar](./query-grammar.md); do not duplicate operator catalogs here.
- SQL lowering and in-memory filtering must agree for every supported operator.
- Cursor tokens are bound to the collection and the canonical order; mismatched table, order, value count, type, or nullability is rejected deterministically.
- Generated SQL must not depend on cursor values (only on schema, canonical descriptors, requiredness, and predicate/cursor/limit presence), so structural statement-cache reuse holds across pages.
- Statement-cache structural hashes include the table index, ordered descriptors, and cursor presence, but exclude cursor values so only identical SQL templates can share a prepared statement.
- Namespace filters and authorization predicates must be applied before returning records.
- Subscription matching uses committed record changes only; speculative writes must not be broadcast.
- Parser/internal errors map through [Error Taxonomy](./error-taxonomy.md).

## Performance Contract

| Property | Value | Notes |
|----------|-------|-------|
| Batch write ops limit | 500 | Maximum operations in a single `StoreBatch` call. |
| Cursor overfetch | +1 row | `LIMIT` is overfetched by 1 for accurate `hasMore` detection. |
| Subscription condition matching | Predicate trie + residual evaluation | AND equality branches and bounded IN (up to 128 items) and 1D scalar range boundaries are indexed; OR clauses, NE, NOT IN, string operators, and oversized IN lists are evaluated through the query evaluator. |
| Default query limit | None, capped at 10000 rows | A query without `limit` that matches more than 10000 rows returns `RESPONSE_TOO_LARGE`; it has no cursor to page with. |
| Max query `limit` | 10000 | `limit` must be an integer in 1..10000; `null` means no limit. Out of range is `INVALID_MESSAGE`; page larger sets with `after`. |
| Max filter conditions | 64 | Client `conditions` plus `orConditions`. Authorization guards are merged after parsing and do not count. Over the cap is `MESSAGE_TOO_LARGE`. |
| Max `in` / `notIn` items | 1024 | Per operand, for read filters and write preconditions. Over the cap is `MESSAGE_TOO_LARGE`. |
| Max query response size | 8 MiB (`security.maxQueryResponseSize`) | Applies to the encoded response frame for query, subscribe snapshot, and load-more. |

**Overflow policy**: Batch operations exceeding 500 ops return `BATCH_TOO_LARGE`. Every query runs with a SQL `LIMIT` (the client's, or 10000 without one) plus one row of overfetch, so SQLite stops early. While reading, the reader sums the text and binary bytes of the rows; once that sum exceeds `security.maxQueryResponseSize` it stops and returns `RESPONSE_TOO_LARGE` without materializing the rest. Those bytes are always part of the encoded frame, so this never rejects a response that would fit; the check on the encoded frame stays authoritative. In every case the connection stays open so the client can retry with a smaller `limit`.

A subscribe whose initial snapshot fails (`RESPONSE_TOO_LARGE` or a query error) is unregistered on the reader thread, so it sends no further deltas. A failed load-more keeps its subscription.

## Related Specifications

- [Query Grammar](./query-grammar.md)
- [Cursor Pagination](./cursor-pagination.md)
- [Storage](./storage.md)
- [TypeScript SDK](./typescript-sdk.md)
