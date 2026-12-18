# Quorum

A live decision room built on ZyncBase's React bindings, presence, and atomic store operations.

Everyone joins with a link, adds ideas anonymously, and spends a small budget of votes. Nothing is tallied on screen until the facilitator closes the round. The reveal is one committed transaction: the frozen result and the phase change land together, and no late vote can slip in.

## Run it

From the repository root, with Zig 0.17.1, Bun, and the native build prerequisites installed:

```sh
bun install
bun run demo:quorum
```

Open **http://localhost:5173**. The launcher starts ZyncBase, the action
dispatcher, the type/bindings watcher, and Vite. `zyncbase dev --watch` restarts
ZyncBase when its schema, authorization, config, or TLS files change; Vite
reloads the page when the generated types change. The launcher builds the SDK
and a ReleaseFast ZyncBase binary. For later starts without rebuilding:

```sh
bun run demo:quorum:dev
```

Add `--reset` to discard the local data directory before starting:

```sh
bun run demo:quorum:dev --reset
```

Quorum 0.9.0 changes identity fields to references and has no data migration. Start with `--reset` to discard an existing local Quorum database.

Stop with Ctrl+C.

ZyncBase runs [`zyncbase-config.json`](./zyncbase-config.json); data lives in
`examples/quorum/data/`. Runtime settings use `HOST`, `ORIGINS`, `ZYNCBASE_*`,
and `QUORUM_ROOM_TTL_MS`; see [the shared README](../shared/README.md).

The browser talks to one origin: Vite proxies `/ws` and `/auth` to ZyncBase (see [`vite.config.mts`](./vite.config.mts)). For production, build with `bun run demo:quorum:build` and publish `dist/` from this directory with `bunx wrangler deploy`. Set `VITE_ZYNCBASE_URL` at build time when the database uses a different origin; otherwise the browser uses the same-origin `/ws` route. The dispatcher reads `QUORUM_ROOM_TTL_MS` (defaults to `604800000`, 7 days from creation), `ZYNCBASE_URL`, and `ZYNCBASE_SERVICE_SECRET` from its environment.

### The 60-second demo

1. Enter a name and press **Try the demo**. A room is seeded with four sample members, eight ideas, and twenty pre-cast votes.
2. Press **Start voting** and spend a vote or two. Keep voting open.
3. Open the room link in an incognito window, join as a second member, and vote from both windows.
4. Back in the host window, press **Close and reveal**.
5. After the reveal, **Discuss top topics**, add a decision, and close the meeting to get the summary and exports.

## The product loop

- **Collect:** anonymous cards in the template's lanes (Start / Stop / Continue, or a single Ideas lane). Cards freeze when voting starts.
- **Vote:** every member gets the same budget (five by default, max three per idea). Votes are private and can be changed until close.
- **Results:** the facilitator closes the round; the room sees one frozen ranking.
- **Discuss:** the facilitator walks the topics in vote order; anyone can record a decision.
- **Summary:** priorities, decisions, participants, Markdown/CSV export.

The facilitator controls phase transitions, vote duration, topic focus, and card removal. The room is open by link; there are no accounts.

## How it uses ZyncBase

### One namespace per room

A room lives in the store namespace `room:<code>`. Each browser uses an anonymous ZyncBase session, and the room code scopes its store and presence. Rooms never share member or typing state.

`worker-main.ts` runs one action dispatcher (`createActionDispatcher` from `@zyncbase/backend`). Its service connection registers every room action for the pattern `room:*`. The first call for a room starts that room's worker on a connection bound to `room:<code>`, and later calls for the room go to the same worker. The dispatcher validates the namespace before starting anything, holds at most 100 rooms, and every 10 seconds releases the workers of rooms that are gone or closed. Several dispatcher processes can run at once: the server hashes each room to one of them, so a room's calls stay in one process.

Anyone can call an action for any room code, and each new code starts a worker until the next sweep. A client calling made-up codes fast enough can keep the pool full, so the deployment guide rate-limits new sessions per IP at the proxy (see [the deployment guide](../DEPLOYMENT.md)).

### The browser does not write the ledger

The browser writes **presence only**. Every durable write (`rooms`, `members`, `budgets`, `cards`, `ballots`, `results`, `decisions`) is performed by the service worker through an action.

That is deliberate: the room's rules are cross-row and phase-bound. The authorization language is collection/row scoped, so it cannot express "the room is in `vote`" or "my budget is still positive." The action is the trusted boundary, and it returns meaningful errors (`NO_VOTES_LEFT`, `CARD_LIMIT`, `ROOM_FULL`) instead of a generic precondition failure.

### Private ballots, public reveal

Each member has a public row in `members` and a private row in `budgets`. `user_id` references a row in the reserved `users` collection and matches `$session.userId`. Ballots are private rows with a `count` per member/card. The read rules on those two collections are:

```json
{ "or": [
  { "$session.isService": { "eq": true } },
  { "$doc.user_id": { "eq": "$session.userId" } }
] }
```

The anonymous user ID also joins presence entries to the roster. The worker connects with a service token (`serviceAuth` from `@zyncbase/backend`), so it can read all ballots for the close; members only ever see their own. Anonymous clients cannot become service sessions.

ZyncBase creates the anonymous identity row; the worker seeds a `users` row for each demo member in the same batch as the rest of the demo data. Demo user ids are recorded on the room and removed when it is purged.

### Casting a vote

The ballot row is created at zero when the vote starts (and for late joiners when they join during the vote). Casting is one committed batch:

```ts
[
  ballot.count += 1        if count < max_per_card
  budget.votes_left -= 1   if votes_left >= 1
  room.votes_cast += 1     if phase == "vote"
  room.votes_version += 1  if phase == "vote"
]
```

The per-card and budget guards prevent over-spending. The phase guard prevents a vote from landing after close. Retracting is the inverse.

### Closing the round

Closing cannot just read the ballots and write the results; a concurrent vote would be missed. `votes_cast` is a net counter, so a vote plus a retract can leave it unchanged. `votes_version` increments on every change, and the close batch uses it as an optimistic snapshot guard:

1. Read the room version, cards, and ballots.
2. Tally and rank.
3. In one committed batch, set the room phase to `results` **only if** the phase is still `vote` and `votes_version` still matches, then write the result rows.
4. On `PRECONDITION_FAILED`, retry; the failed batch committed nothing.

The guarded phase write comes before the result rows. If two facilitators click close at once, the second sees the phase change and returns idempotently instead of inserting duplicate result rows.

This is the part a whiteboard sticker vote cannot guarantee: the reveal is a transaction, and the result is frozen in the same commit that ends the round.

## Code map

| File | Role |
|---|---|
| `schema.json` | Rooms, members, private budgets/ballots, frozen results, decisions, actions, presence |
| `authorization.json` | Room-scoped namespace; service-only writes; private budget/ballot reads |
| `worker.ts` | Action handlers, ballot ledger, close/reveal, demo seed |
| `worker-main.ts` | `room:*` action dispatcher, room worker eviction, process shutdown |
| `vite.config.mts` | Vite React plugin and the dev/preview proxy |
| `build.ts` | Production browser bundle via `Bun.build` |
| `app.tsx` | Landing, create/join, session gate |
| `room.tsx` | Phase UI: collect, vote, results, discuss, summary |
| `session.ts` | Anonymous room connection and saved-name helpers |
| `shared.ts` | Templates, room codes, limits, row types |
| `test-runtime.ts` | Testing ZyncBase runtime plus the action dispatcher |
| `smoke.ts` | Anonymous clients exercising cold room starts and room actions |
| `authorization.test.ts` | `authorization.json` against a real ZyncBase with anonymous users and a service worker |
| `room.test.ts` | Concurrency, privacy, close-race, isolation, demo seed |
| `ui.test.tsx` | Real runtime + happy-dom walk through the demo UI |

## Test

```sh
bun run test:quorum
```

This checks generated types, runs the unit/integration/UI tests, and runs the two-client smoke. The tests start a real ZyncBase with a temporary data directory and a dispatcher using that runtime's service secret. The UI test connects anonymous clients in happy-dom with native WebSocket and fetch.

`authorization.test.ts` is the pattern to copy for your own rules. It starts ZyncBase from the app's config, connects anonymous users and a service worker, and checks what each identity may read, write, call, and handle:

```ts
const db = await startQuorumTestRuntime();
afterAll(() => db.stop());

const member = await db.connect({
  auth: db.anonymousAuth(),
  storeNamespace: roomNamespace(room),
});
```

```sh
bun run typecheck:examples
bunx biome check examples/quorum
```

## Limits

- Rooms auto-delete 7 days after creation (`QUORUM_ROOM_TTL_MS`), enforced lazily when each room's worker runs or boots.
- Open by link: anyone with the code can join, and a single person can open multiple browser profiles. The budget is enforced per identity, not per human.
- The facilitator must stay connected to advance phases; there is no host transfer in this version.
- The voting timer is advisory; only the facilitator's close makes the result final.
- No accounts, teams, billing, integrations, attachments, grouping, or multi-round runoff.
- Static assets ship with `wrangler.jsonc` (`single-page-application` fallback); see [the shared deployment guide](../DEPLOYMENT.md).

## Next

The obvious next features are private collect (cards hidden until a reveal), affinity grouping before the vote, a runoff round for the top three, and an optional room passcode. They are intentionally left out of this example so the vote ledger and the reveal stay the center of the demo.
