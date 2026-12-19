---
title: "Annex: Multiplayer Territory Game"
description: "Authoritative 20 Hz multiplayer territory game using packed binary bytes chunks, viewport-scoped subscriptions, async input actions, and presence-based disconnect tracking."
---

# Annex: Multiplayer Territory Game

**Live demo:** [annex.zyncbase.dev](https://annex.zyncbase.dev) · **Source:** [examples/annex](https://github.com/mstdokumaci/zyncbase/tree/main/examples/annex) · **Stack:** Store (`bytes`) · Sync & Async Actions · Presence Liveness · Authoritative Service Simulation

Annex is a real-time multiplayer territory conquest game across a 2000 × 1000 world map (661,453 land pixels). Browsers send direction inputs through actions; an authoritative Bun simulation computes movement and eight-connected territory enclosures at 20 Hz and publishes compact binary chunks back to subscribers over MessagePack.

## Authoritative 20 Hz Simulation Loop

The simulation (`examples/annex/server.ts`) connects to ZyncBase as a service worker and owns every game table (`meta`, `country_chunks`, `user_chunks`, `users`, `countries`). Players can invoke `player_join` and `player_move` and update only their own empty presence record.

Every 50 ms tick:

1. Advances all active human and bot movers using terrain costs (1 tick on own land, 2 on neutral, 4 on enemy, +6 entering/leaving water).
2. Resolves eight-connected enclosures so closed walls capture enemy or neutral interiors.
3. Flushes dirty chunks in a single committed `store.batch` — with **at most one commit in flight**. The simulation keeps ticking while storage commits, so slow disk I/O lags the published view by one flush instead of stalling the tick clock.

Rounds align to UTC hour boundaries, archive the final standings and map PNG as static assets, and restart cleanly for the next round.

## Binary `bytes` Chunks Over MessagePack

Sending 661,453 pixels as JSON documents would saturate CPU and bandwidth. Annex stores world state in two independently sized chunk tables using ZyncBase's native `bytes` field type, serialized verbatim inside binary MessagePack frames:

```json
{
  "store": {
    "users": {
      "namespaced": true,
      "fields": {
        "country_id": { "type": "integer", "minimum": 1, "maximum": 65535 },
        "name": { "type": "string", "minLength": 1, "maxLength": 16 },
        "is_bot": { "type": "boolean" },
        "slot": { "type": "integer", "minimum": 1, "maximum": 65535 },
        "captured": { "type": "integer", "minimum": 0 }
      }
    },
    "country_chunks": {
      "required": ["color_indexes"],
      "fields": {
        "color_indexes": { "type": "bytes", "minLength": 1, "maxLength": 2560 }
      }
    },
    "user_chunks": {
      "required": ["coordinates"],
      "fields": {
        "coordinates": { "type": "bytes", "maxLength": 131072 }
      }
    }
  }
}
```

- **`country_chunks` (50 × 25 grid of 40 × 40 cells):** Each `color_indexes` blob is a run-length encoded palette bitmap (`0` = unowned, `1–64` = shared palette index), written only when a claim changes that chunk. All-water chunks have no row and no subscription.
- **`user_chunks` (200 × 100 grid of 10 × 10 cells):** Each `coordinates` blob packs a 5-byte header plus 4 bytes per live player (`slot`, chunk-local `x`, chunk-local `y`).

Because static terrain and fast-moving player dots have very different update rates, separating their grids lets clients receive tiny coordinate updates without re-sending territory bitmaps.

## Viewport-Scoped Subscriptions & Client-Side Joins

Each browser subscribes only to the `country_chunks` and `user_chunks` rows intersecting its visible camera viewport, skipping water-only chunks. It paints palette indexes directly to canvas and joins each packed numeric `slot` ID to the subscribed `users` roster in memory.

Marking `users` with `"namespaced": true` keeps player rosters scoped to the world namespace (`world-1`), so a single server can isolate multiple worlds without collisions.

## Sync Admission + Fire-and-Forget Async Input

Annex pairs both action execution tiers in `examples/annex/schema.json`:

```json
{
  "actions": {
    "player_join": {
      "params": {
        "name": { "type": "string", "minLength": 1, "maxLength": 16 },
        "country_id": { "type": "integer", "minimum": 1, "maximum": 65535 },
        "session_id": { "type": "string", "minLength": 36, "maxLength": 36 }
      },
      "required": ["name", "country_id", "session_id"],
      "returns": {
        "user_id": { "type": "string" },
        "slot": { "type": "integer", "minimum": 1, "maximum": 65535 },
        "x": { "type": "integer", "minimum": 0, "maximum": 1999 },
        "y": { "type": "integer", "minimum": 0, "maximum": 999 }
      }
    },
    "player_move": {
      "params": {
        "direction": {
          "type": "string",
          "enum": ["idle", "up", "down", "left", "right"]
        },
        "seq": { "type": "integer", "minimum": 0 }
      },
      "required": ["direction", "seq"],
      "returns": null
    }
  }
}
```

- **`player_join` (sync RPC):** Validates the name, allocates a spawn coordinate and round-local numeric `slot`, and returns them to the caller.
- **`player_move` (async fire-and-forget, `"returns": null`):** Sent only when direction changes, carrying a monotonic `seq` so out-of-order inputs are ignored without paying round-trip wait overhead.

## Presence as Connection Liveness

Annex stores zero game state in presence. After `player_join`, the browser sets an empty presence record. ZyncBase pairs that with a 5-second WebSocket idle timeout (native Ping/Pong): when a tab closes or drops offline, presence teardown notifies the simulation automatically, starting a 15-second reconnect grace window where a returning session resumes at its saved cell.

> [!NOTE]
> Annex caps admission at 1,024 humans and 64 countries as a **product design choice** for the demo world, not a measured server limit. For single-node capacity benchmarks, see [Benchmarks & Sizing](../operations/benchmarks.md).

## Related Documentation

- [Actions API Reference](../reference/actions.md): Sync vs. async (`returns: null`) execution tiers and rate limits.
- [Store API](../reference/store.md): Atomic `store.batch` commits and filtered subscriptions.
- [Schema Reference](../reference/schema.md): Native `bytes` fields and `"namespaced": true` collections.
- [Benchmarks & Sizing](../operations/benchmarks.md): Single-node 10k / 50k / 100k fanout and latency measurements.
