---
title: "Quorum: Live Decision Room"
description: "Zero-HTTP-server live decision room with anonymous auth, on-demand room action dispatchers, private vote budgets, and a transactional reveal in React 19."
---

# Quorum: Live Decision Room

**Live demo:** [quorum.zyncbase.dev](https://quorum.zyncbase.dev) · **Source:** [examples/quorum](https://github.com/mstdokumaci/zyncbase/tree/main/examples/quorum) · **Stack:** Store · Presence · Action Dispatcher · React 19 · **No app HTTP server**

Quorum is a live retrospective and voting room where participants join by link, submit ideas, spend a private budget of votes, and watch a single transactional reveal freeze the ranking. It needs **no separate application HTTP server**: the ZyncBase server handles `POST /auth/ticket` and `/ws` directly.

## Zero-HTTP-Server Architecture

In production, Quorum deploys only three pieces:

1. **Static React 19 SPA on a CDN** (Cloudflare Workers Static Assets): zero backend rendering.
2. **ZyncBase server**: handles anonymous `POST /auth/ticket` and `/ws` directly from the browser.
3. **Headless action dispatcher (`examples/quorum/worker-main.ts`)**: no HTTP port, only an outbound `serviceAuth` WebSocket registering every room action against the namespace pattern `room:*`.

When the first call for `room:<code>` arrives, `createActionDispatcher` starts a worker bound to that namespace. It validates the room code first, caps concurrent room workers with `maxWorkers` (100), and evicts closed or idle rooms every 10 seconds. Multiple dispatcher processes can run in parallel: ZyncBase hashes each namespace to one process so room calls stay colocated.

> [!IMPORTANT]
> Because anyone allowed to invoke actions can name a room code and trigger worker startup until the next sweep, Quorum rate-limits new sessions per client IP at the reverse proxy (see [Deployment → Security Notes](../operations/deployment.md#security-notes)).

## Service-Only Writes & Private-to-Public Reveal

The browser writes **presence only** (typing indicators and done flags). Every durable collection (`rooms`, `members`, `budgets`, `cards`, `ballots`, `results`, `decisions`) requires `$session.isService == true` to write.

Because cross-row rules like "my budget is still positive" and "voting is still open" cannot be expressed per-row in JSON rules, the action worker is the trusted write boundary and returns domain errors (`NO_VOTES_LEFT`, `VOTE_REJECTED`, `ROOM_FULL`) rather than generic precondition failures.

Meanwhile, `budgets` and `ballots` keep votes private until reveal using row-scoped read rules in `examples/quorum/authorization.json`:

```json
{
  "namespaces": [
    {
      "pattern": "room:{room_code}",
      "storeFilter": true,
      "presenceRead": true,
      "presenceWrite": true,
      "presenceSharedWrite": false
    }
  ],
  "store": [
    {
      "collection": "ballots",
      "read": {
        "or": [
          { "$doc.user_id": { "eq": "$session.userId" } },
          { "$session.isService": { "eq": true } }
        ]
      },
      "write": { "$session.isService": { "eq": true } }
    },
    {
      "collection": "budgets",
      "read": {
        "or": [
          { "$doc.user_id": { "eq": "$session.userId" } },
          { "$session.isService": { "eq": true } }
        ]
      },
      "write": { "$session.isService": { "eq": true } }
    }
  ],
  "actions": [
    { "action": "*", "invoke": { "$session.isAnonymous": { "eq": true } } }
  ]
}
```

Members read only their own ballot and remaining budget; the service worker reads every ballot when closing the round and writes the public `results` rows.

## Atomic Multi-Row Vote Casting

Casting a vote in `examples/quorum/worker.ts` commits four guarded mutations in **one all-or-nothing `store.batch`**:

```ts
await client.store.batch([
  {
    op: "increment",
    path: ["ballots", ballot.id, "count"],
    by: 1,
    if: { count: { lt: room.max_per_card } },
  },
  {
    op: "increment",
    path: ["budgets", budget.id, "votes_left"],
    by: -1,
    if: { votes_left: { gte: 1 } },
  },
  {
    op: "increment",
    path: ["rooms", room.id, "votes_cast"],
    by: 1,
    if: { phase: { eq: "vote" } },
  },
  {
    op: "increment",
    path: ["rooms", room.id, "votes_version"],
    by: 1,
    if: { phase: { eq: "vote" } },
  },
]);
```

- `count < max_per_card` and `votes_left >= 1` prevent over-spending under concurrent double-clicks.
- `phase == "vote"` prevents a late vote from landing after the facilitator closes the round.
- `votes_version` increments monotonically on every cast and retract so a vote + retract pair cannot disguise a concurrent change as the same net `votes_cast`.

## Transactional Close & Reveal

Closing a round cannot simply read ballots and insert results; a concurrent vote would slip in mid-tally. Quorum uses optimistic snapshot guards against `votes_version` and `phase`:

1. Read the current room (`votes_version`, `votes_cast`), all cards, and all ballots.
2. Tally and rank; if the summed ballot count does not match `votes_cast`, retry.
3. Commit one `store.batch` whose `phase` transition carries the compare-and-swap guard:

```ts
await client.store.batch([
  { op: "set", path: ["rooms", current.id, "vote_closed_at"], value: Date.now() },
  { op: "set", path: ["rooms", current.id, "results_count"], value: ranked.length },
  { op: "set", path: ["rooms", current.id, "focus_card_id"], value: focusCardId },
  {
    op: "set",
    path: ["rooms", current.id, "phase"],
    value: "results",
    if: { phase: { eq: "vote" }, votes_version: { eq: version } },
  },
  ...ranked.map((entry, index) => ({
    op: "set" as const,
    path: ["results", client.utils.id()] as const,
    value: { /* room_code, round, card_id, lane, text, votes, rank */ },
  })),
]);
```

On `PRECONDITION_FAILED`, the batch committed nothing and the handler retries (up to 4 attempts). If two facilitators click **Close and reveal** simultaneously, the second sees `phase === "results"` and returns idempotently instead of inserting duplicate results.

## Testing Rules Against a Real Server

Quorum's test suite boots a real ephemeral ZyncBase instance and action dispatcher with `@zyncbase/testing`:

- `examples/quorum/authorization.test.ts` connects anonymous users and a service worker to verify every `read`, `write`, and `invoke` boundary against real server enforcement.
- `examples/quorum/room.test.ts` exercises concurrent voting, ballot privacy, close races, and namespace isolation.
- `examples/quorum/ui.test.tsx` drives the React 19 UI end-to-end with native WebSocket connections.

## Related Documentation

- [Action Workers Guide](../guides/action-workers.md): `createActionDispatcher`, conflict-safe batches, and idempotency rules.
- [React API (`@zyncbase/client/react`)](../reference/react.md): `useQuery`, `useAction`, `usePresence`, and typed bindings.
- [Authentication & Multi-Tenancy](../guides/auth-and-multitenancy.md): Service tokens, `$session`, and private row rules.
- [Testing Applications](../guides/testing.md): Real-server integration tests with `@zyncbase/testing`.
