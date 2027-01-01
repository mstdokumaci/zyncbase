---
title: Benchmarks & Sizing
description: Single-node 10k, 50k, and 100k-client benchmark results, latency, resource footprint, and sizing guidance for ZyncBase.
---

# Benchmarks & Sizing

This benchmark replays filtered store subscriptions, writes, presence, and isolated namespaces against one ZyncBase server. It measures server resource use and fanout, plus client-observed latency during synchronized bursts.

The 50,000-client reference run used five isolated namespaces on a 12-logical-CPU host. The server averaged about 3.0–3.1 cores and 1.24–1.33 GB RSS. Store fanout reached 5.4–5.9M messages/s; presence fanout reached 4.2–5.7M messages/s. Each store create produced 1,875 fanout messages and each update produced 3,375. Client-observed store p99 during the burst was 0.84–1.04 s.

A 100,000-client stress run completed across ten namespaces; see [100k-client stress run](#100k-client-stress-run).

## Workload

Each 10,000-client unit is four roles of 2,500 clients:

- two rooms, two tables (`items`, `events`)
- filters A/B per table
- 100 creators, 100 updaters, 100 user-presence writers, 100 shared-presence writers, and 2,100 passive subscribers per role
- individual `StoreSet` frames
- three presence ticks
- a 100 ms convergence window with no inbound frames

`--shards N` runs N of these units under one server. Each shard gets its own store and presence namespaces. The isolation probe writes in shard 0 and confirms zero cross-namespace frames.

## Results

Measured 2026-12-16 at commit `736a09b400b34700c74bcc8bda56ec4ca913d087` on an AMD Ryzen 5 3600 with 12 logical CPUs, 32 GB RAM, and WSL2. The server used Zig 0.17.1 ReleaseFast with four uWS reactors (`min(cpu_count, 4)`). The corpus matches the current schema; its workload structure and per-write multipliers are unchanged. Each size ran three times; ranges show min–max. CPU, memory, and store figures come from runs without latency probes. Presence, workload totals, and client latency come from separate runs with `BENCH_LATENCY=1`.

The runs use default security limits. The harness raises `maxConnections` to fit the load and latency-probe headroom; rate, query, request-size, subscription, and origin checks remain enabled.

CPU, RSS, and message counts are measured on the server. Latency is measured at loopback clients and includes server fanout queueing. Wide-area network and device time are outside this measurement.

| | 10k | **50k (reference)** | 100k |
|---|---:|---:|---:|
| clients | 10,000 | **50,000** | 100,000 |
| namespaces | 1 | **5** | 10 |
| server CPU (run avg) | ~2.25–2.34 of 12 cores | **~3.0–3.1** | ~3.35–3.44 |
| server peak RSS | ~0.16–0.24 GB | **~1.24–1.33 GB** | ~2.23–2.45 GB |
| server RSS per 1k clients | ~15–23 MB | **~24–26 MB** | ~22–24 MB |
| store messages | 2.10 M | **10.5 M** | 21.0 M |
| messages per create | 1,875 | **1,875** | 1,875 |
| messages per update | 3,375 | **3,375** | 3,375 |
| store fanout rate | ~5.1–5.9 M/s | **~5.4–5.9 M/s** | ~4.3–4.5 M/s |
| presence messages | 0.09–0.12 M | **0.68–0.98 M** | 1.74–2.19 M |
| presence fanout rate | ~0.26–0.36 M/s | **~4.2–5.7 M/s** | ~10.0–12.1 M/s |
| workload messages | ~2.19–2.22 M | **~11.2–11.5 M** | ~22.7–23.2 M |

Store and presence counts report server fanout frames (`sent - write/set acks`), not client callback invocations. Presence is state-based and the server may coalesce updates, so measured totals can fall below the per-write multiplier. Presence fanout rate divides total fanout by the combined presence-phase durations; phase boundaries, coalescing, and convergence-window spillover make it an estimate.

### Burst fanout drain latency

Steady-state single-row writes without massive fanout commit in low single-digit milliseconds. The table below measures end-to-end subscriber delivery during a synchronized write storm, where every create emits 1,875 outbound messages and every update emits 3,375 outbound messages (draining 2.1M, 10.5M, and 21.0M total store frames across the four uWebSockets reactors):

| | 10k | **50k** | 100k |
|---|---:|---:|---:|
| store create p50 | 0.12 s | **0.49–0.55 s** | 1.16–1.30 s |
| store create p99 | 0.17 s | **0.84–0.86 s** | 1.99–2.12 s |
| store update p50 | 0.08–0.10 s | **0.48–0.59 s** | 1.22–1.38 s |
| store update p99 | 0.15–0.17 s | **0.85–1.04 s** | 2.06–2.65 s |

Burst drain latency is measured from the start of the synchronized write wave until the matching delta arrives at loopback subscribers, including server fanout queueing across millions of frames. All 100k p99 values remained below 3 s (observed maxima: 2.06–2.77 s).

### 100k-client stress run

100,000 clients completed across ten isolated namespaces. At this scale, store fanout measured 4.3–4.5M messages/s; client-observed create p99 was 1.99–2.12 s and update p99 was 2.06–2.65 s. The run measures ten namespaces of 10,000 clients each; a single namespace with 100,000 subscribers is a different workload and needs its own benchmark.

## Sizing guidance

For apps with filtered subscriptions, presence, moderate writes, and fanout to thousands of subscribers on one node, use 50k concurrent clients as a measured reference point.

Estimate your fanout:

```text
writes/s × matching subscribers per write
+ presence updates/s × room subscribers
```

The 1,875 messages per create and 3,375 per update are specific to this corpus. For workloads approaching 5.4–5.9M store fanout messages/s, adapt the schema, filters, and rates in the harness, then run it on your hardware.

This workload used about 24–26 MB of server RSS per 1,000 connected clients, roughly 1.24–1.33 GB at 50k and 2.23–2.45 GB at 100k. Larger payloads, caches, and retained history increase memory use, so measure with representative data.

For a single-node deployment above 50k clients, use the 100k run as a stress reference and measure tail latency with a workload tailored to your app.

## Reproducing from source

Run these commands from a checkout of the [ZyncBase repository](https://github.com/mstdokumaci/zyncbase) (the load harness lives in `benchmark/`):

```sh
bun install
bun run build:sdk
zig build -Doptimize=ReleaseFast

bun run bench:capture    # generate the workload corpus (first run only)
bun run bench:combo      # 10k clients
bun run bench:combo:50k  # 50k clients = 5 shards
bun run bench:combo:100k # 100k clients = 10 shards
BENCH_LATENCY=1 bun run bench:combo      # 10k clients, with latency
BENCH_LATENCY=1 bun run bench:combo:50k  # 50k clients, with latency
BENCH_LATENCY=1 bun run bench:combo:100k # 100k clients, with latency
```

Run each size three times; the tables report the min–max across the three runs.

Generate the workload corpus locally; it is not checked in. Re-run `bun run bench:capture` after schema or protocol changes. Capture and replay use a client stride of 2,500 per process.

Run CPU and RSS measurements on Linux or WSL, where the sampler reads `/proc`. On macOS, those fields report zero.

## Related Documentation

- [Deployment](./deployment.md): Hardware/vCPU requirements, Docker Compose, TLS, and security limits.
- [Monitoring and Upgrades](./monitoring-and-upgrades.md): Prometheus metrics, queue caps, and alert thresholds.
- [Annex: Multiplayer Territory Game](../examples/annex.md): Real-world spatial chunking and binary `bytes` fanout design.
