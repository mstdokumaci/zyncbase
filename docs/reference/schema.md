---
title: Schema
description: Grammar and validation rules for schema.json collections, fields, constraints, relations, presence, and actions.
---

# Schema (`schema.json`)

This reference defines the supported `schema.json` grammar and its validation rules.

## Root Object

The root must be an object. `version` and `store` are required; `presence`, `actions`, and `metadata` are optional. Unknown root properties are rejected.

| Property | Type | Required | Default or behavior |
|---|---|---:|---|
| `version` | string | Yes | Semantic version with exactly three non-negative integer components, such as `1.2.0`. Version transition rules are in [Schema Migrations](./migrations.md). |
| `store` | object | Yes | Map of collection names to table definitions. |
| `presence` | object | No | User and shared presence definitions. If omitted, ZyncBase supplies the default user field `status: string`; if present, the supplied definition is authoritative. |
| `actions` | object | No | Map of action names to action definitions. Omission declares no actions. |
| `metadata` | object | No | Preserved metadata for tools and generated clients. |

### Metadata

The server preserves `metadata` and does not interpret it. Tools may reserve namespaces inside it; ZyncBase tooling reserves `metadata.zyncbase`.

The Yjs SDK reads `metadata.zyncbase.yjs`:

| Key | Value |
|---|---|
| `collections` | Maps the Yjs roles `documents`, `snapshots`, and `updates` to collection names. Omitted roles keep the SDK defaults (`yjs_documents`, `yjs_snapshots`, `yjs_updates`). The resolved names must be distinct, the collections must be namespaced, and each definition must match the `yjsStoreSchema` table: SDK-owned fields exactly (app `metadata` excepted), with no required fields beyond the fragment on the snapshot and update collections. |
| `awarenessPreset` | Awareness field mapping. `"prosemirror"` maps Tiptap/ProseMirror cursors; `presence.user` must contain the fields of `prosemirrorPresenceSchema`, including the default `yjsClientId` field. A custom `clientIdField` is app-owned and must be declared in addition. |

`zyncbase-generate` validates this configuration and emits `yjsCollections` and `yjsAwarenessPreset` for the app to pass to the provider, compactor, and awareness options. An empty Yjs configuration is ignored.

---

## Presence Schema (`presence`)

The optional `presence` key defines typed ephemeral presence fields. When present, its definition is authoritative; omit it to use the default `user.status` string field. Unknown properties are rejected.

Two tiers are supported:

| Key | Description |
|---|---|
| `presence.user` | Fields owned by each user in the namespace. |
| `presence.shared` | Fields shared across the namespace. |

### Presence Grammar

The `presence` object accepts only `user` and `shared`. Each is an optional object mapping field names to definitions. A presence `object` definition accepts only `type` and `fields`; a leaf accepts `type` and the validation constraints listed under [Field Constraints](#field-constraints). Presence supports `string`, `integer`, `number`, and `boolean`; it does not support `bytes`, arrays, `required`, indexes, references, deletion rules, or metadata.

Presence fields are optional because updates merge only the fields sent. Object nesting has no separate depth limit, but each tier supports at most 500 flat fields. When `presence` is present but a tier is omitted, that tier has no fields.

### Example: Collaborative Editor with Shared Slide

```json
{
  "version": "1.0.0",
  "store": {
    "documents": {
      "fields": {
        "title": { "type": "string" }
      }
    }
  },
  "presence": {
    "user": {
      "cursor": {
        "type": "object",
        "fields": {
          "x": { "type": "number" },
          "y": { "type": "number" }
        }
      },
      "status": { "type": "string", "enum": ["active", "idle", "away"] },
      "typing": { "type": "boolean" },
      "name":   { "type": "string", "maxLength": 64 },
      "color":  { "type": "string", "pattern": "^#[0-9a-fA-F]{6}$" }
    },
    "shared": {
      "slide":   { "type": "integer", "minimum": 0 },
      "playing": { "type": "boolean" }
    }
  }
}
```

### Authorization

Presence permissions are configured in [`authorization.json`](./authorization.md). This section defines the presence fields and their types.

## Actions Schema (`actions`)

Actions define schema-validated client-to-worker messages. The execution tier is derived from the declaration: a `returns` object declares a synchronous call; `null` or omission declares an asynchronous stream. See [Actions API](./actions.md) for call behavior.

```json
{
  "actions": {
    "player_move": {
      "params": {
        "direction": { "type": "string", "enum": ["up", "down", "left", "right"] },
        "seq": { "type": "integer", "minimum": 0 }
      },
      "required": ["direction"],
      "returns": null,
      "scope": "presence"
    },
    "checkout": {
      "params": { "cart_id": { "type": "string", "minLength": 1 } },
      "required": ["cart_id"],
      "returns": {
        "order_id": { "type": "string" },
        "remaining_coins": { "type": "integer", "minimum": 0 }
      }
    }
  }
}
```

| Property | Type | Required | Default or behavior |
|---|---|---:|---|
| `params` | object | No | Map of parameter names to field definitions; omission or `{}` means no parameters. |
| `required` | array of strings | No | Required parameter paths using dot notation. Every path must name a declared parameter. |
| `returns` | object or `null` | No | An object declares a synchronous call and defines its result fields. `null` or omission declares an asynchronous stream. |
| `scope` | string | No | `"store"` by default, or `"presence"`; selects the scope for the action call. |
| `claims` | array of strings | No | Session claim names to expose to the worker. Omission or `[]` exposes none. Names must be non-empty and unique; unmapped names are omitted from the worker context. |

Action names use the same identifier rules as collection names. Each action definition accepts only the properties in this table. Parameter and result fields use the field grammar below, except they cannot use `indexed`, `references`, `onDelete`, or `metadata`. Each parameter and result shape supports at most 500 flat fields.

---

## store

The `store` value maps collection names to table definitions. Unknown table properties are rejected.

### Table Properties

| Property | Type | Required | Default or behavior |
|---|---|---:|---|
| `fields` | object | Yes | Map of field names to field definitions. It may be empty. |
| `required` | array of strings | No | Required field paths using dot notation. Every path must resolve to a field. The reserved `users` collection cannot use this property. |
| `unique` | array of arrays of strings | No | Single-field or compound constraints over stored fields. Omission or `[]` declares none. See [Unique Constraints](#unique-constraints). |
| `namespaced` | boolean | No | `true`; records are scoped to the active namespace. `false` makes the collection global. The reserved `users` collection defaults to `false`. |
| `metadata` | object | No | Preserved metadata for tools and generated clients. |

### Field Properties

Each field definition is an object with a required `type`. Unknown properties are rejected.

| Property | Type | Valid for | Default or behavior |
|---|---|---|---|
| `type` | string | All fields | Required. See [Field Types](#field-types). |
| `indexed` | boolean | Store fields | `false`. Creates an index; references are indexed automatically. `bytes` fields cannot be indexed. |
| `references` | string | Store string fields | Target collection name. The field stores a document ID and must refer to an existing collection. |
| `onDelete` | string | Store fields | Defaults to `"restrict"` on references. It has no effect without `references`. See [References](#references-relations-between-paths) for accepted values and their effects. `"set_null"` is invalid for a required field. |
| `items` | string | Array fields | Required. One of `string`, `integer`, `number`, or `boolean`. |
| `fields` | object | Object fields | Required map of nested field definitions. |
| `metadata` | object | Store fields | Preserved metadata for tools and generated clients. |
| `enum`, `pattern`, `format`, `minLength`, `maxLength`, `minimum`, `maximum` | varies | By field type | Validation constraints. See [Field Constraints](#field-constraints). |

The schema supports at most 1024 flat store fields per collection. Nested object fields count toward this limit.

### Field Types

| Type | Value |
|---|---|
| `string` | UTF-8 string. |
| `integer` | Signed 64-bit integer. |
| `number` | Finite floating-point number. |
| `boolean` | `true` or `false`. |
| `bytes` | Raw binary data, represented by `Uint8Array` in the TypeScript SDK. Store and action fields support it; presence and array items do not. |
| `array` | Array of values whose type is set by the required `items` property. |
| `object` | Nested map of fields, defined by the required `fields` property. |

Arrays support only the four scalar `items` types listed above. They cannot contain bytes, arrays, or objects.

### Field Constraints

| Constraint | Valid types | Grammar and behavior |
|---|---|---|
| `enum` | `string`, `integer`, `number` | Non-empty array of values matching the field type. |
| `pattern` | `string` | Non-empty valid regular expression. |
| `format` | `string` | One of `email`, `uuid`, or `uri`. |
| `minLength`, `maxLength` | `string`, `bytes` | Non-negative integers. String length counts Unicode code points; byte length counts bytes. |
| `minimum`, `maximum` | `integer`, `number` | Inclusive numeric bounds. Integer bounds must be whole numbers. |

Incompatible constraints are rejected. If both lower and upper bounds are set, the lower bound cannot exceed the upper bound. For `minLength` and `maxLength`, the minimum cannot exceed the maximum. Boolean and array fields do not accept these constraints.

### Identifiers and Reserved Names

Collection and field identifiers start with an ASCII letter and contain only ASCII letters, digits, and underscores. Identifiers cannot contain `__`; names beginning with `_zync_` are reserved. Field names also cannot use the system names `id`, `namespace_id`, `owner_id`, `created_at`, or `updated_at`. The reserved `users.external_id` field is managed by ZyncBase.

> [!IMPORTANT]
### Example: Collaborative Canvas

```json
{
  "version": "1.0.0",
  "store": {
    "elements": {
      "fields": {
        "type": { "type": "string", "enum": ["rect", "circle", "text"] },
        "x": { "type": "number" },
        "y": { "type": "number" },
        "width": { "type": "number" },
        "height": { "type": "number" },
        "color": { "type": "string", "pattern": "^#[0-9a-fA-F]{6}$" }
      },
      "required": ["type", "x", "y", "width", "height"]
    }
  }
}
```

### Example: Multi-tenant Projects with Relations

```json
{
  "version": "1.0.0",
  "store": {
    "projects": {
      "fields": {
        "name": { "type": "string", "minLength": 1, "maxLength": 100 },
        "status": { "type": "string", "enum": ["active", "archived", "deleted"] },
        "createdBy": { "type": "string" }
      },
      "required": ["name", "status", "createdBy"]
    },
    "tasks": {
      "fields": {
        "title": { "type": "string", "minLength": 1 },
        "description": { "type": "string" },
        "status": { "type": "string", "enum": ["todo", "in_progress", "done"] },
        "projectId": {
          "type": "string",
          "references": "projects"
        },
        "assignedTo": { "type": "string" }
      },
      "required": ["title", "status", "projectId"]
    }
  }
}
```

### Example: Global Master Data (`namespaced: false`)

```json
{
  "version": "1.0.0",
  "store": {
    "pricing_tiers": {
      "namespaced": false,
      "fields": {
        "tier_name": { "type": "string" },
        "monthly_price": { "type": "number" },
        "features": { "type": "array", "items": "string" }
      }
    }
  }
}
```

### Unique Constraints

Tables may declare uniqueness over one field (single-field constraint) or an ordered set of fields (compound constraint) using the table-level `unique` array. Nested paths use dot notation, like `required`.

```json
{
  "version": "1.1.0",
  "store": {
    "projects": {
      "required": ["slug", "provider", "externalId"],
      "fields": {
        "slug": { "type": "string" },
        "provider": { "type": "string" },
        "externalId": { "type": "string" },
        "profile": {
          "type": "object",
          "fields": {
            "handle": { "type": "string" }
          }
        }
      },
      "unique": [
        ["slug"],
        ["provider", "externalId"],
        ["profile.handle"]
      ]
    }
  }
}
```

Each entry forms one uniqueness constraint.

Rules and behavior:

- **Namespace scoping**: Equal values may exist in different namespaces but never within the same namespace. For `"namespaced": false` tables, uniqueness is global. There is no global-uniqueness override for a namespaced table.
- **Required plus unique**: Constrained components may be `null`, and multiple records may have a `null` value. A field that must be present and unique must also be listed in `required`.
- **Case sensitivity**: String comparisons are case-sensitive.
- **Writes**: A duplicate create or update aborts the write; it never updates the other row. The write rejects with public code `UNIQUE_CONSTRAINT_VIOLATED` (`validation`, non-retryable) (see [Store API](./store.md)).
- **Migrations**: Constraint changes follow the [Schema Migrations](./migrations.md) workflow.
- **Grammar**: `unique` entries must be non-empty arrays of existing stored user-field paths; system and `bytes` fields cannot be named, fields cannot repeat within one entry, and the same field set cannot be declared twice. There is no per-field `"unique": true` alias.

### Example: The Reserved `users` Collection

The `users` collection stores identities seen by ZyncBase. It defaults to `"namespaced": false`, and `external_id` stores the authenticated or anonymous subject. You can extend it with optional custom fields:

```json
{
  "version": "1.0.0",
  "store": {
    "users": {
      "namespaced": false,
      "fields": {
        "name": { "type": "string" },
        "email": { "type": "string", "format": "email" },
        "preferences": {
          "type": "object",
          "fields": {
            "notifications": {
              "type": "object",
              "fields": {
                "email": { "type": "boolean" },
                "browser": { "type": "boolean" }
              }
            },
            "theme": { "type": "string" }
          }
        },
        "roles": {
          "type": "array",
          "items": "string"
        }
      }
    }
  }
}
```

Custom fields on `users` cannot be listed in `required` because ZyncBase creates the identity record before profile data is available. With `users.namespaced = true`, each namespace gets a separate identity record for the same external subject, and a connection uses one namespace for both store and presence.

### Nested Fields

Object fields can be nested and addressed by dot-separated paths:

```json
{
  "store": {
    "users": {
      "fields": {
        "name": { "type": "string" },
        "address": {
          "type": "object",
          "fields": {
            "street": { "type": "string" },
            "city": { "type": "string" },
            "zipCode": { "type": "string" },
            "location": {
              "type": "object",
              "fields": {
                "lat": { "type": "number" },
                "lng": { "type": "number" }
              }
            }
          }
        }
      }
    }
  }
}
```

#### Client API Usage
```typescript
await client.store.set("users.user-1", {
  name: "Alice",
  address: {
    street: "123 Main St",
    location: { lat: 37.7749, lng: -122.4194 },
  },
});

await client.store.set("users.user-1.address.location.lat", 37.8);

const users = await client.store.query("users", {
  where: { "address.location.lat": { gte: 37 } },
});
```

### Arrays

Array fields store sets of primitive values.

#### Primitive Arrays
```json
{
  "store": {
    "tasks": {
      "fields": {
        "tags": {
          "type": "array",
          "items": "string"
        }
      }
    }
  }
}
```

#### Client API Usage
```typescript
await client.store.set("tasks.task-1.tags", ["urgent", "backend"]);
```

#### Array Normalization
- Arrays are normalized to sorted unique form on write.
- Reads and query equality observe this canonical sorted unique representation.

### References (Relations Between Paths)

ZyncBase supports references between paths for relational data:

```json
{
  "store": {
    "projects": {
      "fields": {
        "name": { "type": "string" }
      }
    },
    "tasks": {
      "fields": {
        "title": { "type": "string" },
        "projectId": {
          "type": "string",
          "references": "projects",
          "onDelete": "cascade"
        }
      }
    }
  }
}
```

**Client API:**
```typescript
await client.store.set("projects.proj-1", { name: "My Project" });

await client.store.set("tasks.task-1", {
  title: "Build feature",
  projectId: "proj-1",
});

await client.store.remove("projects.proj-1");
```

The default `restrict` rule prevents deleting a referenced record. `cascade` deletes referencing records, while `set_null` clears the reference on optional fields. References never cross namespaces: a namespaced collection can reference a global collection or a record in the same namespace; a global collection can reference only global collections. Cross-namespace references fail like missing records. Create referenced records before their dependents in a batch.

`minLength` and `maxLength` on `bytes` fields count bytes.

## Null Values

| Property shape | `null` behavior |
|---|---|
| Table `required`, `unique`, and `namespaced`; action `required` and `claims`; store-leaf `indexed`, `references`, `onDelete`, and validation constraints | Treated as omitted. |
| Action `returns` | Declares an asynchronous action. |
| Store-leaf `fields` and `items` when the field type does not use them; action-leaf `items` when the type is not `array` | Accepted and ignored, including when their value is `null`. |
| Other properties | Rejected when `null`; this includes `version`, `store`, `presence`, `actions`, `fields` on tables or object fields, `params`, `scope`, `metadata`, `type`, and `items` on array fields. |

`onDelete` is parsed on every store leaf. Without `references`, it does not affect stored data.

---

## Related Reference Docs

- [Store API](./store.md)
- [Presence API](./presence.md)
- [Actions API](./actions.md)
- [Server Configuration](./configuration.md)
- [Authorization](./authorization.md)
- [Schema Migrations](./migrations.md)
