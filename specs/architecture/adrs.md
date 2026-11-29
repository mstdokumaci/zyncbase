# Architecture Decision Records

## ADR-001: Zig as the Implementation Language

ZyncBase requires maximum throughput, predictable latency under all load conditions, and native multi-threading — none of which can be achieved in runtimes with garbage collectors.

**Decision**: Use Zig as the primary implementation language for the core engine.

**Rationale**:
- **No GC**: Compiled to native code with no garbage collector. Zero GC pauses means deterministic sub-millisecond latency regardless of heap pressure.
- **Native multi-threading**: Direct OS thread model maps one-to-one onto CPU cores. No green threads, no runtime scheduler overhead.
- **Manual memory control**: Specialized allocators (Arena, Pool) enable predictable allocation patterns and zero-cost abstractions at hot paths.
- **Single binary**: Statically linked output under 15MB with no runtime dependencies. Deployment is a file copy.
- **C/C++ interop**: Zero-cost FFI enables direct integration with uWebSockets, SQLite, and other battle-tested C/C++ libraries without wrapper overhead.

**Consequences**:
- Best-in-class throughput and tail latency on server hardware.
- Single binary deployment with no external dependency management.
- Manual memory management requires address sanitizer and thread sanitizer discipline to verify correctness.

**Principles**: P-RTF, P-PPF

---

## ADR-002: Vertical Scaling as the Scaling Strategy

The foundational question for any database is: how does it grow? Answering it drives every storage, threading, and consistency decision that follows.

**Decision**: ZyncBase scales exclusively by using all CPU cores on a single node. Horizontal scaling — clustering, replication, distributed state — is out of scope.

**Rationale**:
- The overwhelming majority of collaborative applications never reach 100,000 concurrent users per server — the level achievable on a single well-configured node.
- A single server provides **total write ordering for free**. There is no need for vector clocks, consensus protocols, or merge strategies. This property is load-bearing for the conflict resolution model.
- Eliminating distributed state avoids the performance overhead of Raft/Paxos and the operational complexity of multi-node deployments.
- A vertically-scaled single-node architecture makes SQLite viable as the storage engine — something impossible in a multi-writer distributed system.

**Consequences**:
- Best-in-class single-node performance with minimal operational surface area.
- Hard upper limit of approximately 100,000 concurrent users per node.
- Applications that genuinely outgrow a single node require external routing; ZyncBase does not provide this.

**Principles**: P-PPF, P-SHF, P-VSF

---

## ADR-003: Configuration-First Design (Zero-Zig)

A real-time database should not require systems programming expertise to deploy or operate. The target audience is TypeScript/JavaScript developers, not Zig programmers.

**Decision**: All ZyncBase behavior is controlled through JSON configuration files. No knowledge of Zig is required to deploy, configure, or operate the server. The three configuration files are:

- **`config.json`** — server settings: networking, logging, resource limits.
- **`schema.json`** — collection schemas, field types, and presence field definitions.
- **`authorization.json`** — declarative access control rules.

**Rationale**:
- Infrastructure tools like Nginx and PostgreSQL demonstrate that configuration-driven systems can be both powerful and approachable. You edit config, not source code.
- Keeping application logic out of the Zig core preserves a clean boundary: ZyncBase is a configurable engine, not an embeddable library.
- JSON configuration is version-controlled, diffable, and auditable by anyone on the team.

The trade-off is deliberate: what JSON cannot express, ZyncBase deliberately does not support at the configuration layer. Authorization logic that requires joins or dynamic computation must be encoded in trusted identity claims before reaching the server.

**Consequences**:
- Zero compilation step; instant setup from a pre-built binary.
- Applications that exceed the expressiveness of JSON configuration handle the excess in their own layer, not inside ZyncBase.

**Principles**: P-SHF, P-TSF, P-DES

---

## ADR-004: Performance Targets

These metrics are binding architectural constraints for ZyncBase, not aspirational benchmarks. Any design decision that cannot be achieved within these bounds is redesigned or deferred.

**Decision**: Enforce the following hard targets:

| Metric | Target | Measurement |
| :--- | :--- | :--- |
| Concurrent connections | 100,000+ | Sustained |
| Requests/second | 200,000+ | Mixed workload |
| Latency (p50) | < 1ms | In-memory ops |
| Latency (p99) | < 10ms | Including disk |
| Memory per connection | < 1KB | Excluding buffers |
| Binary size | < 15MB | Stripped |
| Cold start time | < 100ms | To ready state |

**Principles**: P-PPF, P-VSF

---

## ADR-005: SQLite as the Storage Engine

ZyncBase needs zero-infrastructure ACID persistence that is operationally simple, deployable as a single file, and capable of saturating all CPU cores on a single machine.

**Decision**: SQLite is the sole persistent store, configured exclusively in WAL (Write-Ahead Logging) mode. No other storage backends or adapters are supported.

### Why SQLite

- Zero configuration: embedded, single-file, no external server required.
- Full ACID guarantees with a 20+ year production track record.
- Operational simplicity: backup is a file copy; disaster recovery is immediate.
- Built-in FTS5 extension for full-text indexing without external search engines.
- On a single machine, SQLite saturates disk I/O before it saturates CPU — exactly the profile needed for vertical scaling.

### WAL Mode is Mandatory

WAL mode is not a tuning option — it is what "using SQLite in a concurrent system" means. In the default rollback journal mode, any write blocks all readers. In WAL mode, multiple readers operate concurrently alongside a single writer. This property makes the multi-threaded core engine viable (ADR-006).

WAL mode implications:
- Multiple readers can serve queries in parallel while the writer thread commits — the reader pool (one connection per CPU core) is fully active under write load.
- Write throughput is improved through sequential I/O patterns.
- Writes are serialized through a single writer thread; throughput is achieved through batching, not write parallelism.

No other storage backends will be added. The Zero-Zig deployment model (ADR-003) requires zero infrastructure dependencies; adding Postgres or Redis support would contradict this constraint.

**Consequences**:
- Zero-infrastructure deployment — the database is a file.
- No horizontal scaling for storage — a direct consequence of the vertical-scaling-only strategy (ADR-002).

**Principles**: P-SHF, P-PRC, P-PPF, P-SOT

---

## ADR-006: Deterministic Thread Budget Architecture
A single uWebSockets reactor cannot use the network and fanout capacity available on modern server hardware. Configuration-driven thread counts introduce performance cliffs and support burden from misconfiguration.
**Decision**: The engine runs up to four uWebSockets network reactors (`min(cpu_count, 4)`) plus five deterministic worker domains computed from CPU core count using a hardcoded formula. The server refuses to start on machines with fewer than 2 CPU cores. There are no configuration overrides for thread counts. Each connection is owned by one reactor; background worker domains may encode outbound messages, but sends are performed only by the connection's owning reactor and cross-thread delivery goes through per-loop `SendQueue` queues.
### Minimum Hardware Requirement
The server requires at least 2 CPU cores. This is a hard constraint enforced at startup. Machines with fewer cores cannot run ZyncBase. At 2 cores the logical topology runs seven threads: two reactors, writer, checkpoint, presence, one reader, and one notification worker. Small hosts are oversubscribed; every supported host runs `min(cpu_count, 4)` reactors.
### Thread Budget Formula
```
if cpu_count < 2 → server refuses to start
fixed:
  event_loops = min(cpu_count, 4)
  writer      = 1
  checkpoint  = 1
  presence    = 1
variable:
  fixed_used   = event_loops + writer + checkpoint + presence
  remaining    = max(cpu_count, fixed_used + 2) - fixed_used
  readers      = min(4, max(1, remaining / 2))
  notification = max(1, remaining - readers)
```
### Threading Topology
| CPU Cores | Event Loops | Writer | Checkpoint | Presence | Readers | Notification | Total |
|-----------|-------------|--------|------------|----------|---------|--------------|-------|
| 2         | 2           | 1      | 1          | 1        | 1       | 1            | 7     |
| 3         | 3           | 1      | 1          | 1        | 1       | 1            | 8     |
| 4         | 4           | 1      | 1          | 1        | 1       | 1            | 9     |
| 8         | 4           | 1      | 1          | 1        | 1       | 1            | 9     |
| 12        | 4           | 1      | 1          | 1        | 2       | 3            | 12    |
| 16        | 4           | 1      | 1          | 1        | 4       | 5            | 16    |
| 32        | 4           | 1      | 1          | 1        | 4       | 21           | 32    |
**Event loop threads** — run the uWebSockets reactors, handle WebSocket I/O for their connection shard, dispatch messages, and drain their own `SendQueue` to call `Connection.send()`. Must never block. Main runs loop 0; spawned threads run loops 1 through `min(cpu_count, 4) - 1`.
**Writer thread** — receives mutations from the write queue, commits them to SQLite, and publishes durable outcomes/change events for downstream delivery. Serialization is by design: SQLite supports only one concurrent writer, and total write ordering is architecturally valuable (ADR-002).
**Checkpoint thread** — background WAL→main database flush, decoupled from the write path.
**Presence thread** — encodes presence broadcasts from batched state and pushes to the owning connection's send sink.
**Reader pool** — up to 4 threads, each holding its own SQLite connection opened in WAL read mode. Used for cold queries (subscriptions to collections with no active warm state) and `loadMore` operations. Responses route to the requesting connection's reactor.
**Notification threads** — drain the change buffer after storage commits, evaluate subscription filters (CPU-heavy), encode delta messages, and route each connection's delivery to its owning reactor.
### Shared Metadata Maps

Namespace IDs (namespace string → integer) and user identities (external id → `users.id`) are immutable once created. Each lives in a mutex-guarded map (`lockedMap`). Only the writer inserts, after the resolving transaction commits, so a rollback never exposes an uncommitted id. Reactors read the maps to resolve a scope without a writer round trip. Schema metadata is immutable after startup and needs no synchronization.

Documents are never cached in memory. SQLite is the only document source: readers query their WAL connections, and the writer reads its own transaction view (P-SOT). Subscription state is managed exclusively by the Subscription Engine.

**Consequences**:
- Deterministic resource usage — no configuration-induced performance cliffs.
- Fail-fast on machines with fewer than 2 CPU cores — clear error at startup while still supporting constrained CI runners.
- Full CPU core utilization through two reactor threads and the variable worker pools.
- Both uWS reactors remain non-blocking at all times; all I/O-dependent work is dispatched and returned asynchronously.
- Background workers never call uWS send APIs directly; they enqueue owned encoded bytes to the target loop's `SendQueue` and wake that reactor.

**Principles**: P-PPF, P-VSF

---

## ADR-007: uWebSockets as the Network Layer

Standard WebSocket libraries cannot support the combination of microsecond-scale latency and hundreds of thousands of concurrent connections required by ADR-004.

**Decision**: uWebSockets (C++ library) provides the WebSocket transport, connection management, and event-loop reactor.

**Rationale**:
- **Performance**: Handles 200,000+ requests/second with microsecond-scale latency — the only WebSocket implementation capable of matching ZyncBase's throughput targets.
- **Memory efficiency**: Under 1KB of overhead per connection, enabling 100,000+ concurrent connections on standard hardware.
- **Battle-tested**: Powers the Bun runtime and is used by Discord in production for millions of connections.
- **Zig interop**: Zero-cost FFI integration; the same integration path is proven by Bun's own architecture.

The uWS event-loop threads are the entry point for all network events. These threads own the reactor and must not block. All operations requiring I/O or cross-thread coordination are dispatched asynchronously; results are delivered back to the reactor via `us_wakeup_loop()`. This constraint governs session resolution design and any future blocking operation.

**Consequences**:
- All WebSocket handling (framing, ping/pong, compression negotiation, connection lifecycle) is handled by the library.
- C++ integration layer required; maintained through Zig FFI.

**Principles**: P-RTF, P-PPF

---

## ADR-008: Wire Encoding

A real-time database processing 200,000+ messages per second cannot afford the overhead of text serialization, recursive parsers, or CPU-intensive compression on the critical path.

**Decision**: The production wire format is MessagePack. A JSON debug mode is available. The parser is iterative, never recursive. WebSocket per-message compression is disabled.

### MessagePack as the Production Format

MessagePack is a binary serialization format that is smaller and faster to parse than JSON, with no schema pre-compilation required. For a system targeting 200,000+ messages/second, the difference between text and binary encoding is material.

A JSON debug mode is available for development and tooling — not as a production option, but to keep the protocol inspectable during development.

MessagePack was chosen over Protobuf and FlatBuffers because it requires no pre-generated stubs and integrates naturally with the dynamic schema dictionary. The schema is not known at compile time on the client.

### Iterative Parser (Security Constraint)

The MessagePack parser is iterative, not recursive. This is a hard security requirement: a malicious client can send a payload with thousands of levels of nesting. A recursive parser would overflow the call stack. The iterative parser enforces hard limits on nesting depth and total payload size before processing begins.

### No Compression

WebSocket per-message deflate compression is disabled. MessagePack is already compact — typical payloads are 30–60% smaller than equivalent JSON. Adding compression would introduce CPU overhead and latency that conflicts with the p50 < 1ms target (ADR-004).

**Consequences**:
- Smaller wire payloads than JSON without pre-compiled stubs.
- Stack-overflow attacks via deeply nested payloads are impossible by construction.
- No compression overhead on the critical path.
- Message type discriminators are one-byte positive fixint IDs (`0x00`–`0x33`) from the canonical registry in `src/wire/message_type.zig` / `sdk/typescript/src/connection_wire.ts`, replacing the legacy top-level `type` strings. Direction is enforced by routing, not by the numeric value; see ADR-009 and ADR-022.

**Principles**: P-PPF, P-SBD

---

## ADR-009: Integer Routing Architecture

At high message throughput, string-based identifiers — collection names, field names, namespace strings — dominate wire bandwidth and server-side parsing cost. Every message that repeats the string `"users"` or `"created_at"` is waste.

**Decision**: ZyncBase replaces all repetitive string identifiers with dense integers on the wire. Two routing systems serve different identifier types: a static dictionary for schema-defined names and a dynamic dictionary for runtime namespace strings. The SDK transparently translates developer-facing string APIs into integers before transmission.

### Static Schema Dictionary (SchemaSync)

Immediately after connection, the server pushes a `SchemaSync` message containing positional arrays of collection names and field names, including system columns. The SDK builds an in-memory string-to-integer mapping from this payload at runtime.

From this point, all store operations over the wire use:
- Collection names → integer table indices
- Field names → integer field indices
- Sparse operation values → sparse field arrays of `[field_index, value, ...]` (e.g., `[2, "Alice"]` to update field index 2)
- Complete server-to-client store records → positional value arrays in `SchemaSync` field order

The SDK hashes the `SchemaSync` payload to detect schema changes across reconnects, guarding against catastrophic index shifting for any locally queued offline operations.

### Dynamic Namespace Dictionary

Namespace strings are runtime values (e.g., `tenant:acme:project-123`) — they cannot be pre-compiled into a static dictionary. The engine maintains a hidden system table `_zync_namespaces (id INTEGER PRIMARY KEY, name TEXT UNIQUE)` with reserved ID `0` for the global namespace (`$global`). Runtime-created namespaces use positive IDs assigned on first use.

On first use of a namespace string, the engine upserts it into this table and caches the resulting integer ID in the shared namespace map (ADR-006). All subsequent SQLite reads and writes use the integer `namespace_id` column. The SDK sends namespace strings once (via `StoreSetNamespace` or `PresenceSetNamespace`); the engine handles the mapping transparently.

This reduces namespace lookup cost from O(N string comparison) to O(1) integer comparison, and saves substantial storage: 8 bytes per row (integer) vs. up to 300+ bytes for long namespace strings at scale.

### SDK Translation Contract

The SDK is responsible for translating developer-facing syntax into compact wire format. Developers never write wire format directly.

| Developer writes | Wire sends |
| :--- | :--- |
| `'users.u1.name'` (path) | `[table_index, 'u1', field_index]` |
| `{ age: { gte: 18 } }` (query condition) | `[field_index, op_code, 18]` (positional tuple) |
| `[{ created_at: 'desc' }]` (sort) | `[[field_index, 1]]` (array of positional tuples; array order = precedence) |
| `'address.city'` (nested field) | field index for `address__city` (flattened with `__`) |
| `{ type: "StoreSet" }` (message) | `type: 0x11` — one-byte positive fixint message ID |

### Message Type IDs

Message type discriminators are fixed numeric IDs (`0x00`–`0x33`), a single byte each on the wire. The registry is a shared contract — the Zig enum (`src/wire/message_type.zig`) and the SDK registry (`sdk/typescript/src/connection_wire.ts`) encode the same table, and routing is an exhaustive switch: server-only or unknown IDs sent by a client return `INVALID_MESSAGE_TYPE`, and legacy string types fail with `INVALID_MESSAGE_FORMAT`. The SDK maps IDs back to logical type names on decode, so the wire change is invisible above the codec boundary.

Nested field paths are flattened in the SDK using the `__` separator convention before being mapped to integer indices. The server sees only flat field names.

Presence fields participate in the same integer-routing architecture, using additional field index arrays appended to the `SchemaSync` message. The presence-specific field index arrays (`presenceUserFields`, `presenceSharedFields`) are defined as part of the Typed Two-Tier Presence System.

**Consequences**:
- O(1) server-side field resolution — direct array index access instead of string hash map lookups.
- Substantial bandwidth reduction — 1–2 byte integers per field reference vs. repeated string names.
- Forward compatibility: older SDK clients automatically adapt when the server sends updated `SchemaSync` payloads.
- Namespace storage reduced dramatically — integer per row vs. full string in every record at scale.

**Principles**: P-PPF, P-RTF, P-TSF, P-SOT

---

## ADR-010: Conflict Resolution — Last Write Wins

Multi-user collaboration requires a defined answer to: "what happens when two clients write to the same location simultaneously?"

A write target in ZyncBase is always a `(collection, document_id, field)` triple — all fields are flat (nested paths are flattened with `__` by the SDK). There are no sub-field partial updates; a write sets the entire field value.

**Decision**: Concurrent writes to the same field are resolved by server-assigned timestamp. The last write wins.

**Rationale**:
- The single-node architecture (ADR-002) provides total write ordering for free: the writer thread processes all mutations serially, so "last" is unambiguous with zero coordination overhead.
- Field-level LWW is O(1). Deep field-level merge would require equality traversal on every write — a cost that conflicts with p99 < 10ms at high write throughput.
- LWW matches the semantics of standard REST PUT and Firebase — familiar to the target audience with no learning curve.

**Consequences**:
- Two clients editing the same field will overwrite each other; the server timestamp determines the winner.
- Applications requiring merge semantics (collaborative text editing, CRDT-based merges) must use separate documents per collaborator or handle merging at the application layer.
- Writing the same canonical value to a field is a no-op; the server may suppress subscription deltas for same-value writes.

**Principles**: P-RTF, P-PPF

---

## ADR-011: Data Ownership and Namespace Tenancy

Multi-tenant collaborative applications need object-level ownership and namespace partitioning built into the data model, not bolted on as application-layer conventions.

**Decision**: Every document carries `owner_id` (the internal identity of its creator) and `namespace_id` (its tenant partition) as built-in system columns. Collections may opt out of namespace partitioning to become global master data. Authorization rules are strictly limited to same-row predicates.

### System Columns

All storage tables carry the same fixed set of system columns: `id`, `namespace_id`, `owner_id`, `created_at`, `updated_at`. No exceptions. This uniformity keeps DDL generation, migration logic, and authorization predicates consistent across all collections.

- `id` — document identity. Expected unique across the entire collection; `namespace_id` is not part of the primary key.
- `namespace_id` — tenant routing column. Partitions reads and writes by active namespace.
- `owner_id` — stored as `BLOB(16)` UUIDv7 (same representation as `id`). Automatically populated on document creation from `$session.userId`.
- `created_at` — immutable Unix microseconds, unique within its table, and generated by a per-table logical clock on the sole writer as `max(wall_time_us, last + 1)`. Startup restores each clock from indexed `MAX(created_at)`; rollback gaps are valid. Values may repeat across tables.
- `updated_at` — server wall-clock Unix microseconds. It changes on explicit updates but is not unique or monotonic.

### The users Collection and Identity Mapping

The `users` system collection maps external string identities (e.g., Auth0 `sub` claims, SDK-generated anonymous subjects) in its `external_id` column to internal UUIDv7 identities in its `id` column. This is a standard collection with standard columns — not a hidden auth table.

During session resolution, the engine maps the external identity string to `users.id` and stores it as `$session.userId`. All `owner_id` values across the database reference a real `users.id` row.

On the `users` row itself, `owner_id` equals `id` (self-ownership) — preserving uniform table shape without exceptions.

### Global Master Data (`namespaced: false`)

By default, all collections are namespace-partitioned (`namespaced: true`). Setting `"namespaced": false` on a collection causes the engine to store `namespace_id = 0` (the reserved global namespace) and route all queries through that global namespace, regardless of the client's active namespace.

This is the pattern for master data that must be visible across all tenant namespaces: the `users` collection, pricing tiers, global configuration. `users` defaults to `namespaced: false`.

Setting `"namespaced": true` on the `users` collection creates fully isolated identity partitions per namespace — the same external identity string maps to a distinct `users.id` in each namespace. This mode is intended for applications where users belong to exactly one namespace (e.g., strict per-tenant isolation). In this mode, namespace switching is not a supported usage pattern: a user's identity is resolved in the context of their home namespace, and accessing a different namespace would create a new, unrelated identity row in that namespace's partition. Applications using `users.namespaced = true` should ensure their JWT grants access to a single namespace.

The `namespace_id = 0` routing is transparent to the developer and invisible in the API.

### Authorization Scope Limits

`authorization.json` rules are evaluated in RAM against five variables: `$session`, `$namespace`, `$path`, `$doc` (same-row columns only via AST injection into the query predicate), and `$value` (incoming value for set writes).

Cross-table joins, relationship traversal, and lookups of other collections are explicitly forbidden in authorization rules. Any permission requiring this information must be encoded either:
- In the validated JWT as a trusted claim, or
- On the same row being authorized.

This limit is a deliberate architectural boundary that keeps authorization evaluation at nanosecond/microsecond latency with zero hidden database reads.

**Consequences**:
- `$doc.owner_id == $session.userId` authorization rules work out of the box for ownership-based access control.
- The `users` collection is inspectable, queryable, and subscribable like any other collection.
- Complex relational authorization (membership graphs, permission trees) must live in the identity provider, not in ZyncBase.

**Principles**: P-POM, P-PPF, P-SBD, P-SOT

---

## ADR-012: Typed Array Fields as Canonical Sorted Sets

Schema-defined typed array fields are used most commonly for tags, roles, and labels — data where element order is irrelevant and duplicates are nonsensical.

**Decision**: Schema-defined typed array fields behave as canonical sorted sets. Insertion order is discarded; the server normalizes every array to its sorted, deduplicated form on every write.

**Write path normalization**: Validate each element against the field's `items` type, reject null elements and nested arrays/objects, sort using a type-aware comparator, remove duplicates.

**Persistence contract**: Only the canonicalized representation is stored in SQLite.

**Read contract**: Arrays are always returned in canonical (sorted, unique) form.

**Query semantics**:
- `contains` on an array field is membership over the canonical set.
- `eq` / `ne` use canonical equality — `["A", "B"]` and `["B", "A"]` are equal for valid typed arrays.
- `in` / `notIn` operand arrays are also canonicalized (order-insensitive, duplicate-insensitive).

**Scope**: Arrays of objects remain unsupported. Operators that are semantically undefined for sets (`gt`, `startsWith`) are invalid on array fields.

**Rationale**:
- Eliminates the "is `[A, B]` equal to `[B, A]`?" ambiguity at the storage layer.
- Enables faster membership and equality checks in both SQL and in-memory AST evaluation.
- Directly serves the dominant array use case without any developer opt-in.

**Consequences**:
- Applications relying on insertion-order semantics for array fields must model ordered lists differently (e.g., as an object with position keys).

**Principles**: P-TSF, P-PPF

---

## ADR-013: Query Language

The SDK targets TypeScript developers who benefit from expressive, type-safe syntax. The query language must be familiar, safe, and performant within scope.

**Decision**: ZyncBase uses a Prisma-inspired JSON query syntax — implicit AND, lowercase operators, that supports a defined set of comparison, membership, and string operators. Regex, full-text search, and cross-collection joins are excluded from scope.

### Syntax Design

Query conditions are expressed as JSON objects with implicit AND semantics:

```ts
// Single condition
{ status: { eq: "active" } }

// Compound condition (implicit AND)
{ age: { gte: 18 }, status: { eq: "active" } }

// Array membership
{ tags: { contains: "typescript" } }
```

Prisma-style syntax is chosen because TypeScript developers already know it — it is the most widely used query API in the ecosystem. Implicit AND covers the dominant case; explicit OR structures are composable. No prefix notation; no custom string parsing.

### Supported Operators

`eq`, `ne`, `gt`, `gte`, `lt`, `lte`, `in`, `notIn`, `contains`, `startsWith`, `endsWith`

### Excluded

- **Regex** — Introduces ReDoS risk. Pattern matching on untrusted input with arbitrary regex is a denial-of-service vector.
- **Full-text search (FTS)** — Requires FTS5 query planning incompatible with the Subscription Engine's in-memory AST evaluation model.
- **Cross-collection joins** — Joins break the subscriber grouping model that makes subscription evaluation O(unique groups) rather than O(subscribers).
- **Computed/derived fields** — Application-side concern.

**Consequences**:
- Developers needing full-text or fuzzy search use computed fields or client-side filtering.

**Principles**: P-TSF, P-PPF, P-SBD

---

## ADR-014: Unified Subscription Engine

**Decision**: The Subscription Engine is the sole entry point for all server-side read operations. It maintains warm in-memory state for active subscriptions and evaluates change propagation using in-memory AST evaluation — never by re-running SQL queries on write events.

**Rejected alternative — SQL re-evaluation per write**: Re-running a SQL query for every write to determine which subscribers are affected scales as O(subscribers × writes). At high connection counts this is untenable and was rejected outright.

**Rejected alternative — separate code paths for one-shot reads and subscriptions**: A `StorageEngine` read path separate from a `SubscriptionManager` would duplicate query evaluation logic and create inconsistencies between what a one-shot query returns and what a subscriber observes. A unified engine with a single read contract eliminates this class of bug.

### Read Message Types

Two read message types exist:
- **`StoreQuery`** — one-shot: execute against warm memory or cold SQLite, return results, done. One-shot queries do not warm the engine.
- **`StoreSubscribe`** — ongoing: warm from SQLite if needed, return current snapshot, register subscriber, push `StoreDelta` events until `StoreUnsubscribe`.

Additional messages: `StoreUnsubscribe`, `StoreLoadMore`, `StoreDelta`.

### SDK and Server Read Model

All server reads are collection-level with optional filters. The server has no concept of sub-document paths. Path-based SDK methods (`get`, `listen`) are SDK conveniences that decompose into collection queries with id filters before transmission; field extraction from the result record happens in the SDK.

### Engine Lifecycle

- **Cold query**: Hit SQLite through the reader pool. Return results. No state retained in the engine.
- **Subscribe (cold collection)**: Warm from SQLite, register subscriber, return snapshot.
- **Subscribe (warm collection)**: Register subscriber immediately, return current in-memory snapshot.
- **RecordChange event**: Update in-memory collection state, evaluate all subscriber groups against the change, push `StoreDelta` to matching subscribers.

### Subscriber Grouping

Subscribers with identical `(namespace, collection, where, orderBy)` share one evaluation group. `orderBy` participates in group identity as the parsed **canonical order**: omitted order becomes `created_at ASC`, non-unique explicit orders receive hidden `created_at ASC`, and explicit final `created_at` or `id` remains unchanged because either is already unique. Omitted order and `[{ created_at: 'asc' }]` therefore canonicalize identically and share groups. A `RecordChange` event evaluates each unique group exactly once — not once per subscriber. `limit` is per-subscriber metadata, applied after group evaluation. New subscribers joining an existing warm group receive the current snapshot immediately.

### In-Memory AST Evaluation

Change propagation never re-runs SQL. When a `RecordChange` event arrives, the engine evaluates the changed record against each subscriber group's AST (the parsed query condition tree) in RAM. This makes subscription propagation scale to O(unique subscription groups), not O(subscribers × writes).

### Record-Level Deltas

The server pushes `set` (full record — covers both add and update) and `remove` (record ID only) at record granularity. No field-level patches from the server. The SDK handles field projection and local cache updates. Store deltas use `[StoreDelta, subId, opTag, tableIndex, payload]`: a set payload is the complete positional record, including its ID at field position zero, while a remove payload is the typed record ID.

Record deltas describe committed state transitions, not individual mutation events. Within one successful writer transaction, repeated effects on the same canonical `(namespace_id, table_index, doc_id)` retain the record before the first effect and the record after the last effect, and publish at most one delta. A create-then-delete whose endpoints are both absent publishes nothing. SQL execution, guards, cascades, write outcomes, and atomic rollback remain operation-by-operation.

### Eviction and Resource Limits

Collection state is evicted when the last subscriber unsubscribes. Disconnect triggers automatic unsubscription. Subscriptions are capped by count, not memory: 4,096 per connection, and `security.maxSubscriptions` (default 1,000,000) across the server. A subscribe over either cap is rejected with `RESOURCE_EXHAUSTED` before it registers. The server cap is checked by each reactor before registering, so it may overshoot by one per reactor.

A subscription registers before its initial snapshot is read, so no delta committed in between is missed. If the snapshot then fails (too large or a query error), the reader thread unregisters it after the client is told, and it sends no further deltas. This relies on `(connection id, subscription id)` never being reused within a process.

Reads and writes are admitted the same way: the reader queue holds at most 65,536 requests and the writer at most 16,384 operations. Over either, the request is refused with `RATE_LIMITED` and is never queued; reads retry with backoff, writes are not retried (ADR-018).

`loadMore` always hits SQLite.

**Consequences**:
- Single code path for all reads.
- O(unique subscription groups) evaluation per write — the dominant cost is not subscriber count.
- First subscribe to a cold collection incurs one SQLite read; all subsequent reads from that group are in-memory.

**Principles**: P-RTF, P-SAT, P-TSF, P-PPF, P-SOT

---

## ADR-015: Scoped Session Management

A WebSocket transport can be open before the server has enough context to safely process data operations. Identity resolution must be complete before any store or presence operation is accepted.

**Decision**: A WebSocket connection must complete identity and namespace resolution before the server accepts any data operations. Resolution is non-blocking on the uWS reactor through a two-tier cache + async handoff strategy.

### The Invariant: Transport Open ≠ Session Ready

Transport connectivity and scoped session readiness are distinct states. Store and presence maintain independent scopes — they can be resolved in different namespaces when `users.namespaced = false`.

Before a scope is ready, the server accepts only lifecycle messages: authentication, namespace selection, liveness probing, and close. All data messages — subscriptions, queries, mutations, presence operations — are rejected with `SESSION_NOT_READY`.

### Liveness Is a Lifecycle Message

An open transport is not a working transport. A connection whose network path has failed silently — a NAT timeout, a dropped mobile network, a peer that stopped reading — stays open at the socket layer while carrying nothing. No data message would ever reveal it, because the message disappears rather than arriving broken.

Liveness uses independent signals at each end. The server uses WebSocket control Ping/Pong; browser clients cannot emit control Ping, so the SDK uses a correlated request to detect a broken client-to-server path. A correlated response proves both directions, while a server push proves only server-to-client delivery. Transport liveness is independent of store and presence readiness.

### What a Scope Consists Of

A scope is the resolved pair:
1. **Namespace ID** — the namespace string resolved to `_zync_namespaces.id` (integer)
2. **`$session.userId`** — the external identity string (JWT `sub` or anonymous subject) resolved to an internal `BLOB(16)` UUIDv7 from the `users` table

Store and presence resolve independently and each keeps its own namespace ID, but a connection has exactly one `users.id`: both scopes always resolve the same `users` row, for the reasons below.

When `users.namespaced = false` (the default), `users` is a global table and the same external identity always maps to the same `users.id` regardless of which namespace is active — namespace switching carries the same identity forward. When `users.namespaced = true`, identity resolution is scoped to the active namespace. This mode is designed for single-namespace users; the server enforces that a connection is locked to a single namespace for both store and presence scopes. Specifically, the first `SetNamespace` (store or presence) establishes the connection's namespace. Any subsequent `SetNamespace` for either scope is rejected with `NAMESPACE_SWITCH_REJECTED` if the namespace string differs from the established one.

### Non-Blocking Resolution (Two-Tier)

Blocking the uWS reactor during resolution would stall all concurrent connections and violate the p50 < 1ms latency target (ADR-004).

**Tier 1 — Synchronous cache hit**: Check the shared namespace and identity maps (ADR-006). If both hit, set scope and respond immediately — no I/O, no writer round trip. Each lookup takes the map's mutex, so a hit can briefly wait while the writer holds it. After first resolution of a `(namespace, external_id)` pair, all subsequent connections with the same pair resolve via this path.

**Tier 2 — Async writer handoff (cache miss)**: Enqueue a combined `resolve_session` WriteOp to the writer thread and return immediately — the reactor is free. The writer thread performs `INSERT OR IGNORE INTO _zync_namespaces` and `INSERT OR IGNORE INTO users`, populates both caches, and pushes a `SessionResolutionResult` to the `SessionResolutionBuffer`. The `SessionResolver` (running in the uWS `post_handler`) drains this buffer, acquires the target connection by ref-counted ID, applies the resolved scope, and sends the response.

Combining namespace + user resolution into a single `resolve_session` WriteOp eliminates two sequential round-trips in favor of one.

### Scope Invalidation

- **Namespace change**: Clears subscriptions for the affected domain.
- **Auth refresh, unchanged claims**: Updates `$session` in place; active scopes continue without interruption.
- **Auth refresh, changed claims**: The server answers `ok`, then closes with `SESSION_CLAIMS_CHANGED`/`4007`. The client reconnects with the new token and re-authorizes every registration on the new connection.
- **Auth refresh (failure)**: Connection is terminated.

### Stale Result Guard (`scope_seq`)

A per-connection monotonic counter is incremented on each scope reset. Carried in every `resolve_session` WriteOp and checked at delivery — if the connection's current `scope_seq` does not match the result's `scope_seq`, the result is stale (a subsequent namespace change was issued) and is silently discarded.

**Consequences**:
- The uWS reactor is never blocked on I/O or a writer round trip during identity or namespace resolution; a cache hit only takes the metadata-map mutex.
- Warm-cache resolution is synchronous in the reactor, so repeated connections and namespace switches skip the writer round trip.
- The full TCP handshake → data-ready path awaits no reactor-blocking I/O or writer reply.
- Liveness probing is answerable before scope readiness, so a connection is never unobservable while it comes up.
- A silently broken connection is detected on both ends, and its failure is indistinguishable from a close by the time recovery runs.

**Principles**: P-POM, P-SOT, P-SBD, P-PPF, P-RTF

---

## ADR-016: Authentication, Authorization, and the Trust Boundary

ZyncBase needs secure authentication, multi-tenant authorization, and object ownership without becoming an identity provider or embedding arbitrary application logic into the database.

**Decision**: ZyncBase is a resource server. It validates external JWTs, projects verified claims into `$session` via configuration, and enforces declarative JSON authorization rules. It does not run application logic, perform joins in the auth layer, or act as an identity provider. All runtime validation is server-side only.

### JWT Authentication

ZyncBase validates tokens from configured external issuers. Configuration specifies: issuer, audience, allowed algorithms, and either a shared secret or a JWKS endpoint. The JWT claim-to-`$session` mapping is defined in configuration — permission claims (`role`, `permissions`, `tenant_id`, `read_projects`, etc.) are trusted only because the token signature and registered constraints were validated.

Anonymous access uses the same pipeline. The SDK generates a high-entropy anonymous subject, persists it locally, and presents it as an anonymous external identity when anonymous auth is enabled. No special database tables or code paths are required.

### The Trust Boundary

ZyncBase trusts only what it can verify. Permission decisions that require joins, relationship traversal, billing lookups, or permission graph computation cannot be made inside ZyncBase. They must be encoded before the request reaches the server — in the verified JWT as trusted claims, or in same-row data on the record being authorized (see ADR-011 authorization scope limits).

This is a product boundary decision. ZyncBase deliberately declines to compute permission truth — that belongs to the application and its identity provider.

### `authorization.json` — Declarative RAM Rules

Authorization rules evaluate in RAM against `$session`, `$namespace`, `$path`, `$doc` (same-row columns via AST injection), and `$value` (incoming value for set writes). No database reads are performed during authorization evaluation. Rules are JSON — version-controlled, diffable, and auditable.

### Token Lifecycle and Revocation

Tokens should be short-lived (≤15 minutes recommended). The SDK is expected to refresh tokens before expiry. A refresh with unchanged projected claims updates `$session` in place — active scopes continue without interruption. A refresh that changes claims closes the connection with `SESSION_CLAIMS_CHANGED`/`4007`; the client reconnects and re-authorizes. A rejected token terminates the connection.

ZyncBase does not maintain a server-side revocation list by default. Token expiry is the primary revocation mechanism. When a token expires the server notifies the client and holds the connection for a configurable grace period, giving the client the opportunity to replace the token in place; if no valid replacement arrives within that grace period, the connection is terminated.

ZyncBase enforces a maximum limit on JWT claim array element counts to prevent payload and parsing bloat.

### Server-Side Validation Only

Schema validation, field type enforcement, and authorization rules are enforced exclusively by the server. The SDK uses TypeScript types generated from `schema.json` for development-time safety, but performs no runtime validation.

This keeps the SDK lightweight and eliminates the class of bugs where client-side validation diverges from server-side schema.

**Rejected alternative — delegating authorization to an external process**: Running application logic in a sidecar process (e.g., a TypeScript hook server) would make ZyncBase's correctness dependent on a second runtime, add per-check latency, introduce availability failure modes, and encourage embedding application-layer permission computation inside the database boundary. ZyncBase is a resource server; permission truth belongs in the identity provider.

**Consequences**:
- Authorization has no foreign calls, joins, or hidden database reads — nanosecond evaluation on the critical path.
- The external identity provider owns permission truth; ZyncBase enforces trusted claims.
- Applications with large or frequently changing permission sets must compress them into manageable claim structures or mint narrower active-context tokens.

**Principles**: P-SHF, P-TSF, P-DES, P-PPF, P-SBD

---

## ADR-017: Strict SDK API Surface — `store` vs `presence`

Durable state and ephemeral awareness state have fundamentally different consistency guarantees, lifetime semantics, and storage backends. Conflating them at the API level causes subtle bugs.

**Decision**: The SDK enforces a hard namespace boundary between `client.store.*` (durable, persisted state) and `client.presence.*` (ephemeral, in-memory awareness state). These namespaces are not interchangeable.

This is a structural boundary, not a convention. A developer cannot accidentally use presence for durable data because the SDK has no API path that does so. The choice is forced at the call site.

ADR-022 adds `client.actions.*` / `server.actions.*` as a third, independent surface for backend-enforced logic and ephemeral upstream streams. The store/presence durability boundary described here is unchanged by that addition.

**Consequences**:
- The store/presence distinction is visible in every code example and every type signature.
- Presence state is explicitly scoped to the Typed Two-Tier Presence System, which builds on this namespace boundary.

**Principles**: P-TSF, P-CIB

---

## ADR-018: Mutation Outcomes and Optimistic Local State

Client-visible state in a real-time system is observed through subscriptions, but the client that issued a write needs its own definite outcome: to report a failed save, and to read its own write once it resolves. Its UI should also show the write without waiting a round trip.

**Decision**: Every store write (`store.set`, `store.remove`, `store.increment`, `store.create`, `store.batch`) is tracked. Its promise resolves when the writer commits the write and rejects on any failure. Subscriptions deliver committed state to every observer; the write promise reports the outcome to the client that issued it. The issuing client also shows the write in its own subscriptions and listens as soon as it sends it: a pending overlay on top of committed state, dropped when the write settles.

### Outcome Reporting

The server answers every write with exactly one terminal message, correlated by the write's request `id`:

| Message | Meaning |
|---|---|
| `WriteCommitted {id}` | The writer committed the write, including committed no-ops. |
| `WriteError {id, code, message, phase: "write", batchIndex?}` | The writer rejected the write. |
| `error {id, code, message}` | The server refused the write before it reached the writer. |

Store writes never receive an `ok` response. An empty batch commits nothing, so the server answers it with `WriteCommitted` immediately.

### Ordering

Deltas are ordered before outcomes for subscriptions registered before the writer checks the active subscription count for that write. Subscriptions registered after that check are not guaranteed to receive the write's deltas before its outcome. The client-side guarantee is narrower: it covers only subscriptions whose subscribe response had already arrived before the write was sent. A subscription whose response is still in flight is outside that guarantee — the client cannot route deltas until it learns the `subId`, so a concurrent write does not guarantee updated contents for that subscription.

For a covered write while the subscription tracker is synced, when its promise resolves, every delta the write produced has been applied to the issuing client's subscriptions and any callbacks they triggered have fired. A write that produces no delta, such as a same-value write, fires no callback. While the tracker is disconnected, the write may resolve before its queued deltas are applied; `reconnect()` drains and applies them.

The server holds a transaction's outcomes until each subscription worker has finished the transaction's changes. When the writer's active-subscription check saw zero subscriptions, outcomes go out as soon as the transaction ends.

### Optimistic Local State

The SDK keeps committed records exactly as subscriptions deliver them. Pending writes are kept apart, per document, in send order. Each delivered value combines committed state with only the pending writes that committed state does not already reflect; the overlay never changes a committed record.

1. **Apply.** A document's pending writes apply in send order to its committed record, taken from any subscription or listen that holds it.
   - `set` merges into a known document.
   - `create` makes a row with every schema field (unset ones null), `owner_id` set to the connection's user id (a `users` row owns itself), and provisional `created_at` / `updated_at` after every server timestamp the client has seen, so it sorts last in the default order.
   - `remove` hides the document.
   - `increment` adds to a number it can see, unless the committed record already includes it.
   - A `set` or `increment` on a document the client holds no record of is not shown.
   - Array fields show in the server's sorted-set form; a null object clears every field beneath it.
2. **Revision-bounded prefix reconciliation.** A delta carries committed state, not write identities, so the SDK reconciles pending increments against each observed committed record without treating a value match as authoritative write attribution. Each pending increment remembers the committed value from which it is not yet reflected and the latest observation revision. A delta can carry one pending increment, several coalesced increments, or none. A prefix is considered reflected only when the observed value has changed from that baseline and equals the cumulative `by` through the prefix: an unchanged value never marks a zero-sum run. The covered prefix is marked with the observation's `updated_at` and value, and only the remaining suffix applies. A later committed record at or after that revision skips it; a base that predates it still applies it. An older observation is still projected, but never replaces a baseline or marker learned from a newer one. This is display reconciliation only: another client writing the same value can look like a covered increment until the write outcome or a later delta resolves it. Outcomes remain authoritative. The same rule serves listens and materialized views.
3. **Commit.** A commit drops the write and every earlier pending write's changes to the same documents. The server applies a connection's writes in send order and never retries one, so those writes are already applied or failed. For subscriptions covered by the delivery-ordering guarantee ([Ordering](#ordering)), their deltas arrived before this outcome. A subscription whose response was still in flight when the write was sent is outside that guarantee: the outcome may arrive before its delta. The client has not delivered the optimistic projection to that subscription, so there is no frame to revert; it retains the subscription's committed snapshot and any buffered delta for its `subId`, replays buffered deltas after the initial snapshot, and does not synthesize a post-commit projection. If the snapshot predates the commit and its delta has not arrived, the first callback may observe that committed snapshot until the delta catches it up. Dropping an overlay never changes the committed base; later pending increments already covered by an earlier delta stay marked reflected, so an outcome arriving after a coalesced delta does not make them count twice.
4. **Failure.** Any failure (accept phase, write phase, timeout, disconnect) drops only that write. The displayed value is recomputed from committed state plus remaining pending writes; it returns to committed state only when no pending write remains. The promise rejects and `on('error')` fires.
5. **Scope.** Losing the session or switching the store namespace drops every pending write; subscriptions show committed state, and the snapshot after reconnect is authoritative.
6. **Exclusions.** These writes are never shown early:
   - writes with `if`, and batches containing one: compare-and-set depends on server state
   - writes with `{ optimistic: false }`
   - writes made while the session is not ready (they fail fast) or a namespace switch is in flight
7. **Membership.** A document with pending writes belongs in a view exactly when the overlaid record matches the view's `where` under the server's matching semantics ([Query Engine](../implementation/query-engine.md#client-evaluation)). Its position follows the view's order. `limit` does not apply, as for deltas.

Delivery:
- A local write is delivered synchronously, inside the write call and after its message is sent, to every affected subscription and listen. Only the changed rows move, by binary insertion; nothing is re-sorted.
- Each delivery carries the ids of rows that show a pending write. A delivery also happens when only that set changes.
- On commit, for subscriptions covered by the delivery-ordering guarantee, the SDK drops the settled overlays, keeps the committed base, and delivers once: no frame shows the previous committed value, and remaining pending increments already covered by the committed record are not applied again. A subscription whose response is still in flight has no prior delivered frame; its first snapshot may predate the commit until the corresponding delta arrives, as described under Commit.
- Read authorization stays on the server. A local create that a view's read rule hides shows until it commits, then leaves with the next snapshot or delta.
- One-shot `get` and `query` return committed state only.

### Terminology

- **committed** — the writer transaction containing the write committed, or the write was a no-op.
- **pending** — sent and shown locally, outcome not received.
- **WriteError** — the name for writer failure messages.

### Error Phases

Errors fall into two phases:
- **accept** — rejection before the writer owns the operation (malformed message, invalid path/field, schema validation failure, session not ready, a write rule that denies the write outright, queue admission failure).
- **write** — writer-thread failure (storage error, constraint violation, precondition failure, post-read authorization failure against a stored row). Only the writer knows whether a set creates, so missing required fields and a create denied by the write rule are write-phase failures too.

Both use `ZyncBaseError` with a `details.phase: 'accept' | 'write'` discriminant. The server sends accept-phase failures as `error {id}`; the SDK tags them with `phase: 'accept'`.

### Batch Semantics

`store.batch(...)` is atomic: resolves only if the full batch commits; rejects if any operation fails; no partial success; no partial writes on failure.

Failed batch operations include `batchIndex` when the failing operation is identifiable. For transaction-level failures where no single operation is culpable, `batchIndex` is omitted.

Outside an explicit batch, the writer groups queued writes into opportunistic flush transactions. In a flush, guard, precondition, and constraint rejections fail only their own write; storage-level failures (I/O, disk full, allocation, commit) fail every write in the flush.

Subscription observation is transaction-endpoint based. Explicit batches and opportunistic writer flush transactions may coalesce repeated changes to one record into one final delta without changing per-write outcomes. A coalesced delta covering several pending increments marks the whole covered run as reflected; outcomes that arrive later drop only their own overlays. Subscriptions are state replication, not a mutation event log.

### Retries and Timeouts

The SDK never retries a write automatically, for any error code: a resent write could commit after a later write from the same client.

Each write has a timeout (`writeTimeoutMs`, default 30 s). A `TIMEOUT` rejection means the outcome was not received — not that the write failed to commit.

### Authorization Semantics for Creates

`$doc` in write authorization rules is interpreted by operation kind:
- **Create**: `$doc` is the candidate document being created (including server-injected `owner_id`).
- **Update**: `$doc` is the existing stored document.
- **Delete**: `$doc` is the existing stored document.

Ownership rules such as `{ "$doc.owner_id": { "eq": "$session.userId" } }` naturally pass for creates by the owning session, because `owner_id` is injected by the server before the rule is evaluated.

### No-Op Semantics

- Deleting a missing document is success/no-op.
- Writing the same canonical value to a field is success. The server may suppress subscription deltas for same-value writes.

### Connection Failures

Write promises are scoped to the originating live connection. On disconnect, the SDK drops pending writes from the overlay and rejects their promises with a connection error. The write may still commit. After reconnect, subscriptions are the source of truth for final state.

**Rejected alternatives**:
- **Acknowledge writes on acceptance by default** — rejected; write-phase failures (constraint violations, precondition failures, post-read authorization, storage errors) would be invisible to the caller, and a resolved write would not guarantee that a following read sees it.
- **A client-generated write id** — rejected; the request id already identifies the write, and the SDK never resends one.
- **Report only writer failures** — rejected; without a success message the client cannot tell when a write has settled.
- **Send outcomes independently of deltas** — rejected; a resolved write could precede its own deltas, so the writer's subscriptions would briefly show pre-write state.
- **Sequence outcomes behind deltas on the connection's owning reactor** — rejected; the reactor does not know which deltas a transaction produces, only the subscription workers do.
- **A marker job per change-queue shard** — rejected; every transaction would cost one job per shard, including shards it never touched.
- **No writer failure reporting** — rejected; ambiguous missing deltas cannot support user-facing save-failure feedback.
- **Show only committed state** — rejected; every UI update would wait a round trip plus the writer's batch window, and a controlled input that waits for its own value loses its caret position.
- **Snapshot and rollback per write** — rejected; restoring a snapshot on failure discards remote changes and later local writes that arrived after it.
- **Attributing deltas by value alone** — rejected; a delta's content cannot prove which write it covers when other clients write the same values, and a coalesced transaction merges several writes into one delta. Value matching is used only for the revision-bounded display reconciliation above, never to settle a write.
- **Optimistic conditional writes** — rejected; an `if` is checked against server state the client may not have.

**Consequences**:
- A resolved write is durable, a read issued after it resolves observes it, and the issuing client's subscriptions already show it.
- With subscriptions active, write latency includes delta fan-out for the write's transaction; the overlay hides it from the issuing client's UI.
- Write latency includes the writer's batch window and commit.
- Every write failure reaches the caller; un-awaited writes surface failures on `on('error')`. A failed write shows for up to one round trip plus the writer's batch window, then reverts.
- Committed state comes only from subscriptions; the overlay is a pending, revertible projection on top of it.

**Principles**: P-RTF, P-SAT, P-TSF, P-SOT

---

## ADR-019: Error Taxonomy and SDK Error Handling

Errors from a real-time system span connection failures, authorization denials, schema violations, and storage errors — each requiring different automatic behavior from the SDK.

**Decision**: All ZyncBase errors are classified into 8 categories. The category dictates automatic SDK retry and escalation behavior.

| Category | Examples | SDK Auto-Behavior |
| :--- | :--- | :--- |
| **Connection** | Network drop, server restart | Auto-reconnect with exponential backoff |
| **Authentication** | Invalid JWT, expired token, changed claims | Trigger token refresh; reconnect if refresh succeeds or the claims changed |
| **Authorization** | Permission denied | Surface to application; do not retry |
| **State** | Session not ready, namespace switch rejected | Surface to application; do not retry |
| **Validation** | Schema violation, invalid payload shape | Surface to application; do not retry |
| **Client** | Path format invalid, message too large | Surface to application; do not retry |
| **Rate-Limit** | Too many requests | Reads retry after the server's `retry-after` delay; writes are never retried (ADR-018) |
| **Server** | Storage failure, engine error | Surface to application; optional retry |

Every ZyncBase error is typed as `ZyncBaseError` with `code` (machine-readable string), `message` (human-readable), `category`, and optional `details` (including `phase`, `batchIndex`, etc., as applicable).

The 8-category model is a server-side classification. The SDK maps it to typed error objects via `deriveCategory`. The SDK consumer categories are: `authentication`, `authorization`, `state`, `validation`, `client`, `rate_limit`, `server`, `network`, and `unknown`. Application code receives a fully classified, typed error object at every error boundary.

**Consequences**:
- Application developers handle semantically meaningful error categories, not raw status codes or opaque strings.
- The SDK implements correct automatic retry behavior — including token refresh, reconnect, and respecting `retry-after` — without application involvement.

**Principles**: P-TSF, P-SBD

---

## ADR-020: Typed Two-Tier Presence System

Presence is the real-time awareness layer of ZyncBase. Treating it as a freeform JSON blob would sacrifice the performance and type safety that the rest of the system is designed to provide.

**Decision**: Presence is typed, schema-driven, and integer-encoded. Two tiers serve different collaboration patterns: per-user state and namespace-level shared state. All presence messages participate in the same integer-routing architecture as store messages (ADR-009).

### Typed Presence Schema

Presence is always validated against a schema. When `schema.json` contains an explicit `presence` top-level key, that definition is authoritative. When the key is absent, the server synthesizes an implicit minimal schema:

```json
{
  "user": {
    "status": { "type": "string", "enum": ["active", "idle", "away"] }
  },
  "shared": {}
}
```

There is no schemaless or freeform presence mode. Presence data is always typed, whether against an implicit or explicit schema.

### Two-Tier Field Model

**`presence.user`** — fields owned by each user individually. One in-memory record per connected user per namespace. Automatically cleaned up on disconnect.

**`presence.shared`** — fields representing namespace-level ephemeral state. One in-memory record for the entire namespace. Survives for the namespace session lifetime (see Grace Period below).

The two tiers address a genuine product gap: not all ephemeral state is user-owned. "Current slide in a presentation," "shared video playback position," and "active viewport for all participants" are namespace-level state — one value for the room, not one per user. Without a second tier, developers either misuse the store (paying SQLite write overhead and accumulating stale data) or build out-of-band coordination mechanisms.

### Flat Wire Format and Integer Encoding

Nested presence fields are flattened using the `__` separator convention, consistent with the store. `cursor: { x, y }` becomes `cursor__x` and `cursor__y`. The SDK transparently flattens outbound and reconstructs inbound data. Developers interact with the nested object form.

`SchemaSync` includes two arrays for presence field index encoding:
- `presenceUserFields: string[]` — flattened user field names in index order
- `presenceSharedFields: string[]` — flattened shared field names in index order

`PresenceSet` and `PresenceSetShared` send sparse field arrays of `[field_index, value, ...]`. Server pushes use compact top-level tuples: `PresenceBroadcast` is `[0x28, subId, entries]` and `SharedStateBroadcast` is `[0x29, subId, patches]`. User entries use permanent integer event tags and exact variable arities: join `[userId, 0, data, joinedAt]`, update `[userId, 1, data]`, and leave `[userId, 2]`. `userId` remains `bin16`; user data and every shared patch remain sparse field arrays. A hard limit of 500 flat fields per presence tier is enforced at server startup.

Payload savings are substantial at high frequency: a cursor update with status shrinks from ~50 bytes to ~22 bytes. At 60fps from many users fan-outing to many subscribers, this difference compounds dramatically across the broadcast path.

### Merge Semantics

Both `PresenceSet` and `PresenceSetShared` perform field-level merges, not full replacements. Sending `{ 0: 101.0 }` updates only `cursor__x`; all other fields in the accumulated record are preserved.

### Separate Push Message Types

`PresenceBroadcast` carries user presence events (`join`, `update`, `leave`). `SharedStateBroadcast` carries namespace-level shared state changes. These have different SDK handling paths and different local cache targets; they must remain separate message types.

### Shared State Lifetime and Grace Period

Shared state is cleared when all users leave the namespace, with a 5-second grace period. The grace period prevents transient disconnections (mobile network flap, brief tab hide/restore) from wiping shared state unexpectedly.

The grace period is implemented by piggybacking on the existing 50ms batch flush loop — a `namespace_empty_at` map records when a namespace's user count drops to zero; each flush cycle evicts entries older than the threshold. No additional timer infrastructure is required.

Shared state is RAM-only. It does not survive server restart, regardless of grace period state.

### Authorization

`presenceSharedWrite` is a rule key in `authorization.json` controlling who may write namespace-level shared state. Evaluated identically to `presenceWrite` — RAM-only predicate against `$session`, `$namespace`, and `$data`. `$data` exposes incoming field values, enabling content-gated authorization (e.g., only hosts may set `status: "presenting"`).

`presenceSharedWrite` defaults to the same value as `presenceWrite` when omitted — consistent with safe defaults.

### Presence Writes are Fire-and-Forget

`PresenceSet` and `PresenceSetShared` resolve when the server accepts them; they never pass through the storage writer, so there is no commit to report. Type and field index validation occurs at accept time; invalid payloads are rejected with `SCHEMA_VALIDATION_FAILED`.

### Wire Protocol Summary

| Message | Description |
| :--- | :--- |
| `SchemaSync` | Includes `presenceUserFields: string[]` and `presenceSharedFields: string[]` |
| `PresenceSet` | C→S; `data` is sparse field array merge delta for user fields |
| `PresenceSetShared` | C→S; sparse field array merge delta for shared fields |
| `PresenceSubscribe` ok | Returns current user presence snapshot for the namespace |
| `PresenceBroadcast` | S→C; `[0x28, subId, entries]`; entries use join/update/leave tags `0`/`1`/`2`, sparse field array data, and `bin16` user IDs |
| `SharedStateBroadcast` | S→C; `[0x29, subId, patches]`; every patch is a sparse field array |

**Consequences**:
- Full integer wire compression for all presence messages — same performance profile as store operations.
- Server-side field type validation at accept time for all presence operations.
- Namespace-level shared state enables room-wide ephemeral coordination without store pollution.
- `$data` in auth rules enables content-gated presence writes.
- Shared state is RAM-only — it does not survive server restart.
- Presence schema field changes trigger `schemaChange` on connected clients — same reconnect requirement as store schema changes.
- A hard limit of 500 flat fields per presence tier is enforced at server startup to guard against pathological schemas.

**Principles**: P-RTF, P-TSF, P-PPF, P-SBD, P-CIB

---

## ADR-021: Namespace-Scoped User Unique Constraints

Schema-defined uniqueness for store data must hold under concurrency. Any application-side check (preflight `SELECT`, in-memory duplicate cache) races with concurrent writers: two clients can both observe "no duplicate" and both commit. SQLite already enforces uniqueness atomically inside the write transaction through unique indexes; duplicating that authority in application code adds complexity without removing the race.

**Decision**: Users declare single-field and compound unique constraints once, at table level, via an optional `unique` array of field-path arrays in `schema.json`. Every constraint is compiled to a native SQLite unique index whose first column is `namespace_id`. SQLite is the sole enforcement authority for creates and updates; ZyncBase never pre-checks or caches uniqueness.

### Grammar and Semantics

- `unique` is a table-level array of non-empty arrays of field-path strings (same dot notation as `required`). A one-element inner array is a single-field constraint; multiple elements form one compound constraint.
- Every path must resolve to a stored user field in the same table; system fields cannot be named. Repeating a field within one constraint is invalid, as is declaring the same field set twice (order-insensitive).
- Field order within a constraint is preserved because it controls SQLite index prefix usability.
- All currently storable field types are accepted; arrays use their canonical encoded representation. There is no field-level `"unique": true` alias — one table-level form covers single and compound constraints.
- Equality is SQLite equality over the stored column representation (case-sensitive text under default collation). Constrained components may be `NULL`; applications requiring present-and-unique values must also declare the field `required`.

### Namespace Scoping

Every generated index begins with `namespace_id`: equal values may coexist across namespaces but never within one. For `namespaced: false` tables all rows share namespace ID `0`, so the same index provides global uniqueness. There is deliberately no global-uniqueness override for namespaced tables: avoiding cross-tenant coupling and existence leakage is the safe default.

### Write Behavior

The writer classifies a set as create or update inside its transaction, so it sees every earlier write. The upsert conflict target remains `ON CONFLICT("id")`; a conflict on a user unique index therefore aborts the write instead of updating another row. An explicit batch rolls back as a whole, preserving all-or-nothing semantics; in a coalesced writer flush only the colliding write fails and the other writes commit. The colliding write rejects with public code `UNIQUE_CONSTRAINT_VIOLATED` (`validation`, non-retryable). Constraint names are not part of the wire contract.

### Migration Behavior

Adding, removing, reordering, or changing a constraint is an index migration. It is non-destructive, runs inside the startup transaction, and rolls back entirely on failure. Adding or changing a constraint over existing duplicate rows fails startup, and the developer must remove or merge the duplicates first. ZyncBase does not pick winners, delete rows, or rewrite values. Removing a constraint drops its managed index and permits future duplicates.

### Explicitly Rejected Alternatives

- **Preflight reads / duplicate caches** — reintroduce check-then-write races.
- **Global-on-namespaced uniqueness** — couples tenants and leaks existence.
- **Automatic deduplication during migration** — silent data loss.
- **Field-level `unique: true` alias** — parallel grammar for what one form expresses.
- **Named public constraints / stable public index names, partial indexes, expression indexes, configurable collations, deferrable constraints** — deferred until concrete requirements exist.

**Consequences**:
- Uniqueness holds under any level of client concurrency with no application coordination.
- Startup owns index lifecycle: migrations are the sole DDL owner, so index changes are atomic and persisted together with the schema they belong to.
- Every duplicate rejection reaches the writing client as a rejected write promise (ADR-018).

**Principles**: P-SBD, P-TSF

---

## ADR-022: Schema-Defined Actions and Ephemeral Remote Execution

Client-driven collaborative applications frequently require backend-enforced business logic: validating operations (checkout, inventory, matchmaking) or ingesting high-frequency ephemeral inputs (game controller movements, telemetry) without polluting SQLite storage or leaking commands to peer clients via presence.

**Decision**: Introduce **Actions** as a first-class top-level section in `schema.json`. Actions provide a schema-validated, integer-routed upstream messaging pipeline from clients to backend workers. An action's execution mode (synchronous RPC vs. asynchronous streaming) is determined declaratively by whether it defines a `returns` schema. An action's namespace and user identity come from an optional `scope` field that binds it to the existing store or presence scope.

### Grammar and Schema Definition

Actions are defined under the top-level `"actions"` key in `schema.json`:
- `params`: Object schema of input arguments with validation constraints (types, min/max, enums, patterns, nested objects, typed arrays).
- `required`: Action-level array of required param paths.
- `returns`: Object schema defining output fields for synchronous RPC, or `null`/omitted for asynchronous fire-and-forget actions.
- `scope`: `"store"` (default) or `"presence"` — selects the namespace scope that resolves the action's namespace and user identity.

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
      "params": {
        "cart_id": { "type": "string", "minLength": 1 }
      },
      "required": ["cart_id"],
      "returns": {
        "order_id": { "type": "string" },
        "remaining_coins": { "type": "integer", "minimum": 0 }
      }
    }
  }
}
```

Input validation runs inside the Zig engine before forwarding to workers; invalid payloads are rejected with `SCHEMA_VALIDATION_FAILED`. Return payloads are validated before delivery to the caller.

### Execution Semantics: Inherent Sync vs. Async

1. **Asynchronous (Fire-and-Forget / Stream)**:
   - When `returns` is `null` or omitted.
   - The server validates input constraints and immediately acknowledges the client (`0x00 OK`) on admission to the forward path.
   - The SDK returns `Promise<unknown>`, resolving to `undefined` on admission.
   - Never touches SQLite disk or WAL. Zero peer broadcasting. Delivery is **at-most-once**: no persistence, no redelivery, and no worker-failure feedback.
2. **Synchronous (RPC)**:
   - When `returns` defines a valid schema.
   - The server tracks the call by a server-minted execution id, routes it to a registered worker, awaits the worker's `ActionReply`, validates return fields, and forwards the response back to the client.
   - The SDK returns `Promise<unknown>`; the return shape is validated at runtime and typed action outputs await a future codegen pass.

Sync actions are orchestration, not transaction management. A multi-step action is not a transaction, and a sync reply remains a worker claim — not committed state. Workers that mutate store should await each write before replying, so the reply follows the commit, and must design around last-write-wins. The SDK never auto-retries action calls because a retried call may have already executed.

### Namespace Scope Binding

- Each action resolves namespace and user identity through its bound scope using the existing scope machinery (`StoreSetNamespace` / `PresenceSetNamespace`). There is no separate action scope, namespace message, or thread domain.
- Namespace admission uses the bound scope's rules: `storeFilter` for store-scoped actions, `presenceRead` for presence-scoped actions. Calls and registrations before bound-scope readiness fail with `SESSION_NOT_READY`.
- Registration and routing keys are `(scope, namespace_id, action_id)`.
- Switching the bound scope's namespace clears that scope's registrations for the connection, mirroring subscription invalidation (ADR-014). Workers re-register after a switch; the SDK routes each call through the action's bound scope.

### Authorization

- `authorization.json` gains a top-level `"actions"` array parallel to `"store"`: each rule is `{ "action": name | "*", "invoke": Condition, "register": Condition }`.
- `invoke` is evaluated pre-enqueue (accept phase) against `$session`, `$namespace`, and `$value` (the params payload). `register` gates `ActionRegister`. Denials return `PERMISSION_DENIED`.
- Rules are fail-closed. The implicit playground default allows `invoke` for `"*"` and denies `register` when no authorization file is configured; running a worker requires explicit authorization rules.
- A worker is any authenticated client whose `$session` satisfies the action's `register` rule; it is an ordinary client that additionally handles actions. Worker identity is a mapped claim, not a protocol handshake.
- A token refresh that changes the worker's projected claims closes the connection with `SESSION_CLAIMS_CHANGED`/`4007`. The worker reconnects and replays its registrations; `register` runs against the new `$session`, and a registration that no longer passes is rejected with `PERMISSION_DENIED`.
- This keeps authorization RAM-only inside the Zig core. ADR-016's rejection of external authorization processes stands: workers execute business logic, never permission truth.

### Worker Topology and Routing

- **Scope + namespace scoped**: Workers register in the resolved namespace of each action's bound scope.
- **Dynamic Registration**: Authenticated connections issue `ActionRegister` to advertise handled actions; the server validates the `register` rule and bound-scope readiness.
- **Round-Robin Balancing**: ZyncBase distributes incoming calls across all healthy workers registered for `(scope, namespace_id, action_id)`. Round-robin implies no sticky routing — workers must be stateless across invocations or share state explicitly.
- **Fail-Fast Semantics**:
  - No registered worker → `NO_ACTION_WORKER`.
  - Worker disconnects before replying → `WORKER_DISCONNECTED`; the worker's registrations are removed.
  - Worker exceeds the deadline → `ACTION_TIMEOUT`.

### Correlation and Timeouts

- `ActionCall` carries the client's per-connection envelope `id` (for the immediate response) and an optional `timeoutMs`. The server mints a unique execution id when forwarding; `ActionForward` carries that id with the bound-scope user id, and `ActionReply` echoes only the execution id. Client request ids are never used as cross-connection correlation keys. `ActionForward` also carries the caller's session claims projected through the action's schema `claims` list.
- Pending sync calls live in a bounded per-connection table owned by the connection's reactor. Entries are removed on reply, timeout, worker disconnect, caller disconnect, and scope change. A scope change rejects the pending call with `REQUEST_SUPERSEDED`; a caller disconnect delivers nothing because the connection is gone.
- The server owns the deadline (default 10s). A client-supplied `timeoutMs` may only shorten it. Expiry answers the caller with `ACTION_TIMEOUT` and removes the pending entry; the worker may still be executing. Timeout means "no response received", not "not executed".
- Worker-side cancellation (`AbortSignal`) is not part of this version; there is no cancel message.

### Threading and Delivery

- Routing, registration bookkeeping, correlation, and forward/reply encoding run on the uWS reactors under the ActionsService mutex. No new thread domain is introduced (ADR-006).
- There is no engine-side worker queue: forwarding uses normal connection sends, and a worker that cannot keep up with its uWS buffer is disconnected and must reconnect and re-register.
- All existing send invariants apply: sends happen on the connection's owning reactor, and handlers must not block it.

### Wire Protocol Integration

- **Integer Routing**: `SchemaSync` assigns dense integer action ids plus per-action flattened `params`/`returns` field dictionaries, a sync bitset, and per-action scope flags. `params` and `returns` travel over the wire as compact sparse field arrays `[field_index, value, ...]`.
- **Message Types**:
  - `0x30 ActionCall` (Client → Server)
  - `0x31 ActionForward` (Server → Worker)
  - `0x32 ActionReply` (Worker → Server; synchronous only)
  - `0x33 ActionRegister` (Worker → Server)
- `0x31` is server-only; application clients sending it are rejected with `INVALID_MESSAGE_TYPE`. `0x32` is accepted only from the worker the call was forwarded to; other senders are rejected. `0x33` (`ActionRegister`) is accepted from any client whose `$session` passes the action `register` rule. This extends the ADR-008 registry range beyond `0x29` to `0x33`.

### Consequences

- Completely eliminates the need to abuse the Presence system or SQLite store for upstream client-to-server messaging.
- Schema serves as the single source of truth for validation, execution mode, and scope binding.
- Sync actions add worker availability and round-trip latency to the caller's path; multi-step action logic is not transactional.
- Async actions are at-most-once, inherit the per-connection message rate limit, and provide no delivery or failure feedback.
- Clients write clean, boilerplate-free code (`client.actions.call(name, params)`). Action params/returns are schema-validated at runtime; typed action params/returns await action-aware codegen (today the generator covers the store schema only), so sync results are `unknown` and cast by the caller until then.
- Keeps the Zig core fast and lean: business logic stays in external worker processes (Node/Bun/Go) while ZyncBase acts as the high-speed binary multiplexer.

**Principles**: P-RTF, P-TSF, P-PPF, P-SBD, P-POM

---

## ADR-023: Conditional Writes and Atomic Increments

Last-write-wins (ADR-010) is the right default for collaborative fields, but it is the wrong answer for state transitions that must not lose an update. A balance decrement, an inventory reservation, a seat claim, and a checkout all depend on "the current value still permits this write". Before this decision, the only ways to express that were a schema-declared unique constraint (ADR-021, existence only) or a single-worker process that owns the authoritative state and is the only writer — which undercuts the "configure it, don't code it" model and does not survive a restart without rebuilding from the store. Actions make the gap worse: they are routed round-robin and their workers are stateless (ADR-022), so a worker cannot make read-modify-write safe by remembering the last value it saw.

**Decision**: Add two opt-in store primitives, evaluated by SQLite inside the writer's transaction:

1. **Conditional writes** — `store.set`, `store.remove`, and each batch operation accept an optional `if` predicate (`conditions` / `orConditions`, the existing query grammar). The write applies only if the predicate holds against the **existing** row.
2. **Atomic increments** — a single-field relative update, `SET field = field + delta`, for integer fields. The result must remain inside the field's declared `minimum` / `maximum` and must not be NULL or overflow.

Like every store write, both report write-phase outcomes (`WriteCommitted` / `WriteError`, ADR-018); state still reaches clients only through subscriptions (P-SAT).

### Conditional Write Semantics

- A conditional write is a compare-and-set on an existing row. It **never creates**. A conditional `set` on a missing row returns `PRECONDITION_FAILED`; an unconditional `set` keeps its upsert behavior. A conditional `remove` on a missing row returns `PRECONDITION_FAILED`; an unconditional `remove` keeps its success/no-op behavior.
- The predicate is evaluated against the pre-update row. `SET x = ? WHERE x = ?` sees the old value, as in standard CAS.
- The write guard is the AND of the collection's write rule and its **read** rule. A conditional write therefore requires read visibility on the target row. This prevents `if` from being used as a value oracle on rows the write rule exposes but the read rule hides. Classification is auth-first: a denied row returns `PERMISSION_DENIED` without evaluating the client predicate.
- A batch with per-op `if` is a multi-document compare-and-set: operations run in order, later operations see earlier uncommitted effects, and the first rejected operation rolls back the whole batch and reports its `batchIndex`.
- Conditional writes do not change LWW for unconditional writes, do not add a version column, and cost nothing on writes that do not use them.

### Atomic Increment Semantics

- One field per operation; multiple fields use multiple batch operations (the batch is already atomic).
- The field must be an integer, must not be a system field, must not have an `enum` constraint, and must not participate in a unique constraint. These are rejected at accept with `SCHEMA_VALIDATION_FAILED`.
- The SQL is one statement. The guard checks, in order: the stored value is an integer, the arithmetic result is an integer (SQLite overflows integer addition to REAL), and the result is within the declared bounds. A result that fails any check affects zero rows and is classified as `PRECONDITION_FAILED`; it is a rejection, not a transaction error.
- Increments never create. A missing row, a NULL stored value, an overflow, or a range violation is `PRECONDITION_FAILED`.
- The new value is delivered through the subscription delta, not the write response (P-SAT). An action that needs the resulting balance performs a post-commit read; that read is "balance now", possibly after later writes.

### Error Semantics

- The public code is `PRECONDITION_FAILED`, category `state`, non-retryable. It covers a failed `if`, a missing row, a NULL field, an overflow, and a range violation. The application may retry after re-reading and re-evaluating; the SDK must never auto-retry a write. Increments are not idempotent, and no write dedupe exists: a manual retry after an ambiguous connection failure or timeout may apply twice.
- A rejected operation produces no subscription delta. In the coalesced flush path a rejection is per-operation and other operations commit; in an explicit batch it rolls back the batch.

### Authorization and `$value`

`$value` for a conditional `set` remains the incoming value payload. For an increment, `$value` cannot have a consistent meaning: the delta is known before the write, while the resulting field value is known only after the write. Increment operations are therefore rejected when the collection's write rule references `$value` (`SCHEMA_VALIDATION_FAILED`). Use the schema's `minimum`/`maximum` and the `if` predicate for result invariants. A `$doc`-only write rule remains valid for increments.

### Wire and SDK Surface

- `StoreSet` / `StoreRemove` gain an optional `if` map. `StoreBatch` set/remove tuples gain an optional trailing `if`; the new increment tuple is `["i", path, fieldIndex, delta, if?]`.
- The SDK exposes `store.set` / `store.remove` / `store.batch` with `if`, and `store.increment(path, by, { if })`. Increment is a one-op batch. There is no `{ increment: n }` value form: nested write values are flattened by the SDK, and a map in value position would corrupt the field name.
- `store.create` does not accept `if`; creates are governed by schema constraints and `$value` authorization.

### Explicitly Rejected Alternatives

- **Version columns / OCC as the only primitive** — a user-declared `version` field plus `if: { version: { eq: n } }` already gives OCC without a system column. A built-in version adds a column, a migration, and a schema surface for what one predicate expresses.
- **Pre-read then write** — reintroduces the check-then-write race the writer exists to remove.
- **Post-write validation with rollback for increments** — a validation error in the coalesced flush transaction rolls back unrelated writes in the same flush. The bounds check belongs in the same `WHERE`, where failure is local and the statement count is unchanged.
- **Returning the resulting record from a write** — widens P-SAT into a second state channel. The caller reads after commit.
- **Floating-point increments** — deferred; integer counters are the concrete need and avoid drift and NaN semantics.
- **Write dedupe / idempotent retries** — deferred. Documented as a limitation; SDK does not auto-retry increments.

### Consequences

- The checkout and reservation patterns become safe without a single-writer worker, while multi-step business logic still requires a worker or a batch of per-op preconditions.
- Unique indexes remain the authority for existence invariants; conditional writes add state-transition invariants. Both run inside the writer's transaction.
- No schema keys and no migrations are added.
- The writer gains a failure-path classification probe (existence, auth, precondition); the happy path adds one SQL predicate and no extra statement.
- A conditional write on a row the session cannot read fails with `PERMISSION_DENIED`; workers that can write but not read must use unconditional writes.

**Principles**: P-RTF, P-POM, P-SAT, P-SBD, P-TSF, P-PPF, P-CIB

---

## ADR-024: Developer-Owned Schema Migrations

Startup used to migrate by comparing `schema.json` with SQLite's catalog. That approach could not see renames, removed tables, `required` changes, `namespaced` changes, tightened constraints, or type changes between types that share a SQL storage class. Removing a field crashed detection, and adding a reference field was refused as destructive. Changes that do lose data had no supported path: they were either refused outright or rebuilt without converting values. Destructive changes need a decision about the data that only the application developer can make. A database cannot infer it.

**Decision**: ZyncBase owns the shape and the developer owns the data. ZyncBase generates all DDL from `schema.json`. When a change can lose or reinterpret stored data, the developer writes a migration: a data-only SQL file that ZyncBase stages, constrains, runs, and verifies inside the startup transaction. Pending migrations apply automatically at server startup, before the server listens.

### Applied Schema Snapshot

- The database stores the schema it was last migrated to in `_zync_schema`. The stored form is the source schema JSON with whitespace removed and object key order preserved. Its SHA-256 hash identifies the schema.
- Startup diffs the stored schema against `schema.json` logically, field by field and table by table, by name. The SQLite catalog is checked against the layout each schema implies, which detects drift. The catalog is no longer the source of the diff.
- Every managed table is a SQLite `STRICT` table, so a value that cannot be stored losslessly in a column's declared type fails at the statement that wrote it.

### Change Buckets

The schemas alone determine the bucket. Data never does, so development and production make the same decision.

- **Auto**: lossless changes, applied automatically. Examples: add a table, add an optional field, change an index, relax a constraint, make a field optional, change `onDelete`. Rebuilds needed for these changes are generated.
- **Checked**: lossless in shape, but they can fail on existing data. Examples: add a unique constraint, add a required field, make a field required, retarget a reference, tighten a constraint. They apply automatically when the data complies. Otherwise startup fails with counts and sample ids, and the fix is a migration.
- **Migration-required**: data would be lost or reinterpreted. Examples: remove a field or table, change any type including array `items`, flip `namespaced`. Startup refuses until a migration exists.

### Migrations

- A migration is a folder `migrations/<UTC timestamp>_<name>/` with generated `before.json` and `after.json` and the developer's `migration.sql`.
- Migrations are one-time bridges for existing databases. Fresh databases are created from `schema.json`, and existing migrations are recorded as baseline. Applied migrations are recorded in `_zync_migrations`. History is linear, and applied migrations must not be modified.
- Before the file runs:
  - rebuilt and removed tables are renamed to `_zync_prev_<table>`
  - target tables are created empty in the `after` shape
  - foreign keys are disabled
- The file may only read data and write managed tables, prev tables, and `_zync_namespaces`. DDL, `PRAGMA`, transaction control, and `ATTACH` are rejected by a SQLite authorizer before any statement runs.
- Helper functions cover what plain SQL cannot produce without knowing ZyncBase's storage encoding: new document ids, canonical arrays, and unique monotonic timestamps. `zync_todo(...)` marks an unresolved decision in generated scaffolds, and any remaining use blocks the migration.
- Converting between the SDK's document-id strings and stored ids is not offered in SQL. A string field becomes a reference by expand/contract: add a new reference field, backfill it through the SDK, then remove the old field in a later migration.
- **Row guard**: after the file runs, every row still in `_zync_prev_<table>` must exist by `id` in `<table>`. A removed table's prev table must be empty. Rows are dropped on purpose only by deleting them from the prev table, so every intentional loss is a visible SQL statement and accidental loss still fails.
- After the file, ZyncBase verifies the following before committing:
  - unique indexes
  - foreign keys
  - STRICT types
  - canonical arrays
  - booleans
  - schema constraints on every validated row
  - the catalog layout

### Versions

`version` is strict `X.Y.Z`. Versions never decrease. A deployment that contains a migration-required change must raise the major version relative to the database's applied version, because the major version is the signal clients receive. `SchemaSync` carries the version.

### Failure and Rollback

- One startup run, covering all pending migrations and auto steps, is one transaction. The database reaches the target schema or stays exactly as it was.
- When a developer migration is pending, a verified `VACUUM INTO` snapshot is written next to the database first. There are no down migrations: rollback is a restore of that snapshot.

### Explicitly Rejected Alternatives

- **Down migrations**: SQL cannot restore dropped data. The snapshot is the honest rollback.
- **Replaying migration history on fresh databases**: history drifts from the schema and needs squashing. Fresh databases are built from `schema.json`.
- **Row-count or table-level loss directives** (comments, manifests, SQL flags): they allow the accidental loss the guard exists to catch.
- **Automatic type coercion**: guessing conversions is silent data corruption. Even integer → number rounds above 2^53.
- **`allowDestructive`, `--force-schema`, environment modes**: a flag that drops data in production is a footgun. Discarding development data is an explicit `zyncbase reset`.
- **Developer-written DDL**: the shape must match what ZyncBase generates, or runtime SQL, indexes, and validation drift.
- **Data-dependent classification**: an empty development table would pass where production fails.
- **Online or background migrations**: deferred. A single-node startup window is simpler and is already exclusive.

**Consequences**:
- Every schema change is detectable, and no supported path loses data without an explicit statement.
- Startup can take time proportional to the affected tables: rebuilds, validation, and the snapshot. Operators must allow for it.
- `migrate status`, `migrate new`, `migrate check`, `migrate apply`, and `reset` become part of the CLI.
- Databases created before this decision are not migrated and must be recreated.
- Future schema grammar changes must keep stored snapshots parseable, or ship a snapshot upgrade with a layout bump.

**Principles**: P-SOT, P-SBD, P-POM, P-PPF, P-SHF, P-TSF
