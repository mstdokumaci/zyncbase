import { expect, test } from "bun:test";
import assert from "node:assert/strict";
import {
	buildPublishOperations,
	COUNTRY_CHUNK_PUBLISH_EVERY_TICKS,
	drainPublishState,
	PUBLISH_BATCH_SIZE,
	restorePublishState,
	runPublishBatches,
	shouldPublishCountryChunks,
} from "./publish";
import type { AppBatchOperation } from "./schema-types";
import {
	encodeCoordinates,
	HEIGHT,
	MAX_PLAYERS,
	RULES,
	USER_CHUNK_WIDTH,
	WIDTH,
} from "./shared";
import { World } from "./world";

test("a user chunk's coordinates cap can hold every player", async () => {
	const schema = (await Bun.file(
		new URL("./schema.json", import.meta.url),
	).json()) as {
		store: {
			user_chunks: { fields: { coordinates: { maxLength: number } } };
		};
	};
	const cap = schema.store.user_chunks.fields.coordinates.maxLength;
	// Worst case: MAX_PLAYERS packed dots in one 200x100 chunk.
	const dots = Array.from({ length: MAX_PLAYERS }, (_, index) => ({
		slot: index + 1,
		x: index % USER_CHUNK_WIDTH,
		y: Math.floor(index / USER_CHUNK_WIDTH),
	}));
	const row = encodeCoordinates(0, dots);
	assert.ok(
		cap >= row.byteLength,
		`coordinates cap ${cap} < ${row.byteLength} needed for ${MAX_PLAYERS} players in one chunk`,
	);
});

test("a chunks-only drain holds roster rows back for the slower flush", () => {
	const world = new World(new Uint8Array(WIDTH * HEIGHT).fill(1));
	const countryId = world.country("Hold")?.country_id;
	assert(countryId);
	world.dirtyCountryChunks.add(7);
	world.dirtyUserChunks.add(3);
	const partial = drainPublishState(world, { rosters: false });
	expect(partial.countryChunks).toEqual([7]);
	expect(partial.userChunks).toEqual([3]);
	expect(partial.countries).toEqual([]);
	expect(partial.playerRows).toEqual([]);
	expect(world.dirtyCountryChunks.size).toBe(0);
	expect(world.dirtyUserChunks.size).toBe(0);
	// Held entries keep their latest values until the roster flush drains them.
	expect(world.dirtyCountries.has(countryId)).toBe(true);
	const full = drainPublishState(world);
	expect(full.countries).toEqual([countryId]);
	expect(world.dirtyCountries.size).toBe(0);
	expect(buildPublishOperations(world, full)).toContainEqual({
		op: "set",
		path: ["countries", String(countryId)],
		value: {
			country_id: countryId,
			name: "Hold",
			color: "#ef4444",
			count: 0,
			is_bot: false,
			lost: 0,
		},
	});
});

test("country chunks can be held across publishes and flushed later", () => {
	const world = new World(new Uint8Array(WIDTH * HEIGHT).fill(1));
	world.dirtyCountryChunks.add(7);
	world.dirtyUserChunks.add(3);
	const held = drainPublishState(world, { chunks: false });
	expect(held.countryChunks).toEqual([]);
	expect(held.userChunks).toEqual([3]);
	expect(world.dirtyCountryChunks.has(7)).toBe(true);
	expect(world.dirtyUserChunks.size).toBe(0);
	const flushed = drainPublishState(world, { chunks: true });
	expect(flushed.countryChunks).toEqual([7]);
	expect(world.dirtyCountryChunks.size).toBe(0);
});

test("movement predictions are applied before the authoritative country snapshot", () => {
	const world = new World(new Uint8Array(WIDTH * HEIGHT).fill(1));
	world.dirtyCountryChunks.add(7);
	world.dirtyUserChunks.add(3);
	const operations = buildPublishOperations(world, drainPublishState(world));
	const user = operations.findIndex(
		(op) => op.op === "set" && op.path[0] === "user_chunks",
	);
	const country = operations.findIndex(
		(op) => op.op === "set" && op.path[0] === "country_chunks",
	);
	expect(user).toBeGreaterThanOrEqual(0);
	expect(country).toBeGreaterThan(user);
});

test("country chunks flush on the interval, on force, and after a bulk capture", () => {
	expect(shouldPublishCountryChunks(1, false, false)).toBe(false);
	expect(
		shouldPublishCountryChunks(COUNTRY_CHUNK_PUBLISH_EVERY_TICKS, false, false),
	).toBe(true);
	expect(shouldPublishCountryChunks(1, true, false)).toBe(true);
	expect(shouldPublishCountryChunks(1, false, true)).toBe(true);
});

test("a large envelope fill marks the chunk flush urgent", () => {
	const world = new World(new Uint8Array(WIDTH * HEIGHT).fill(1));
	const country = world.country("Fill");
	assert(country);
	const cells = Array.from({ length: 100 }, (_, i) => 40 * WIDTH + 40 + i);
	const capture = (
		world as unknown as {
			captureEnclosure(cells: number[], countryId: number): void;
		}
	).captureEnclosure;
	capture.call(world, cells, country.country_id);
	expect(world.bulkCapturePending).toBe(true);
});

test("cue rows ship on a chunks-only drain without forcing the roster flush", () => {
	const world = new World(new Uint8Array(WIDTH * HEIGHT).fill(1));
	const held = world.country("Held");
	const cued = world.country("Cued");
	assert(held && cued);
	world.dirtyCountries.add(held.country_id);
	world.dirtyPlayerRows.add("bystander");
	world.cueCountries.add(cued.country_id);
	world.cuePlayers.add("courier");
	const partial = drainPublishState(world, { rosters: false });
	// Only the cue rows go out; the rest of the roster waits for its flush.
	expect(partial.countries).toEqual([cued.country_id]);
	expect(partial.playerRows).toEqual(["courier"]);
	expect(partial.cueCountries).toEqual([cued.country_id]);
	expect(partial.cuePlayers).toEqual(["courier"]);
	expect(world.dirtyCountries.has(cued.country_id)).toBe(false);
	expect(world.dirtyCountries.has(held.country_id)).toBe(true);
	expect(world.dirtyPlayerRows.has("courier")).toBe(false);
	expect(world.dirtyPlayerRows.has("bystander")).toBe(true);
	expect(world.cueCountries.size).toBe(0);
	expect(world.cuePlayers.size).toBe(0);
	// A retry re-queues the cues so the sound is never lost with the commit.
	restorePublishState(world, partial);
	expect(world.cueCountries.has(cued.country_id)).toBe(true);
	expect(world.cuePlayers.has("courier")).toBe(true);
});
test("a rejected batch restores every drained entry so retry resends all", async () => {
	const world = new World(new Uint8Array(WIDTH * HEIGHT).fill(1));
	world.input(
		"keeper",
		{
			name: "Keeper",
			direction: "idle",
			country_id: world.country("Keep")?.country_id,
			seq: 1,
		},
		0,
	);
	world.input(
		"ghost",
		{
			name: "Ghost",
			direction: "idle",
			country_id: world.country("Ghost")?.country_id,
			seq: 1,
		},
		0,
	);
	// Keeper takes Ghost's painted cell: the country goes landless but lives
	// on its holder, so leaving is what removes it.
	const keeper = world.players.get("keeper");
	const ghost = world.players.get("ghost");
	if (!keeper || !ghost) throw new Error("Players missing");
	keeper.x = ghost.x - 1;
	keeper.y = ghost.y;
	world.input("keeper", { direction: "right", seq: 2 }, 1);
	for (let tick = 0; tick < RULES.enemy; tick++) world.tick(tick + 2);
	world.remove("ghost", 0);
	const removed = [...world.dirtyRemovedCountries];
	expect(removed).toHaveLength(1);
	// The ghost's dots vanish but its roster row lingers as a tombstone.
	expect(world.dirtyPlayerRows.has("keeper")).toBe(true);
	expect(world.dirtyPlayerRows.has("ghost")).toBe(true);
	expect(world.dirtyRemovedPlayerRows.size).toBe(0);
	// More than one 500-operation batch of chunk writes.
	for (let i = 0; i < 520; i++) world.dirtyCountryChunks.add(i);
	const snapshot = drainPublishState(world);
	expect(world.dirtyCountryChunks.size).toBe(0);
	expect(world.dirtyUserChunks.size).toBe(0);
	expect(world.dirtyCountries.size).toBe(0);
	expect(world.dirtyRemovedCountries.size).toBe(0);
	expect(world.dirtyPlayerRows.size).toBe(0);
	expect(world.dirtyRemovedPlayerRows.size).toBe(0);
	expect(new Set(snapshot.playerRows)).toEqual(new Set(["keeper", "ghost"]));
	const operations = buildPublishOperations(world, snapshot);
	expect(operations.length).toBeGreaterThan(100);
	expect(operations[0]).toEqual({
		op: "remove",
		path: ["countries", String(removed[0])],
	});
	const keeperRow = world.playerRow("keeper");
	const ghostRow = world.playerRow("ghost");
	assert(keeperRow);
	assert(ghostRow);
	expect(operations).toContainEqual({
		op: "set",
		path: ["users", "keeper"] as const,
		value: keeperRow,
	});
	expect(operations).toContainEqual({
		op: "set",
		path: ["users", "ghost"] as const,
		value: ghostRow,
	});

	const sent: AppBatchOperation[][] = [];
	let calls = 0;
	const flaky = async (batch: AppBatchOperation[]) => {
		calls++;
		sent.push(batch);
		if (calls === 2) throw new Error("commit failed");
	};
	// Mirror server publish(): a rejected batch restores the snapshot.
	try {
		await runPublishBatches(flaky, operations);
		expect.unreachable("batch should have rejected");
	} catch (error) {
		expect(String(error)).toContain("commit failed");
		restorePublishState(world, snapshot);
	}
	// Nothing sent or unsent is lost: the failed attempt restores it all.
	expect(sent).toHaveLength(2);
	expect(world.dirtyCountryChunks.size).toBe(snapshot.countryChunks.length);
	expect(world.dirtyUserChunks.size).toBe(snapshot.userChunks.length);
	expect(world.dirtyCountries.size).toBe(snapshot.countries.length);
	expect(world.dirtyRemovedCountries).toEqual(new Set(snapshot.removed));
	expect(world.dirtyPlayerRows).toEqual(new Set(snapshot.playerRows));
	expect(world.dirtyRemovedPlayerRows).toEqual(
		new Set(snapshot.removedPlayerRows),
	);

	const retried: AppBatchOperation[][] = [];
	const retry = async (batch: AppBatchOperation[]) => {
		retried.push(batch);
	};
	const retrySnapshot = drainPublishState(world);
	await runPublishBatches(retry, buildPublishOperations(world, retrySnapshot));
	expect(retried.flat()).toEqual(operations);
	expect(world.dirtyCountryChunks.size).toBe(0);
	expect(world.dirtyUserChunks.size).toBe(0);
	expect(world.dirtyCountries.size).toBe(0);
	expect(world.dirtyRemovedCountries.size).toBe(0);
	expect(world.dirtyPlayerRows.size).toBe(0);
	expect(world.dirtyRemovedPlayerRows.size).toBe(0);
});

test("every slice is dispatched before the first one settles", async () => {
	const operations: AppBatchOperation[] = Array.from(
		{ length: PUBLISH_BATCH_SIZE + 1 },
		(_, i) => ({
			op: "set" as const,
			path: ["country_chunks", String(i)],
			value: { color_indexes: new Uint8Array(2) },
		}),
	);
	const started: number[] = [];
	let release: (() => void) | undefined;
	const gate = new Promise<void>((resolve) => {
		release = resolve;
	});
	const pending = runPublishBatches(async (slice) => {
		started.push(slice.length);
		if (started.length === 1) await gate;
	}, operations);
	// Slices are mapped synchronously, so the second is in flight while the
	// first is still blocked; a serial implementation would only see the first.
	expect(started).toEqual([PUBLISH_BATCH_SIZE, 1]);
	release?.();
	await pending;
});

test("a synchronously throwing batch still settles every slice", async () => {
	const operations: AppBatchOperation[] = Array.from(
		{ length: PUBLISH_BATCH_SIZE * 2 + 1 },
		(_, i) => ({
			op: "set" as const,
			path: ["country_chunks", String(i)],
			value: { color_indexes: new Uint8Array(2) },
		}),
	);
	const invoked: number[] = [];
	let firstSettled = false;
	// Deliberately non-async: a synchronous throw must not abort the map and
	// skip later slices or the pending first slice.
	const pending = runPublishBatches((slice) => {
		invoked.push(slice.length);
		if (invoked.length === 2) throw new Error("sync batch failure");
		if (invoked.length === 1)
			return new Promise<void>((resolve) =>
				setTimeout(() => {
					firstSettled = true;
					resolve();
				}, 10),
			);
		return Promise.resolve();
	}, operations);
	await expect(pending).rejects.toThrow("sync batch failure");
	expect(invoked).toEqual([PUBLISH_BATCH_SIZE, PUBLISH_BATCH_SIZE, 1]);
	expect(firstSettled).toBe(true);
});
