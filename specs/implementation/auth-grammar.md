# Authorization Parsing and Evaluation

Rule syntax, variables, and defaults live in [API Authorization](../../docs/reference/authorization.md). This document maps parsing and evaluation to the implementation.

## Source Files

| File | Responsibility |
|------|----------------|
| `src/authorization/types.zig` | Defines AST nodes, variable tokens, operators, and rule configurations. |
| `src/authorization/parse.zig` | Validates AST schema typing, operator validity, and path formats. `validateConfig` walks every condition and rejects variables that are unavailable in their property or cannot resolve against the schema, namespace captures, and the session claims mapping passed in `LoadOptions`. |
| `src/authorization/doc_predicate.zig` | Lowers `$doc` comparisons into storage engine filters. |

## Important Types

| Type | Dependencies | Responsibility |
|------|--------------|----------------|
| `Condition` | `Expression`, `LogicalGroup`, boolean | Abstract node representing an auth check. |
| `Expression` | left/right variable references, operator | Relational comparison (e.g. `LHS Operator RHS`). |
| `LogicalGroup` | conditions list, `LogicalOp` | Logical grouping (`and` or `or`). |
| `Context` | `Session`, `NamespaceState`, payload bytes | Evaluator context wrapper for variables. |

---

## Evaluation Flow

The loader parses rule conditions into a typed predicate tree and validates variable paths before the server accepts requests. Runtime evaluation is covered in [Authorization Runtime](./auth-system.md). Conditions that depend on a stored row are lowered to the flat predicate format used by the query engine; they do not trigger a separate lookup.

## Related Specifications

- [API Authorization](../../docs/reference/authorization.md)
- [Authorization System](./auth-system.md)
- [Security](./security.md)
