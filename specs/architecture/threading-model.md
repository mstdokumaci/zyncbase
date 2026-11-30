# Threading Model

ZyncBase requires at least two CPU cores and assigns network connections, writes, reads, presence, and notifications to separate thread domains. A single writer preserves transaction order while reader workers handle independent queries.

## Thread Domains

| Domain | Count | Responsibility |
|---|---|---|
| Event loops | Up to 4, limited by CPU cores | Own client connections and dispatch requests. |
| Writer | 1 | Serializes database mutations. |
| Checkpoint worker | 1 | Runs WAL checkpoints outside the writer path. |
| Presence worker | 1 | Owns ephemeral presence state. |
| Reader pool | Variable, up to 4 | Runs independent database reads. |
| Notification workers | Variable | Deliver subscription and presence changes. |

The event-loop and reader-pool counts are bounded by available CPU capacity. The fixed writer, checkpoint, and presence domains keep ownership predictable.

## Request Flow

An event loop receives a request and routes it by operation. Writes go to the writer and become visible after commit. Queries run in the reader pool. Presence updates go to the presence worker. Committed changes and presence updates flow to notification workers, which deliver them through the owning event loops.

Subscriptions use the same query semantics as one-shot reads. The subscription engine sends an initial result, then sends changes as records enter, leave, or change within the result.

## Ownership Boundaries

- Each event loop owns its client connections.
- The writer is the only thread that mutates SQLite state.
- Reader workers run independent queries and return results to the owning event loop.
- Presence state stays in its own worker and does not enter SQLite.
- Cross-domain work passes through queues; workers do not mutate another domain's state directly.

This topology avoids pinning a namespace to a thread. Each domain can serve work from any namespace while keeping one owner for mutable state.

## Related Specifications

- [ADR-006: Deterministic Thread Budget](./adrs.md#adr-006-deterministic-thread-budget-architecture)
- [Implementation Threading](../implementation/threading.md) — Source files, queues, and synchronization invariants.
