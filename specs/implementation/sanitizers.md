# Sanitizers

**Drivers**: [Threading](./threading.md), [Memory Strategy](./memory-strategy.md)

ZyncBase uses runtime sanitizers to enforce concurrency safety, prevent data races, and guarantee leak-free memory operations during testing and CI execution.

---

## Source Files

| File/Context | Responsibility |
|------|----------------|
| `build.zig` | Configures compiler instrumentation options for sanitizers (`-fsanitize=thread`). |
| `src/memory/strategy_test.zig` | Isolated-GPA leak probing for the arena/connection pools (capacity reuse, concurrent access). |
| `src/queues/mpsc_queue_thread_safety_test.zig` | Stresses cross-thread MPSC send-queue behavior under TSan. |
| `src/queues/spmc_blocking_queue_thread_safety_test.zig` | Stresses blocking fanout queues under TSan. |
| `src/subscription/fanout_thread_safety_test.zig` | Stresses multi-loop fanout arenas, close/reentrant close, delta-before-outcome and read-after-write under TSan. |
| `src/actions/service_thread_safety_test.zig` | Stresses cross-loop action events, worker disconnects, and caller scope invalidation under TSan. |

---

## Sanitizer Invariants

- **ThreadSanitizer (TSan)**: Enforces serialized writes (SWMR model), detecting unsynchronized memory access between parallel read threads and the writer thread.
- **DebugAllocator**: Enforces leak-free execution in debug builds. The allocator logs an error if memory is not released before program exit.
- **Address Stability**: Live threads/mutexes must remain at stable heap/arena addresses. Live synchronization objects must never be bit-copied, which triggers panic failures.
- **Self-Healing Pools**: Releasing non-acquired items back to the `IndexPool` must cause immediate runtime assertions.

---

## CI Verification Rules

- **Zero Race Tolerance**: Any TSan warning emitted to `stderr` during testing is treated as a CI failure.
- **Zero Leak Tolerance**: The presence of any memory leak report from GPA at exit fails the build pipeline.
- **Command coverage**: `bun run test:tsan` runs `zig build test -Dsanitize=thread --summary all --error-style minimal`. `bun run test:safe` runs the safe-mode Zig test suite.
- No Valgrind step runs in this repository. Do not claim Valgrind coverage.

---

## Related Specifications

- [Threading](./threading.md)
- [Memory Strategy](./memory-strategy.md)
