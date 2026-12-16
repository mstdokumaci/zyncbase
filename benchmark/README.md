# Combo server load test

This is a server-side load test for ZyncBase. It drives a captured realtime
workload (filtered store subscriptions, writes, presence, and isolated
namespaces) and reports server CPU, memory, message and fanout counts, plus
client-observed fanout latency.

The measured claim is:

> On a 12-logical-CPU host, ZyncBase handled 50,000 concurrent clients across
> five isolated namespaces. The server used about 3.0–3.1 of the host's 12 cores
> and roughly 1.24–1.33 GB RSS. Store fanout moved 10.5M messages at about
> 5.4–5.9M messages/s, plus 0.68–0.98M presence messages at 4.2–5.7M messages/s,
> with 1,875 messages per store create and 3,375 per update. Client-observed
> store p99 during the burst was 0.84–1.04 s. This is a burst profile, not a
> sustained throughput or sustained latency test.

A 100,000-client stress run also completed; see [Beyond 50k](#beyond-50k).

## Workload

Each 10,000-client unit is four roles of 2,500 clients:

- two rooms, two tables (`items`, `events`)
- filters A/B per table
- 100 creators, 100 updaters, 100 user-presence writers, 100 shared-presence
  writers, and 2,100 passive subscribers per role
- individual `StoreSet` frames
- three presence ticks
- convergence waits for 100 ms with no inbound frames

`--shards N` runs N of these units under one server. Each shard gets its own
store and presence namespaces. An isolation probe writes only in shard 0 and
verifies that no other namespace receives that write (zero cross-namespace
frames).

## Usage

```sh
bun install
bun run --filter @zyncbase/client build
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

The workload corpus is generated locally and is not checked in. Re-run
`bun run bench:capture` after schema or protocol changes. Capture and replay
both fix the client stride at 2,500 per process.

CPU and RSS sampling reads `/proc`; run the measured modes on Linux or WSL.
On macOS these fields read as zero.

## Results

Measured 2026-12-16 at commit `fea42e0`. Machine: AMD Ryzen 5 3600, 12 logical
CPUs, 32 GB RAM, WSL2. Server: Zig 0.17.1 ReleaseFast with four uWS reactors (the
12-core host; the active count is `min(cpu_count, 4)`). The corpus was recaptured
for the current schema before these runs; the workload structure and per-write
multipliers are unchanged. Three runs per size;
ranges are min–max. CPU, memory, and store figures are from runs without
latency probes; presence, workload totals, and client latency are from separate
runs with `BENCH_LATENCY=1`.

These runs use the default security limits. The harness raises only
`maxConnections` to fit the load (plus headroom for latency probes); rate,
query, request-size, subscription, and origin checks stay enabled.

CPU, memory, and message counts are measured on the server. Latency is measured
at loopback clients; it includes server fanout queueing but excludes wide-area
network and device time.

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

Store and presence counts are fanout messages (`sent - write/set acks`), not
client callbacks. Presence updates are state broadcasts and the server may
coalesce them; phase boundaries can also move a small number of messages
between phases, so measured totals can be slightly below the per-write
multiplier. Presence fanout rate is a burst estimate: total presence fanout
divided by the two presence-phase durations. Coalescing and convergence-window
spillover make it indicative, not exact.

### Client-observed latency

| | 10k | **50k** | 100k |
|---|---:|---:|---:|
| store create p50 | 0.12 s | **0.49–0.55 s** | 1.16–1.30 s |
| store create p99 | 0.17 s | **0.84–0.86 s** | 1.99–2.12 s |
| store update p50 | 0.08–0.10 s | **0.48–0.59 s** | 1.22–1.38 s |
| store update p99 | 0.15–0.17 s | **0.85–1.04 s** | 2.06–2.65 s |

Latency is measured from the start of the write burst to delivery at a
subscriber. It is a burst-tail number, not idle or sustained-load latency.
All 100k p99 values were below 3 s; observed maxima were 2.06–2.77 s.

### Beyond 50k

100k clients completed and stayed isolated across 10 namespaces. Server CPU
rose to ~3.35–3.44 cores, and store fanout rate was 4.3–4.5M messages/s. Client-
observed store create p99 rose to 1.99–2.12 s and update p99 to 2.06–2.65 s,
with observed maxima of 2.06–2.77 s. This is the server's single-node ceiling
for this workload. Treat 50k as the reference operating point and 100k as a
stress result, not a recommendation.

Remember that 100k here is ten namespaces of 10k clients, not one namespace
with 100k subscribers. A single large namespace would fan out each write to
many more clients and is not measured by this corpus.

## What this shows

- 50,000 concurrent WebSocket clients completed the workload on one server;
  100,000 also completed, with lower fanout rate and higher tail latency.
- Namespaces remained isolated at every size: the probe wrote only in shard 0,
  shard 0 saw the fanout, and all other shards saw zero cross-namespace frames.
- Store fanout scaled linearly with clients: 2.1M messages at 10k, 10.5M at
  50k, and 21.0M at 100k.
- Presence fanout reached 4.2–5.7M messages/s at 50k.
- The server averaged about 3.0–3.1 of 12 cores over the run and about 24–26 MB
  per 1,000 clients at 50k; compare burst peaks against the host before sizing.
- The 50k store burst tail stayed under 1.2 s p99.

## What this does not show

- Sustained throughput or sustained-load latency.
- Server-internal latency. The p99 above is measured at loopback clients.
- Network or device latency. Loopback is intentional; real network and device
  latency are additive and out of scope.
- A general capacity rating for other schemas, filters, document sizes, or read
  patterns.
- High availability or multi-node behavior. ZyncBase is single-node; external
  routing is outside this test.

## Sizing guidance

If your app has a similar shape (filtered subscriptions, presence, moderate
writes, fanout to thousands of subscribers, single-node deployment), 50k
concurrent clients is a measured reference point.

Estimate your fanout:

```
writes/s × matching subscribers per write
+ presence updates/s × room subscribers
```

The 1,875 messages per create and 3,375 per update are specific to this corpus.
If your expected message rate is near or above the measured 5.4–5.9M messages/s,
adapt the schema, filters, and rates in this harness and run it on your
hardware.

For memory, this workload used about 24–26 MB of server RSS per 1,000 connected
clients, or roughly 1.24–1.33 GB at 50k and 2.23–2.45 GB at 100k. Treat that as
a starting point, not a per-client guarantee: payloads, caches, and retained
history all add to it.

If you expect to operate beyond roughly 50k clients on one node, measure your
own tail latency: this harness stays stable to 50k; beyond that, extra
clients add queueing rather than throughput.
