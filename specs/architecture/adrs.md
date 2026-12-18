# Architecture Decision Records

Each record preserves the problem, the chosen direction, the reason for the choice, and its consequences.

## ADR-001: Zig as the Implementation Language

**Context:** The core engine needs native performance, predictable memory use, direct OS threading, and access to mature C libraries.

**Decision:** Implement the core engine in Zig.

**Rationale:** Zig compiles to native code without a managed runtime, exposes memory and allocation choices to the program, and supports direct C interoperability. Its thread model fits the server's explicit ownership of work across CPU cores.

**Consequences:** ZyncBase ships as a native server binary with no runtime dependency. The project owns memory safety and must keep sanitizer coverage as part of development.

**Principles:** P-RTF, P-PPF.

---

## ADR-002: Vertical Scaling as the Scaling Strategy

**Context:** A database's scaling model shapes its consistency rules, storage choice, and operating model.

**Decision:** Use the CPU cores of one node. Clustering, replication, and distributed state are outside the product scope.

**Rationale:** One node gives every write a single order without consensus or conflict resolution across replicas. Avoiding distributed coordination keeps operations and deployment simpler while the target workloads fit on a well-provisioned server.

**Consequences:** ZyncBase's consistency guarantees depend on one server ordering writes. Applications that need multiple nodes provide routing and coordination outside ZyncBase.

**Principles:** P-PPF, P-SHF, P-VSF.

---

## ADR-003: Configuration-First Design (Zero-Zig)

**Context:** Application teams should be able to deploy and operate ZyncBase without systems programming expertise.

**Decision:** Configure server settings, data schemas, and authorization rules with `zyncbase-config.json`, `schema.json`, and `authorization.json`.

**Rationale:** JSON is readable, versionable, and easy to review in a team's normal development workflow. Keeping application-specific code outside the engine makes ZyncBase a configurable service rather than an embedded application runtime.

**Consequences:** The engine supports declarative behavior. Custom business logic and permission calculations that exceed that model stay in application services or trusted identity claims.

**Principles:** P-SHF, P-TSF, P-DES.

---

## ADR-004: Performance Targets

**Context:** Performance goals need measurable limits so they can guide design and capacity planning.

**Decision:** Treat these targets as architectural constraints:

| Metric | Target | Measurement |
| :--- | :--- | :--- |
| Concurrent connections | 100,000+ | Sustained |
| Requests per second | 200,000+ | Mixed workload |
| Latency, p50 | < 1 ms | In-memory operations |
| Latency, p99 | < 10 ms | Including disk |
| Memory per connection | < 1 KB | Excluding buffers |
| Binary size | < 15 MB | Stripped |
| Cold start | < 100 ms | Until ready |

**Rationale:** Binding targets keep throughput, tail latency, memory use, and deployment size in view while the system is designed. Designs that cannot meet the relevant limits are redesigned or deferred.

**Consequences:** These values are design goals to measure against, not release guarantees for every machine or workload.

**Principles:** P-PPF, P-VSF.

---

## ADR-005: SQLite as the Storage Engine

**Context:** The product needs transactional persistence without requiring a separate database service.

**Decision:** Use SQLite as the only persistent store, in WAL mode.

**Rationale:** SQLite provides ACID transactions in a single-file database without requiring a separate service. WAL mode lets readers continue while one writer commits, which makes the multi-threaded read path viable. Batching supplies write throughput without parallel writers. This fits the single-node target; adding remote storage would introduce infrastructure and consistency contracts outside that model.

**Consequences:** Writes are serialized through one ordering point, and storage does not scale across nodes. Applications that need a different database backend use another service or product.

**Principles:** P-SHF, P-PRC, P-PPF, P-SOT.

---

## ADR-006: Deterministic Thread Budget Architecture

**Context:** Network handling, persistence, presence, and subscription work compete for CPU time on a multi-core server.

**Decision:** Require at least two CPU cores. Assign work to fixed thread roles and derive bounded worker counts from available CPU cores. Keep the network reactor count capped.

**Rationale:** Predictable ownership avoids one subsystem consuming all available threads and makes resource use consistent across deployments. Deriving worker capacity from the host gives the engine parallelism without adding configuration knobs that can create unstable combinations.

**Consequences:** The server's available concurrency follows its CPU count and built-in limits. Small development and CI machines must meet the minimum supported core count.

**Principles:** P-PPF, P-RTF.

---

## ADR-007: uWebSockets as the Network Layer

**Context:** The server's connection and throughput goals require an event-driven WebSocket layer with low per-connection overhead.

**Decision:** Use uWebSockets for WebSocket transport, connection management, and event-loop reactors.

**Rationale:** Its event-loop model fits the server's reactor ownership, and its throughput and memory profile support the connection targets. The library is used in production systems, which reduces the amount of transport behavior ZyncBase must build itself.

**Consequences:** Network callbacks follow the library's event-loop model. The server's native integration must preserve that ownership boundary.

**Principles:** P-PPF, P-VSF.

---

## ADR-008: Wire Encoding

**Context:** Real-time messages need compact encoding and efficient parsing, while the client schema is not fixed at SDK build time.

**Decision:** Use MessagePack for production messages, retain JSON for development inspection, and disable WebSocket message compression.

**Rationale:** MessagePack keeps payloads compact without requiring generated protocol stubs. Compression would add CPU work to the message path; a bounded, non-recursive parser gives the server a clear defense against deeply nested input.

**Consequences:** Server and SDK must agree on one binary contract. Protocol changes require coordinated updates, and development inspection uses the JSON mode rather than changing the production format.

**Principles:** P-PPF, P-SBD.

---

## ADR-009: Integer Routing Architecture

**Context:** Developer code benefits from readable collection and field names, while sending those names repeatedly increases message size and lookup work.

**Decision:** Keep names in the developer API and map them to integer identifiers for routing within a client session.

**Rationale:** The schema supplies the name-to-identifier mapping once, so later messages can remain compact without exposing numeric identifiers to application code.

**Consequences:** The schema's declaration order is significant to the session dictionary. Applications use names and leave routing identifiers to the SDK and server.

**Principles:** P-PPF.

---

## ADR-010: Conflict Resolution — Last Write Wins

**Context:** Concurrent edits to the same field need one predictable result.

**Decision:** Resolve competing writes by server-assigned order; the latest accepted write determines the field value.

**Rationale:** A single ordered writer makes "latest" unambiguous. Field-level replacement is easy to reason about and avoids the traversal and conflict rules required by nested merges.

**Consequences:** Applications that need merge semantics, such as collaborative text editing, model those semantics in application data or use a separate merge strategy.

**Principles:** P-RTF, P-PPF.

---

## ADR-011: Data Ownership and Namespace Tenancy

**Context:** Collaborative applications need a consistent tenant boundary and a way to associate stored records with authenticated identities.

**Decision:** Give each ordinary document a namespace and an owner. Let collections opt into global data, and keep external-subject-to-user identity mapping in the reserved users collection.

**Rationale:** Namespace and ownership are part of the data model, so reads and writes can apply the same isolation rules. An explicit global setting supports shared reference data without weakening tenant defaults.

**Consequences:** Queries and writes are scoped consistently. Applications that need cross-tenant sharing choose a global collection deliberately.

**Principles:** P-SHF, P-DES.

---

## ADR-012: Typed Array Fields as Canonical Sorted Sets

**Context:** Arrays commonly represent tags, roles, and labels, where order and duplicate values do not carry meaning.

**Decision:** Treat schema-defined typed arrays as sorted, duplicate-free sets.

**Rationale:** Canonical values make equality and membership behavior predictable and give the server one representation to validate and compare. The dominant array use cases do not need insertion order.

**Consequences:** Writes discard order and duplicates; reads return the canonical set. Applications that need ordered lists should model that ordering explicitly.

**Principles:** P-TSF, P-RTF.

---

## ADR-013: Query Language

**Context:** TypeScript developers need a query syntax that fits naturally with application objects and can be checked against generated schema types.

**Decision:** Use a Prisma-inspired JSON query syntax with implicit AND and a defined set of comparison, membership, and string operators.

**Rationale:** A structured object syntax composes with TypeScript values and generated types better than string expressions. Keeping the language bounded makes filters portable between the server and SDK and lets the subscription engine evaluate the same query model as writes arrive. SQLite includes FTS5, which was considered during storage selection, but exposing it here would need a separate planner from the subscription evaluator. Regex is excluded because untrusted patterns can cause ReDoS; cross-collection joins break subscriber grouping; computed fields belong to application logic.

**Consequences:** Regex search, full-text search, and cross-collection joins are outside the query language. Applications use dedicated search systems or their own computed data for those needs.

**Principles:** P-TSF, P-PPF, P-SBD.

---

## ADR-014: Unified Subscription Engine

**Context:** A subscription combines an initial result with later changes, and both must describe the same query state.

**Decision:** Use one engine to manage initial query snapshots and subsequent subscription updates.

**Rationale:** Re-running each query after every write would repeat work in proportion to the number of active subscriptions. Keeping query state warm lets the server apply changes consistently and share work between equivalent subscriptions.

**Consequences:** Reads and live updates share one lifecycle and one view of query semantics. The engine's state and update rules are central to subscription correctness.

**Principles:** P-RTF, P-PPF.

---

## ADR-015: Scoped Session Management

**Context:** An open WebSocket does not yet prove identity or establish the namespace required for data operations.

**Decision:** Track transport connectivity separately from session readiness. Resolve identity and the required store or presence scope before accepting operations.

**Rationale:** Data operations need verified identity and namespace context. Performing resolution asynchronously keeps the network reactor available while the server prepares that context.

**Consequences:** Clients wait for the relevant scope before using its operations, and reconnect completion includes restoring active scopes.

**Principles:** P-SHF, P-RTF.

---

## ADR-016: Authentication, Authorization, and the Trust Boundary

**Context:** ZyncBase needs tenant isolation and object ownership without becoming an identity provider or embedding arbitrary application logic in the database.

**Decision:** Act as a resource server: validate external identity tokens, project verified claims into the session, and enforce declarative JSON authorization rules.

**Rationale:** The identity provider already owns authentication and complex permission calculations. ZyncBase can enforce trusted claims and row-level rules without external calls or hidden membership queries on the data path.

**Consequences:** Applications calculate complex permissions before requests reach ZyncBase. The server remains responsible for rejecting requests that fail configured rules.

**Principles:** P-SHF, P-DES.

---

## ADR-017: Strict SDK API Surface — `store` vs `presence`

**Context:** Durable application records and short-lived peer-awareness state have different lifetimes and consistency expectations.

**Decision:** Expose durable records through `client.store` and ephemeral state through `client.presence`.

**Rationale:** Separate namespaces make persistence and lifecycle visible in types and call sites. A developer can tell which state survives disconnects by the API used to access it.

**Consequences:** Store and presence have separate schemas, authorization, and lifecycle rules. Presence is not a substitute for durable application data.

**Principles:** P-TSF, P-CIB.

---

## ADR-018: Mutation Outcomes and Optimistic Local State

**Context:** Subscriptions show shared state, but the client that issued a write also needs a definite success or failure result and a responsive UI.

**Decision:** Resolve each store write when the writer commits it, reject it on failure, and show pending writes optimistically in the issuing client's subscriptions.

**Rationale:** A promise that resolves at commit gives the caller a reliable point after which the write succeeded. Applying the pending value locally keeps the interface responsive while the server remains authoritative for committed state.

**Consequences:** A resolved write reflects committed data; a rejected write removes its optimistic value. Subscription consumers can distinguish pending values from committed values.

**Principles:** P-RTF, P-TSF.

---

## ADR-019: Error Taxonomy and SDK Error Handling

**Context:** Connection failures, access denials, invalid data, and resource limits require different application and retry behavior.

**Decision:** Classify errors into stable categories and use the category to determine retry and escalation behavior.

**Rationale:** Applications can handle meaningful failure classes instead of parsing raw strings. The SDK can retry transient failures while leaving permanent failures to the caller.

**Consequences:** Public error codes and retry policy form a stable SDK contract. Internal failures still need an explicit mapping before they reach clients.

**Principles:** P-TSF, P-SBD.

---

## ADR-020: Typed Two-Tier Presence System

**Context:** Collaborative applications need both participant-specific awareness and state shared by everyone in a namespace.

**Decision:** Define presence fields in the schema and provide per-user and namespace-shared tiers, both held in memory.

**Rationale:** The two scopes match distinct coordination patterns: each participant owns their own cursor or status, while the room can share a current slide or mode. Schema validation keeps these transient values consistent across clients.

**Consequences:** Presence is ephemeral and is lost when the server restarts. Shared presence remains separate from durable store records.

**Principles:** P-RTF, P-TSF, P-PPF, P-SBD, P-CIB.

---

## ADR-021: Namespace-Scoped User Unique Constraints

**Context:** A uniqueness rule should prevent collisions within one tenant without blocking another tenant from using the same value.

**Decision:** Scope unique constraints to a document's namespace by default. Global collections use database-wide uniqueness.

**Rationale:** The default follows the same isolation boundary as reads and writes. Applications can still choose global uniqueness when the data itself is shared across tenants.

**Alternatives considered:** Preflight reads and duplicate caches would reintroduce check-then-write races. Global uniqueness on namespaced collections would couple tenants and reveal collisions across them. Automatically deduplicating during migration could silently discard data. A field-level `unique` alias would give the same rule a second grammar. Named public constraints, partial or expression indexes, configurable collations, and deferrable constraints were deferred until concrete use cases justify that surface.

**Consequences:** The collection's namespace setting determines the scope of uniqueness. Duplicate writes fail as write errors.

**Principles:** P-SBD, P-TSF.

---

## ADR-022: Schema-Defined Actions and Ephemeral Remote Execution

**Context:** Collaborative applications need backend-validated business operations and a route for high-frequency ephemeral input without placing application logic in the core engine.

**Decision:** Declare actions in the schema and route calls from clients to backend workers. A declared return shape makes the action request-response; an action without a return shape is a stream.

**Rationale:** Schema declarations give clients and workers one shared contract for names, parameters, and results. Separating calls from streams supports both bounded business operations and transient event flows.

**Consequences:** Actions are private between callers and workers and do not create store transactions. Applications await store commits before returning results that depend on those writes.

**Principles:** P-RTF, P-TSF, P-PPF, P-SBD, P-POM.

---

## ADR-023: Conditional Writes and Atomic Increments

**Context:** Last-write-wins is a useful default for collaborative fields, but counters and guarded state transitions must not lose updates in read-modify-write races.

**Decision:** Provide opt-in conditional writes and atomic increments, evaluated as part of the serialized write transaction.

**Rationale:** The server can check a precondition or apply a numeric delta against the latest committed row before accepting a write. This gives applications concurrency-safe updates without adding distributed coordination.

**Alternatives considered:** A built-in version column would add a system field and migration for behavior a user-declared field and `if` predicate already provide. A pre-read followed by a write would preserve the race. Post-write increment validation with rollback could also roll back unrelated writes in the same flush; checking bounds in the write predicate keeps the failure local. Returning the updated row would create a second state-delivery path. Floating-point increments were deferred because integer counters meet the need without precision drift or NaN rules. Write deduplication and idempotent retries were deferred because they require a separate request identity and retention contract.

**Consequences:** Applications choose these operations when a field needs a guard or arithmetic update. Failed preconditions reject the write without applying it.

**Principles:** P-RTF, P-POM, P-SAT, P-SBD, P-TSF, P-PPF, P-CIB.

---

## ADR-024: Developer-Owned Schema Migrations

**Context:** Comparing two schema files can identify structural changes, but it cannot infer how application data should be transformed when a field changes meaning or disappears.

**Decision:** Generate structural changes from `schema.json` and let developers supply data-only migrations for transformations that require application knowledge.

**Rationale:** The engine can safely own table shape, while only the application developer knows how old values should map to the new model. Requiring an explicit data migration keeps that choice reviewable and prevents silent data loss.

**Alternatives considered:** Down migrations cannot restore dropped data; rollback restores a verified snapshot instead. Replaying migration history for fresh databases would drift from the current schema and require squashing, so fresh databases are built from `schema.json`. Automatic type coercion can silently corrupt values; even integer-to-number conversion rounds values above 2^53. Data-dependent classification could let an empty development database pass a change that fails in production. Row-count or table-level loss directives (comments, manifests, or SQL flags), `allowDestructive`, `--force-schema`, and environment-specific destructive modes would weaken the data-loss guard; development data can be discarded explicitly with `reset`. Developer-written DDL could drift from schema-generated tables, indexes, and validation. Online or background migrations were deferred because startup already provides an exclusive window on this single-node system.

**Consequences:** No schema change silently drops or rewrites data without an explicit developer migration. Schema changes and data transformations are applied together at startup. Migration review becomes part of schema changes, and startup can take time proportional to the affected tables.

**Principles:** P-SOT, P-SBD, P-POM, P-PPF, P-SHF, P-TSF.

---

## ADR-025: Pattern-Registered Action Dispatchers

**Context:** Action workers are bound to one namespace. Unless an application server starts a worker first, a namespace with no running worker fails its first call with `NO_ACTION_WORKER`.

**Decision:** Only service sessions may register actions, and the `register` authorization rule is removed. A service session registers actions either for its bound namespace or for a namespace pattern. A call with no worker registered for its namespace goes to a matching pattern registration. That registration is chosen by hashing the namespace, so one namespace keeps reaching the same dispatcher. The forward carries the namespace, and the dispatcher runs the handler with its own client for that namespace. Workers can unregister before disconnecting, so their in-flight calls drain.

**Rationale:** Actions run backend-validated logic. A handler in a user session would be untrusted code whose results callers cannot tell apart from a backend's. Limiting registration to services also makes patterns safe, because a pattern registration receives calls from every matching namespace. The server already routes calls, so a pattern key keeps worker startup in the application and adds no orchestration messages. Per-namespace clients keep each client's store scope bound to one namespace.

**Alternatives considered:** Holding calls on the server while a provider starts a worker needs four demand messages, held-call state, failover routing, and admission limits; its only gain is safe re-routing when a provider crashes during startup. Keeping the `register` rule would let user sessions handle actions, and patterns would have to evaluate it without a namespace. Counting active namespaces and pushing active/idle edges does not start a worker. A lobby action handshake makes every application reinvent the same protocol. Round-robin across dispatchers would split one namespace's calls across processes.

**Consequences:** Applications can serve per-namespace actions without an app server. Handlers cannot run in user sessions; a worker that should not hold the service secret receives short-lived service tokens from a backend. Exact registrations take precedence over patterns, so existing workers keep working. Cold-start time counts against the call deadline. A dispatcher crash fails its in-flight sync calls with `WORKER_DISCONNECTED`, like any worker crash.

**Principles:** P-RTF, P-POM, P-PPF, P-SBD.
