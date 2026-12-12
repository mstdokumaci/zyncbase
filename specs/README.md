# ZyncBase Maintainer Specifications

This directory contains the internal architectural decisions and implementation specifications for ZyncBase maintainers and contributors.

For user-facing developer documentation, guides, operations, and public API contracts, see [`../docs/index.md`](../docs/index.md).

## Documentation Index

### [Architecture](./architecture/README.md)
Core principles and long-term architectural decisions.
- [Core Principles](./architecture/core-principles.md) — The principles that guide ZyncBase's design.
- [Architecture Decisions (ADRs)](./architecture/adrs.md) — Record of major technical choices.
- [Architecture Components](./architecture/README.md#architectural-component-specs) — Threading model overview.

### [Implementation](./implementation/README.md)
Technical specs for the server core and internal systems.
- [Wire Protocol](./implementation/wire-protocol.md) — MessagePack & WebSocket binary contract.
- [Security Implementation](./implementation/security.md) — Detailed auth and networking specs.
- [Core Engine](./implementation/threading.md) — Threading, memory, and cache internals.

---
