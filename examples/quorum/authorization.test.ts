import { afterAll, expect, setDefaultTimeout, test } from "bun:test";
import { join } from "node:path";
import { mintToken, serviceAuth } from "@zyncbase/backend";
import type { AuthConfig } from "@zyncbase/client";
import { startZyncBase } from "zyncbase/dev";
import { type AppClient, createAppClient } from "./schema-types";
import { generateRoomCode, roomNamespace } from "./shared";

setDefaultTimeout(60_000);

// Quorum's own config and authorization.json, without the app server: each
// test signs in users and workers the way /session and the worker pool do.
const db = await startZyncBase({
	config: join(import.meta.dir, "zyncbase-config.json"),
	test: true,
});
afterAll(() => db.stop());

const newUser = () => `u:${crypto.randomUUID()}`;

/** A user token for `room`, with the claims /session gives a member. */
function userAuth(room: string, sub = newUser(), role = "member"): AuthConfig {
	return {
		token: mintToken({ secret: db.jwtSecret, sub, claims: { role, room } }),
	};
}

/** The room's worker: a service token, as the worker pool mints it. */
function workerAuth(room: string): AuthConfig {
	return serviceAuth({
		secret: db.serviceSecret,
		sub: `service:${room}`,
		claims: { room },
	});
}

/** Opens `room`'s namespace; the client disconnects before the database stops. */
async function connect(room: string, auth: AuthConfig): Promise<AppClient> {
	const client = createAppClient({
		url: db.databaseUrl,
		auth,
		storeNamespace: roomNamespace(room),
		reconnect: false,
	});
	db.onStop(() => client.disconnect());
	await client.connect();
	return client;
}

test("only the room's worker writes room data", async () => {
	const room = generateRoomCode();
	const worker = await connect(room, workerAuth(room));
	const member = await connect(room, userAuth(room));
	const card = { room_code: room, round: 1, lane: "Start", text: "Hi" };

	await expect(member.store.create("cards", card)).rejects.toMatchObject({
		code: "PERMISSION_DENIED",
	});
	const cardId = await worker.store.create("cards", card);
	// Everyone in the room reads cards.
	expect(await member.store.get(["cards", cardId])).toMatchObject(card);
});

test("members read only their own ballots", async () => {
	const room = generateRoomCode();
	const alice = newUser();
	const worker = await connect(room, workerAuth(room));
	for (const user_id of [alice, newUser()]) {
		await worker.store.create("ballots", {
			room_code: room,
			round: 1,
			user_id,
			card_id: "card-1",
			count: 2,
		});
	}

	const asAlice = await connect(room, userAuth(room, alice));
	const own = await asAlice.store.query("ballots", {
		where: { room_code: room },
	});
	expect(own.map((ballot) => ballot.user_id)).toEqual([alice]);
	// The worker reads every ballot to count the vote.
	const all = await worker.store.query("ballots", {
		where: { room_code: room },
	});
	expect(all).toHaveLength(2);
});

test("a token opens only its own room", async () => {
	const room = generateRoomCode();
	await expect(
		connect(room, userAuth(generateRoomCode())),
	).rejects.toMatchObject({ code: "NAMESPACE_UNAUTHORIZED" });
});

test("members call actions and only workers handle them", async () => {
	const room = generateRoomCode();
	const worker = await connect(room, workerAuth(room));
	await worker.actions.handle("close_room", () => ({ ok: true }));

	const member = await connect(room, userAuth(room));
	expect(await member.actions.call("close_room", {})).toEqual({ ok: true });
	// `invoke` needs the member role.
	const viewer = await connect(room, userAuth(room, newUser(), "viewer"));
	await expect(viewer.actions.call("close_room", {})).rejects.toMatchObject({
		code: "PERMISSION_DENIED",
	});
	// `register` needs a service token.
	await expect(
		member.actions.handle("close_room", () => ({ ok: true })),
	).rejects.toMatchObject({ code: "PERMISSION_DENIED" });
});
