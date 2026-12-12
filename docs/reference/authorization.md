---
title: Authorization
description: Declarative JSON rule grammar, context variables, and evaluation defaults for authorization.json.
---

# Authorization (`authorization.json`)

This document defines the JSON rule grammar and the values available to those rules.

Related contracts: [Server Configuration](./configuration.md), [Store API](./store.md), [Presence API](./presence.md), [Actions API](./actions.md), and [Query Language](./query-language.md).

## File and Root Shape

The root is an object with required `namespaces` and `store` arrays and an optional `actions` array. Each array may be empty. Unknown properties on the root and rule objects are rejected.

```json
{
  "namespaces": [],
  "store": [],
  "actions": []
}
```

If the `authorization` property is omitted from `zyncbase-config.json`, ZyncBase uses the [playground rules](#playground-default). If a configured `authorization.json` path is missing, startup fails.

## Rule Objects

### Namespace Rules

Each entry in `namespaces` requires `pattern`, `storeFilter`, `presenceRead`, and `presenceWrite`. `presenceSharedWrite` is optional and defaults to the value of `presenceWrite`; it is required when `presenceWrite` uses `$value`.

| Property | Type | Purpose |
|---|---|---|
| `pattern` | string | Matches a namespace by colon-separated segments. Each segment is a literal, `*`, or a capture such as `{tenant_id}`. `*` matches one segment; a capture stores that segment under its name. |
| `storeFilter` | condition | Allows or denies selecting this namespace for store access. |
| `presenceRead` | condition | Allows or denies selecting the namespace and subscribing to its presence. |
| `presenceWrite` | condition | Controls user-presence updates. |
| `presenceSharedWrite` | condition | Controls shared-presence updates. Defaults to `presenceWrite`. |

Namespace rules are checked in array order. The first matching pattern applies. A pattern must match the namespace's full segment count.

Each namespace segment must be non-empty. A capture consumes one non-empty segment; the text inside braces becomes the `$namespace` field name. Capture names must be non-empty and unique within a pattern.

### Store Rules

Each entry in `store` requires all three properties:

| Property | Type | Purpose |
|---|---|---|
| `collection` | string | Collection name, or `"*"` as the fallback rule. |
| `read` | condition | Controls queries and subscriptions. |
| `write` | condition | Controls creates, updates, removals, and batches. |

An exact collection rule takes precedence over `"*"`. Define at most one wildcard rule.
Each named collection must exist in `schema.json`.

### Action Rules

Each entry in `actions` requires all three properties:

| Property | Type | Purpose |
|---|---|---|
| `action` | string | Action name, or `"*"` as the fallback rule. |
| `invoke` | condition | Controls client calls. `$value` contains the action parameters. |
| `register` | condition | Controls worker registration. |

An exact action rule takes precedence over `"*"`. Define at most one wildcard rule. Each named action must exist in `schema.json`. Grant `register` only to trusted backend identities because a registered worker receives action parameters and replies on the action's behalf.

## Condition Grammar

A condition has one of these forms:

```text
Condition = true | false
          | { "and": [Condition, ...] }
          | { "or": [Condition, ...] }
          | { ContextVariable: Comparison }

Comparison = { BinaryOperator: Operand }
           | "isNull"
           | "isNotNull"

BinaryOperator = eq | ne | gt | gte | lt | lte | in | notIn
               | contains | startsWith | endsWith

Operand = string | number | boolean | [same-type scalar, ...]
```

Every condition object has exactly one key. A comparison object also has exactly one operator. A logical group must contain at least one condition; an empty `and` or `or` is rejected. Use `true` or `false` for a constant result.

Binary comparisons use a nested operator object:

```json
{ "$session.role": { "eq": "admin" } }
```

`isNull` and `isNotNull` use the operator name as the value:

```json
{ "$doc.deleted_at": "isNull" }
```

`null`, objects, nested arrays, and arrays that mix JSON scalar types are not valid operands. A string beginning with `$` is a context variable reference. See [Query Language](./query-language.md) for operator behavior and value type compatibility.

## Context Variables

| Variable | Value |
|---|---|
| `$session.userId` | The current user's ZyncBase identity. |
| `$session.externalId` | The subject from the validated identity token. |
| `$session.isService` | `true` when the session came from a service token signed by your backend. No user token can produce it, whatever claims it carries. |
| `$session.isAnonymous` | `true` when the session came from anonymous authentication. |
| `$session.<name>` | A claim projected by `authentication.session.claims` in [Server Configuration](./configuration.md). |
| `$namespace.<name>` | A capture from the matching namespace pattern. |
| `$path.table` | The collection name for store rules. |
| `$value.<path>` | An incoming store set, presence update, or action parameter value, where that rule supports a payload. |
| `$doc.<path>` | A store record field. On create it refers to the candidate record; on update or removal it refers to the existing record. |

| Rule property | Available variables |
|---|---|
| `storeFilter`, `presenceRead` | `$session`, `$namespace` |
| `presenceWrite`, `presenceSharedWrite` | `$session`, `$namespace`, `$value` |
| `store.read` | `$session`, `$namespace`, `$path.table`, `$doc` |
| `store.write` | `$session`, `$namespace`, `$path.table`, `$value`, `$doc` |
| `actions.invoke` | `$session`, `$namespace`, `$value` |
| `actions.register` | `$session`, `$namespace` |

A variable must name something that can resolve:

- `$session.<name>` is `userId`, `externalId`, `isService`, `isAnonymous`, or a name mapped in `authentication.session.claims`.
- `$namespace.<name>` is a capture in the rule's own pattern for namespace rules, or in any pattern for store and action rules.
- `$path` has only `table`.
- `$value.<path>` is a field of the rule's payload: collection fields for `store.write`, user presence fields for `presenceWrite`, shared presence fields for `presenceSharedWrite`, and parameters for `actions.invoke`.
- `$doc.<path>` is a field of the collection and appears only on the left of a comparison.

A wildcard rule must satisfy these for every collection or action. Startup fails on a rule that breaks them or uses a variable outside its property's row.

`$value` is not available for removals or increments. A store write rule that uses `$value` rejects increments because the result is not known when the rule is checked. Use the field's `minimum`, `maximum`, or a write precondition for increment limits; see [Schema](./schema.md) and [Store API](./store.md).

For store reads, `$doc` adds a filter to the returned rows. An absent value resolves as null: `isNull` matches it, `isNotNull` does not, and binary comparisons fail except for empty `notIn`, which matches every value. A condition that cannot be evaluated in its rule context denies the operation or excludes the row.

## Example

```json
{
  "namespaces": [
    {
      "pattern": "tenant:{tenant_id}",
      "storeFilter": { "$session.tenant_id": { "eq": "$namespace.tenant_id" } },
      "presenceRead": { "$session.tenant_id": { "eq": "$namespace.tenant_id" } },
      "presenceWrite": { "$session.role": { "in": ["admin", "editor"] } }
    }
  ],
  "store": [
    {
      "collection": "tasks",
      "read": true,
      "write": {
        "or": [
          { "$session.role": { "eq": "admin" } },
          { "$doc.owner_id": { "eq": "$session.userId" } }
        ]
      }
    },
    { "collection": "audit_logs", "read": { "$session.role": { "eq": "admin" } }, "write": false },
    { "collection": "*", "read": false, "write": false }
  ],
  "actions": [
    {
      "action": "checkout",
      "invoke": { "$session.role": { "eq": "member" } },
      "register": { "$session.role": { "eq": "worker" } }
    },
    { "action": "*", "invoke": false, "register": false }
  ]
}
```

Rules fail closed. Use a wildcard rule when unmatched collection or action names need an explicit policy.

## Playground Default

When `authorization` is omitted from server configuration, the built-in rules allow store reads, allow writes to records owned by the current user, allow presence reads and writes in the `public` namespace, and allow action calls while denying worker registration.

## Claims

Complex permission calculations happen in the identity provider or application auth layer. Map trusted JWT claims to `$session` fields with `authentication.session.claims`, then use those fields in conditions. ZyncBase evaluates the rules against the verified claims and the current request; it does not perform membership-table joins or external service calls.

```json
{
  "sub": "user_123",
  "org_id": "acme",
  "role": "editor",
  "read_projects": ["docs", "wiki"],
  "write_projects": ["docs"]
}
```

For example, map `org_id` to `$session.org_id`, then use `$namespace.org_id` or `$doc.project_id` to scope access.
