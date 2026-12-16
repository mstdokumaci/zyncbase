# Annex

A small multiplayer territory game using ZyncBase's real actions → store path. The browser joins and sends direction input through actions; a Bun simulation determines movement and ownership. Browsers receive territory and player coordinates through two independently sized chunk-table subscriptions.

## Rounds and history

Rounds end on absolute one-hour boundaries at the top of each UTC hour. A round is archived when it produced claimed land: the winner, final standings, and a full-map PNG are written to `dist/history/`, then the whole stack (simulation and ZyncBase) restarts. A human disconnect does not immediately remove claimed territory; if the scheduled boundary occurs before an idle reset, the round is archived, while a quiet-world reset fires first and discards the round without history. Boot wipes the world and starts the next round, so process memory is recycled every round. A boundary on a never-played (empty) world writes nothing either. Round numbers advance only when a round is archived, and the last **36** rounds are kept.

During play the header shows a countdown. At the deadline each client navigates to `/history.html?round=N`; the viewer polls until the round's data has been deployed. Results are Cloudflare Worker static assets, so they load while the simulation restarts. When `CLOUDFLARE_API_TOKEN` and `CLOUDFLARE_ACCOUNT_ID` are set, boot publishes the assets through the Cloudflare Workers API only when their content hash changed; the game never waits on a publish and a failed publish retries in the background. Wrangler and Node are not needed on the VM; the Worker name and compatibility date are read from `wrangler.jsonc`.

## Run locally

From the repository root, with Zig 0.17.1, Bun, and the repository's native build prerequisites installed:
The build bundles LibreSSL on Linux, macOS, and Windows.
You need the `openssl` command only to generate test TLS certificates.

```sh
bun install
bun run demo:annex
```

Open **http://localhost:8080**. Enter a player name (1–16 characters), then choose an existing country to team up or select **Create a country** while slots remain. Anyone with the URL can join; no invite code or account is needed. The picker previews the selected country's color and territory; the slot count refreshes every five seconds. Each human's name appears above their dot: yours is bold gold, others are muted off-white, with dark outlines for readability. Bots have no name labels. WASD, arrow keys, or the on-screen buttons move in four directions. Releasing keys or switching away stops input. The world wraps horizontally: walking off one side continues on the other, so the Pacific seam connects Russia and Canada. Players can pass through one another; spawning avoids occupied cells.

Each spawn point has its own bot country, named after where it spawns. The point's first human is joined by **two bots**; a second or third human leaves one bot, and a fourth retires them. A point without humans has no bots. Squares are bots; circles are people. Retiring a bot does not erase its land: territory stays with its country and can be conquered normally. Bots resume after a restart.

The launch command builds the SDK and a ReleaseFast ZyncBase executable, then starts both the database and game. For subsequent starts without rebuilding:

```sh
bun run demo:annex:dev
```

Stop with Ctrl+C. Territory is stored in `examples/annex/data/`; generated history and assets live in `examples/annex/dist/history/`. The world resets on its own every round; to force a fresh world at the next start, run `bun run demo:annex:dev --reset`. The reset removes game chunks and countries and starts a fresh round. It does not touch other ZyncBase data directories or the history archive. Schema 0.8.1 changes the country-chunk RLE encoding, so a data directory written by an earlier version must be discarded (or started once with `--reset`) before 0.8.1 can run. A data directory written by a ZyncBase build from before schema migrations is refused at startup with `UnrecognizedDatabase`; discard its database once with `zig-out/bin/zyncbase reset --yes --data-dir examples/annex/data`, then start with `--reset` for a fresh round.

## Cloudflare and VPS

Follow [the shared deployment guide](../DEPLOYMENT.md) to run all three demos behind Nginx on `:443` with Cloudflare Workers Static Assets. The production Bun process runs the simulation, token issuer, and hash-gated static asset publisher; it does not relay database connections or serve browser files.

Build an uploadable browser directory with `bun run demo:annex:build`. Its output is `examples/annex/dist/`. Start the VM processes with `bun run demo:annex:start`. The development command `demo:annex:dev` supplies local routing on port 8080 and is not used on the VM.

| Variable | Default | Purpose |
| --- | --- | --- |
| `ORIGINS` | `http://localhost:8080` | Exact browser origin; use `https://annex.zyncbase.dev` in deployment. |
| `HOST` | `127.0.0.1` | Bind address for both VM listeners. |
| `PORT` | `8081` | Bun login/health port (`8101` behind Nginx in production). |
| `ZYNCBASE_PORT` | `3001` | ZyncBase ticket/WebSocket port (`3101` behind Nginx in production). |
| `TLS_CERT`, `TLS_KEY` | Unset | Optional PEM certificate and key for direct-TLS deployments. `TLS_CERT` selects `zyncbase-config.tls.json`; set both. |
| `NODE_EXTRA_CA_CERTS` | Unset | CA PEM trusted by the simulation's HTTPS/WSS client when `TLS_CERT` is enabled. |
| `ZYNCBASE_DATA_DIR` | `examples/annex/data` | Persistent game data. Run one simulation against a data directory. |
| `ZYNCBASE_SERVER_BIN` | `<repo>/zig-out/bin/zyncbase` | Prebuilt ZyncBase executable. |
| `GAME_ROUND_MS` | `3600000` | Round boundary period; the default aligns with the top of each UTC hour. |
| `GAME_IDLE_WIPE_MS` | `600000` | Restart a quiet world after this long with no players; `0` disables. |
| `ANNEX_ASSETS_DIR` | `examples/annex/dist` | Browser assets plus generated history; the Worker publish directory. |
| `ANNEX_DEPLOY` | Unset | `0` disables the hash-gated Worker publish. |
| `CLOUDFLARE_API_TOKEN`, `CLOUDFLARE_ACCOUNT_ID` | Unset | Set both to deploy changed assets at boot (see below). |
| `DEV_PORT` | `8080` | Development router port, used only by `demo:annex:dev`. |

ZyncBase runs [`zyncbase-config.json`](./zyncbase-config.json), or
[`zyncbase-config.tls.json`](./zyncbase-config.tls.json) when `TLS_CERT` is
set: an unset placeholder stays literal, so one file cannot make TLS optional.
The common variables (`ORIGINS`, `HOST`, `PORT`, `ZYNCBASE_*`) use the same
contract as the other examples; see [the shared README](../shared/README.md).
With TLS, the simulation connects to the hostname from `ORIGINS` on
`ZYNCBASE_PORT`. Map that hostname to `::1` in the VM's `/etc/hosts` so simulation
traffic stays local while certificate verification stays enabled. Without TLS it
connects to `127.0.0.1`.

Changing the hostname requires restarting with the matching origin. Player tokens last 24 hours; a server restart or expired token requires rejoining. The round rollover restarts the server by design, so players rejoin through the lobby for the next round.

Once history lives in the Worker assets, the VM is the only publish source: a `wrangler deploy` from your Mac uploads a `dist/` without `history/` and drops published results from the edge. Build on the VM (or copy `dist/` over intact) and restart; the server publishes on the next boot when the asset hash changed.

## Prototype choices

- One 2000 × 1000 world, cropped to longitude −135°…180°, latitude −60°…85°, with **661,453 land pixels**. The world wraps horizontally; the first and last map columns are water, so no owned wall can cross the seam and enclosure scans stay planar. New players and their bots spread over nine named spawn points in three waves: **Warsaw, Zurich and Moscow** first, **Ulaanbaatar, Riyadh and Bangui** once those are all in use, and **Yulara, Brasília and Denver** once the first six points each hold four humans. Per-player spacing is unchanged. Joiners of an existing country spawn on its territory when it has room, otherwise beside a live teammate.
- Ownership and player coordinates live in two tables with independent grids. `country_chunks` tiles the map in 50 × 25-cell chunks (40 × 40); each row's `color_indexes` is a run-length encoded palette bitmap (0 unowned, 1–64 = `COUNTRY_COLORS[code - 1]`), published only when a claim changes it. Chunks that are entirely water have no row and no subscription, because they can never change owner. `user_chunks` tiles the map in 200 × 100-cell chunks (10 × 10); each row's `coordinates` is a packed binary dot list (5-byte header plus one 4-byte `slot`, chunk-local `x`, chunk-local `y` entry per live player) for the live players inside it, published when one of them moves. Clients subscribe to both grids around the viewport, paint color indexes straight from the shared palette, and join dots by their round-local numeric `slot` to the `users` roster (`name`, `country_id`, `is_bot`, `slot`, last-known `last_x`/`last_y`, keyed by the session identity) client-side at render. Water remains unowned. Arrays are not used as positional store data.
- `RULES` in `shared.ts` sets the 50 ms tick and own/neutral/enemy movement costs of 1/2/4 ticks. Entering or leaving water adds 6 ticks. All movers paint first, except a step into a pixel one enemy owns on all eight sides: that claim would be reclaimed by the same tick's enclosure pass, so it is skipped. Then affected countries resolve enclosures in first-change order. Safe gates skip changes that cannot enclose anything; bounded local searches handle small cases, with at most one whole-country scan per country per tick as fallback. Captures can add other affected countries to that pass, but no country runs twice. Enclosures capture land and let defenders reclaim severed extensions. Enclosure is eight-connected: a pixel falls only when nothing reaches the exterior through any of its eight neighbours, so a diagonal gap keeps the ground open and a wall has to be solid. Water remains unowned and gaps through water keep an area open. A closure breached later in the same tick does not capture its interior.
- Flushes wait for **committed** acknowledgment. At most one commit is in flight; the simulation keeps ticking while it lands, so slow storage lags the published world by one commit instead of stalling the tick clock, and writes never accumulate beyond one pending flush. A write or database connection failure stops the game; restart restores committed territory and reconciles dots. A commit acknowledgment does not measure browser delivery.
- Country creation sends `countryName` once to `/session`, which returns the assigned `country_id`. The sync `player_join` action admits the player with that id and a display name, and returns the internal user id that roster rows are keyed by plus the round-local numeric `slot` that packed dots carry. A newly allocated country with no land or players is removed after ten seconds if its creator never joins.
- The server uses a five-second WebSocket idle timeout with native Ping/Pong. The browser creates an empty presence record after `player_join`; connection teardown removes it, and the simulation uses its leave event to remove the player and start a 15-second reconnect grace. Rejoining with the same session resumes at the saved cell during that window; after it expires, the server releases the session and the browser returns to the lobby. Intentional exits remove presence immediately.
- The async `player_move` action carries direction and sequence only when direction changes. Player names are validated on admission, normalized, and fixed for that session. Departed players keep their roster row for the 15-second reconnect grace so a same-id reconnect resumes in place; dots freeze in place for the grace window and never pin countries. Labels stay within 120 screen pixels, and your dot and name draw last to remain visible in a crowd.
- Players can invoke `player_join` and `player_move`, and write an empty user presence record for connection tracking. They cannot register action workers or write country chunks, user chunks, or countries. Presence carries no game state.
- The browser draws at up to 30 FPS and animates the local dot and camera through fractional positions using elapsed time and the existing terrain costs. It anticipates at most one unconfirmed cell, waits there if updates stall, and eases stops, turns, and server corrections over 100 ms. Unknown destination chunks wait for confirmation. Territory, scores, and coordinates remain server-confirmed; other players still display their confirmed cells.
- Admission is capped at 1024 humans and 64 live countries for this demo, with bots yielding space as humans join. These are product limits, **not a measured server capacity**. Newcomers join an existing country once 64 exist; a country with no land and no live players is deleted, freeing its slot and name, while a landless country with live players survives. The lobby polls `/health` for the country roster and disables creation at 64 countries; it disables joining and reports `The world is offline` when the simulation is down. The simulation rechecks admission if the roster changes while joining. No rounds, victory rules, body-blocking, or minimap yet.
- Countries receive an unused color from a fixed 64-color palette, sampled for separation in OKLab with varied hues and lightness. Colors persist across restarts and become reusable only when their country is deleted. Names in the picker and scoreboard supplement colors; 64 colors alone cannot provide reliable identification for every viewer.
- Admission is open. `/session` issues player tokens without credentials, while the existing origin check, shared 120-session-per-minute budget, player cap, and store-write permissions remain enforced.
- Rounds are wall-clock anchored: boundaries are absolute multiples of `GAME_ROUND_MS` (1 h → top of each UTC hour), so restarts resume the same deadline. A round is archived when it has claimed land, even if every human left before the boundary, provided the boundary arrives before an idle reset; at most 36 results are kept, and every round end or idle reset exits the process so the supervisor starts a clean simulation and ZyncBase pair. `dist/history/` is the archive and the Worker publish source; the view is `history.html`, a static page that polls for results while they publish.
- Bots prefer nearby unclaimed or enemy land, avoid water, and stay near human activity. They use the same movement costs and authoritative store updates as people. This is a simple gameplay opponent, not a simulation of browser connections or network load.
- Sound is synthesized in the browser with the Web Audio API, so no audio assets ship in `dist/`. Deploy plays a short jingle; capture plays a two-tone cue and loss plays a falling tone — capture credits the mover whose own step closed an enclosure (the `captured` counter on the `users` row), loss fires when an enemy enclosure takes the country's land (`lost` on the country row), and repeated same-name cues within 400 ms are dropped. A two-track loop crossfades to a tense pattern while you paint another country's land. `M` or the on-screen MUTE button mutes, and the choice is remembered. Audio starts on the join gesture, because browsers block it before one.

The terminal logs cumulative inputs, ticks, committed flushes, country-chunk and user-chunk writes and bytes (before subscriber fan-out), and the latest commit duration. The browser displays input-to-view time measured against its own change clock. These are diagnostic observations, not a throughput benchmark. Measure the complete workload on the VPS, including actual outgoing traffic and overlapping visible-chunk subscriptions, before drawing performance conclusions; FortiEDR makes this development machine unsuitable for that comparison.

## Checks

Build once with `bun run demo:annex`, then stop it. Run:

```sh
bun run test:annex
bunx biome check --write --error-on-warnings
bun run lint
```

`test:annex` checks movement costs, visual sub-steps and corrections, stop/resume behavior, chunk boundaries, input expiry, map data, player-name validation, bot teams and replacement counts, restart reconciliation, round-boundary math, snapshot PNG encoding, archive pruning, and the deploy hash gate. Its real-server smoke checks use isolated temporary databases and a development router mirroring Cloudflare. They exercise plaintext and IPv6/TLS origins (with a temporary trusted certificate generated by OpenSSL), and SDK clients to check open admission, named dots, subscriptions, write restrictions, disconnect cleanup, bot retirement and return, persistence, and manual reset. The plaintext run also drives the round lifecycle: a scheduled boundary with a human archives a round and wipes on boot, a played round still archives after its humans leave, an idle reset restarts without history or a new number, and a quiet boundary writes nothing.

The enclosure tests exhaust all 4 × 4 ownership masks against an independent eight-neighbour boundary flood and check capture, defense, water, restart, and tick batching. Performance checks verify that ordinary extensions skip scans, local searches share a 16,384-cell flood budget per country, and large closures use one fallback scan, each against a per-tick budget. To print the measured step times as well:

```sh
GAME_BENCH=1 bun test examples/annex/enclosure.perf.test.ts
```

Fixtures cover small and large U-shaped countries, a rotated U, a solid square, and a large loop closure. Timings exclude fixture setup and call-count instrumentation, use two warmups and seven samples, and measure simulation only. [PROFILING.md](./PROFILING.md) records the profiling protocol and the 20-country, 40-mover comparisons; full-world scans have predictable linear work but their cost still grows with the number of affected countries.

For a manual browser check, open two windows, join different countries, move across the same area, release the keys, switch tabs while moving, disconnect one player, and restart the server. Test teammates by selecting the same existing country. Repeat at the public Cloudflare hostname before inviting everyone.

## Map source

`land.json` contains run-length encoded land spans derived from [Natural Earth's 1:110m land polygons](https://github.com/nvkelso/natural-earth-vector/blob/master/geojson/ne_110m_land.geojson), sampled at pixel centers with an equirectangular projection over the bounds above. The first and last columns are then cleared to water so the wrapped seam cannot connect land. Natural Earth data is [public domain](https://www.naturalearthdata.com/about/terms-of-use/). Land and water are terrain; player-created countries are independent of real political borders.
