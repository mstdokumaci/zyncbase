import { afterAll, expect, setDefaultTimeout, test } from "bun:test";
import type { AppClient } from "./schema-types";
import { generateRoomCode, roomNamespace } from "./shared";
import { createQuorumTestClient, startQuorumTestRuntime } from "./test-runtime";

setDefaultTimeout(60_000);

const runtime = await startQuorumTestRuntime();
const clients: AppClient[] = [];
afterAll(async () => {
	for (const client of clients) client.disconnect();
	await runtime.stop();
});

async function connect(room: string, service = false): Promise<AppClient> {
	const client = createQuorumTestClient({
		url: runtime.url,
		auth: service
			? runtime.serviceAuth({ sub: "service:authorization-test" })
			: runtime.anonymousAuth(),
		storeNamespace: roomNamespace(room),
		reconnect: false,
	});
	await client.connect();
	clients.push(client);
	return client;
}

test("anonymous clients call actions while direct writes stay service-only", async () => {
	const room = generateRoomCode();
	const member = await connect(room);
	const worker = await connect(room, true);
	const card = { room_code: room, round: 1, lane: "Start", text: "Hi" };

	await expect(member.store.create("cards", card)).rejects.toMatchObject({
		code: "PERMISSION_DENIED",
	});
	await expect(
		worker.actions.call("create_room", {
			name: "Service",
			title: "No user invocation",
			template: "list",
		}),
	).rejects.toMatchObject({ code: "PERMISSION_DENIED" });

	const created = await member.actions.call("create_room", {
		name: "Host",
		title: "Anonymous room",
		template: "list",
	});
	const cardId = await member.actions.call("add_card", {
		lane: "Ideas",
		text: "Created through the service worker",
	});
	expect(cardId.card_id).toBeTruthy();
	expect(await member.store.get(["rooms", created.room_id])).not.toBeNull();
});

test("reference-backed ballot rules expose only the current anonymous user's rows", async () => {
	const room = generateRoomCode();
	const host = await connect(room);
	await host.actions.call("create_room", {
		name: "Host",
		title: "Private ballots",
		template: "list",
	});
	const card = await host.actions.call("add_card", {
		lane: "Ideas",
		text: "One idea",
	});
	await host.actions.call("start_vote", { duration_ms: 60_000 });
	await host.actions.call("cast_vote", { card_id: card.card_id });

	const guest = await connect(room);
	const joined = await guest.actions.call("join_room", { name: "Guest" });
	const hostBallots = await host.store.query("ballots", {
		where: { room_code: room },
	});
	const guestBallots = await guest.store.query("ballots", {
		where: { room_code: room },
	});
	expect(hostBallots).toHaveLength(1);
	expect(hostBallots[0]?.user_id).not.toBe(joined.user_id);
	expect(guestBallots).toHaveLength(1);
	expect(guestBallots[0]?.user_id).toBe(joined.user_id);
	expect(await guest.store.get(["ballots", hostBallots[0]?.id])).toBeNull();
	expect(await host.store.get(["ballots", guestBallots[0]?.id])).toBeNull();
});

test("anonymous sessions can enter a room namespace by its link code", async () => {
	const sourceRoom = generateRoomCode();
	const targetRoom = generateRoomCode();
	const host = await connect(sourceRoom);
	await host.actions.call("create_room", {
		name: "Host",
		title: "Namespace",
		template: "list",
	});
	const visitor = await connect(targetRoom);
	expect(await visitor.store.query("rooms")).toHaveLength(0);
});
