import assert from "node:assert/strict";
import type { AppClient } from "./schema-types";
import { generateRoomCode, roomNamespace } from "./shared";
import { createQuorumTestClient, startQuorumTestRuntime } from "./test-runtime";

const runtime = await startQuorumTestRuntime();
const room = generateRoomCode();
const clientFor = (code: string) =>
	createQuorumTestClient({
		url: runtime.url,
		auth: { anonymous: true },
		storeNamespace: roomNamespace(code),
	});

let host: AppClient | undefined;
let guest: AppClient | undefined;

try {
	host = clientFor(room);
	await host.connect();
	guest = clientFor(room);
	await guest.connect();

	const created = await host.actions.call("create_room", {
		name: "Host",
		title: "Smoke test",
		template: "retro",
	});
	const cardA = await host.actions.call("add_card", {
		lane: "Start",
		text: "First idea",
	});
	const cardB = await host.actions.call("add_card", {
		lane: "Stop",
		text: "Second idea",
	});
	const joined = await guest.actions.call("join_room", { name: "Guest" });
	assert.equal(joined.read_only, false);

	await host.actions.call("start_vote", { duration_ms: 60_000 });
	await host.actions.call("cast_vote", { card_id: cardA.card_id });
	await host.actions.call("cast_vote", { card_id: cardA.card_id });
	await host.actions.call("cast_vote", { card_id: cardA.card_id });
	await host.actions.call("cast_vote", { card_id: cardB.card_id });
	await host.actions.call("cast_vote", { card_id: cardB.card_id });
	await guest.actions.call("cast_vote", { card_id: cardA.card_id });
	await guest.actions.call("cast_vote", { card_id: cardA.card_id });

	const closed = await host.actions.call("close_vote", {});
	assert.equal(closed.closed, true);
	assert.equal(closed.results_count, 2);
	const results = await host.store.query("results", {
		where: { room_code: room, round: 1 },
		orderBy: [{ rank: "asc" }],
	});
	assert.deepEqual(
		results.map((row) => row.votes),
		[5, 2],
	);
	assert.equal(
		(await host.store.get(["rooms", created.room_id]))?.votes_cast,
		7,
	);

	console.log("quorum smoke ok", {
		room,
		results: results.map((row) => ({ votes: row.votes, text: row.text })),
	});
} finally {
	host?.disconnect();
	guest?.disconnect();
	await runtime.stop();
}
