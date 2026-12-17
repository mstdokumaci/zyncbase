# Core Principles

ZyncBase follows thirteen principles across identity, performance, developer experience, trust, and correctness. Each has a stable `P-XXX` identifier.

## Foundation: Identity and Business Model

1. **P-RTF (Real-time First):** ZyncBase is a real-time collaborative database. Every architectural choice prioritizes low-latency, event-driven state propagation.

2. **P-CIB (Collaboration is Built-in):** Presence, conflict resolution, and real-time sync shape the protocol, storage, and authorization model.

3. **P-SHF (Self-Hosting First):** Operators run ZyncBase on infrastructure they control. A single server binary and SQLite persistence keep deployment simple.

4. **P-PRC (Predictable Costs):** ZyncBase has no per-operation pricing. A single VPS should support an application from prototype through production.

## Performance and Scale

5. **P-PPF (Predictable Performance):** Every operation has documented latency bounds and predictable complexity. The engine excludes operations whose costs cannot be bounded.

6. **P-VSF (Vertical Scaling First):** ZyncBase uses the CPU, memory, and I/O of one machine efficiently. Its scaling model is a single node.

7. **P-SBD (Secure by Default):** Input validation and safe defaults are built in. Weakening a security boundary requires an explicit choice.

## Developer Experience

8. **P-TSF (TypeScript-First):** TypeScript is the primary SDK language. The SDK generates precise types from the schema, and the wire protocol supports static analysis at build time.

9. **P-FAC (Framework-Agnostic Core):** The wire protocol is language-neutral. React and Solid integrations stay thin and idiomatic over the core SDK. Do not add framework-specific behavior to the wire protocol.

10. **P-DES (Declarative Security):** Version-controlled JSON defines authorization and validation rules. The identity provider handles complex relational permission calculations; ZyncBase enforces those decisions at the resource boundary.

## Trust and Correctness

11. **P-POM (Primitives over Magic):** System capabilities are visible, composable primitives. `users`, `owner_id`, and namespaces are explicit parts of the data and routing model.

12. **P-SOT (SQLite as the Source of Truth):** SQLite owns persistent state. In-memory subscriptions and identity maps are performance caches; a restart reconstructs application state from SQLite.

13. **P-SAT (Subscriptions as Authority for Client State):** Subscriptions deliver committed client-visible records. Write outcomes report commit status. The SDK may show pending writes as a reversible overlay until subscriptions confirm them.
