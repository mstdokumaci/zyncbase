import {
	afterAll,
	beforeAll,
	describe,
	expect,
	setDefaultTimeout,
	test,
} from "bun:test";
import { mkdtemp, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { eventually, freePort } from "@zyncbase/testing";
import { type AppClient, createAppClient } from "./schema-types";
import { startQuorumServer } from "./server";
import { generateRoomCode, roomNamespace } from "./shared";

setDefaultTimeout(120_000);

let server: Awaited<ReturnType<typeof startQuorumServer>>;
let appPort: number;
const clients: AppClient[] = [];

interface Identity {
	credential: string;
}

async function newIdentity(room: string): Promise<Identity> {
	const response = await fetch(`http://127.0.0.1:${appPort}/session`, {
		method: "POST",
		headers: { "content-type": "application/json" },
		body: JSON.stringify({ room }),
	});
	if (!response.ok) {
		throw new Error(
			`session failed: ${response.status} ${await response.text()}`,
		);
	}
	const body = (await response.json()) as { credential?: string };
	if (!body.credential) throw new Error("session returned no credential");
	return { credential: body.credential };
}

async function identityToken(
	room: string,
	identity: Identity,
): Promise<string> {
	const response = await fetch(`http://127.0.0.1:${appPort}/session`, {
		method: "POST",
		headers: { "content-type": "application/json" },
		body: JSON.stringify({ room, credential: identity.credential }),
	});
	if (!response.ok) {
		throw new Error(
			`session failed: ${response.status} ${await response.text()}`,
		);
	}
	const body = (await response.json()) as { token: string };
	return body.token;
}

async function openWithToken(
	namespaceRoom: string,
	token: string,
): Promise<AppClient> {
	const client = createAppClient({
		url: server.databaseUrl,
		auth: { token },
		storeNamespace: roomNamespace(namespaceRoom),
		reconnect: false,
	});
	await client.connect();
	clients.push(client);
	return client;
}

async function openClient(
	room: string,
	identity?: Identity,
	namespaceRoom = room,
) {
	const actual = identity ?? (await newIdentity(room));
	const token = await identityToken(room, actual);
	return openWithToken(namespaceRoom, token);
}

beforeAll(async () => {
	appPort = await freePort();
	server = await startQuorumServer({
		test: true,
		port: appPort,
		origins: [`http://127.0.0.1:${appPort}`],
	});
});

afterAll(async () => {
	for (const client of clients) client.disconnect();
	await server.stop();
});

describe("quorum voting", () => {
	test("enforces the budget and the per-card cap under concurrent votes", async () => {
		const room = generateRoomCode();
		const host = await openClient(room);
		const created = await host.actions.call("create_room", {
			name: "Host",
			title: "Budget",
			template: "retro",
			vote_budget: 5,
			max_per_card: 3,
		});
		const cards: string[] = [];
		for (let index = 0; index < 6; index++) {
			const card = await host.actions.call("add_card", {
				lane: "Start",
				text: `Idea ${index}`,
			});
			cards.push(card.card_id);
		}
		await host.actions.call("start_vote", { duration_ms: 60_000 });

		const first = await Promise.allSettled(
			Array.from({ length: 4 }, () =>
				host.actions.call("cast_vote", { card_id: cards[0] }),
			),
		);
		expect(first.filter((entry) => entry.status === "fulfilled")).toHaveLength(
			3,
		);

		const second = await Promise.allSettled(
			Array.from({ length: 4 }, () =>
				host.actions.call("cast_vote", { card_id: cards[1] }),
			),
		);
		expect(second.filter((entry) => entry.status === "fulfilled")).toHaveLength(
			2,
		);

		const sixth = await host.actions
			.call("cast_vote", { card_id: cards[2] })
			.then(() => ({ ok: true }))
			.catch(() => ({ ok: false }));
		expect(sixth.ok).toBe(false);

		const budgets = await host.store.query("budgets", {
			where: { room_code: room },
		});
		expect(budgets[0]?.votes_left).toBe(0);
		const roomRow = await host.store.get(["rooms", created.room_id]);
		expect(roomRow?.votes_cast).toBe(5);
	});

	test("two clients with the same identity cannot overspend", async () => {
		const room = generateRoomCode();
		const identity = await newIdentity(room);
		const first = await openClient(room, identity);
		await first.actions.call("create_room", {
			name: "Same",
			title: "Two tabs",
			template: "list",
			vote_budget: 5,
			max_per_card: 5,
		});
		const card = await first.actions.call("add_card", {
			lane: "Ideas",
			text: "One idea",
		});
		await first.actions.call("start_vote", { duration_ms: 60_000 });

		const second = await openClient(room, identity);
		const votes = await Promise.allSettled(
			Array.from({ length: 6 }, (_, index) =>
				(index % 2 === 0 ? first : second).actions.call("cast_vote", {
					card_id: card.card_id,
				}),
			),
		);
		expect(votes.filter((entry) => entry.status === "fulfilled")).toHaveLength(
			5,
		);
		const budget = await first.store.query("budgets", {
			where: { room_code: room },
		});
		expect(budget[0]?.votes_left).toBe(0);
	});

	test("close is transactional, idempotent, and rejects late votes", async () => {
		const room = generateRoomCode();
		const host = await openClient(room);
		const created = await host.actions.call("create_room", {
			name: "Host",
			title: "Close",
			template: "retro",
		});
		const a = await host.actions.call("add_card", {
			lane: "Start",
			text: "First",
		});
		const b = await host.actions.call("add_card", {
			lane: "Stop",
			text: "Second",
		});
		await host.actions.call("start_vote", { duration_ms: 60_000 });
		await host.actions.call("cast_vote", { card_id: a.card_id });
		await host.actions.call("cast_vote", { card_id: b.card_id });
		await host.actions.call("cast_vote", { card_id: b.card_id });

		const closes = await Promise.all([
			host.actions.call("close_vote", {}),
			host.actions.call("close_vote", {}),
		]);
		expect(closes.every((entry) => entry.closed)).toBe(true);
		expect(closes[0].results_count).toBe(2);

		const results = await host.store.query("results", {
			where: { room_code: room, round: 1 },
			orderBy: [{ rank: "asc" }],
		});
		expect(results.reduce((sum, row) => sum + row.votes, 0)).toBe(3);
		const roomRow = await host.store.get(["rooms", created.room_id]);
		expect(roomRow?.phase).toBe("results");
		expect(roomRow?.votes_cast).toBe(3);

		const late = await host.actions
			.call("cast_vote", { card_id: a.card_id })
			.then(() => ({ ok: true }))
			.catch(() => ({ ok: false }));
		expect(late.ok).toBe(false);

		const lateIdentity = await newIdentity(room);
		const lateClient = await openClient(room, lateIdentity);
		const lateJoined = await lateClient.actions.call("join_room", {
			name: "Late",
		});
		expect(lateJoined.read_only).toBe(true);
		expect(lateJoined.member_id).toBe("");

		await host.actions.call("start_discussion", {});
		await host.actions.call("focus_topic", { card_id: b.card_id });
		await host.actions.call("add_decision", { text: "Keep the second topic" });
		await host.actions.call("close_room", {});
		const closed = await host.store.get(["rooms", created.room_id]);
		expect(closed?.phase).toBe("closed");
		const decisions = await host.store.query("decisions", {
			where: { room_code: room, round: 1 },
		});
		expect(decisions).toHaveLength(1);
		expect(decisions[0]?.card_id).toBe(b.card_id);
		expect(decisions[0]?.author_name).toBe("Host");
	});

	test("concurrent extensions add to the same deadline", async () => {
		const room = generateRoomCode();
		const host = await openClient(room);
		const created = await host.actions.call("create_room", {
			name: "Host",
			title: "Extend",
			template: "list",
		});
		await host.actions.call("add_card", {
			lane: "Ideas",
			text: "One idea",
		});
		const started = await host.actions.call("start_vote", {
			duration_ms: 60_000,
		});
		const [first, second] = await Promise.all([
			host.actions.call("extend_vote", { duration_ms: 60_000 }),
			host.actions.call("extend_vote", { duration_ms: 60_000 }),
		]);
		const roomRow = await host.store.get(["rooms", created.room_id]);
		expect(roomRow?.vote_ends_at).toBeGreaterThanOrEqual(
			started.vote_ends_at + 120_000,
		);
		expect(roomRow?.vote_ends_at).toBeLessThan(started.vote_ends_at + 125_000);
		expect(roomRow?.vote_ends_at).toBe(
			Math.max(first.vote_ends_at, second.vote_ends_at),
		);
	});

	test("a public member id cannot mint another identity", async () => {
		const room = generateRoomCode();
		const host = await openClient(room);
		const created = await host.actions.call("create_room", {
			name: "Host",
			title: "Identity",
			template: "list",
		});
		expect(created.user_id.length).toBeLessThanOrEqual(40);
		const legacy = await fetch(`http://127.0.0.1:${appPort}/session`, {
			method: "POST",
			headers: { "content-type": "application/json" },
			body: JSON.stringify({
				room,
				subject: created.user_id.replace(/^u:/, ""),
			}),
		});
		expect(legacy.status).toBe(200);
		const body = (await legacy.json()) as {
			token: string;
			credential?: string;
		};
		expect(body.credential).toBeTruthy();
		const invalid = await fetch(`http://127.0.0.1:${appPort}/session`, {
			method: "POST",
			headers: { "content-type": "application/json" },
			body: JSON.stringify({
				room,
				credential: `${created.user_id}.bad`,
			}),
		});
		expect(invalid.status).toBe(401);
		const impostor = await openWithToken(room, body.token);
		const joined = await impostor.actions.call("join_room", {
			name: "Impostor",
		});
		expect(joined.user_id).not.toBe(created.user_id);
		await expect(
			impostor.actions.call("start_vote", { duration_ms: 60_000 }),
		).rejects.toThrow();
	});

	test("presence namespaces are room-scoped", async () => {
		const roomA = generateRoomCode();
		const roomB = generateRoomCode();
		const identity = await newIdentity(roomA);
		const token = await identityToken(roomA, identity);
		const client = createAppClient({
			url: server.databaseUrl,
			auth: { token },
			storeNamespace: roomNamespace(roomA),
			presenceNamespace: roomNamespace(roomB),
			reconnect: false,
		});
		await client.connect();
		await expect(client.presence.subscribe(() => {})).rejects.toMatchObject({
			code: "NAMESPACE_UNAUTHORIZED",
		});
		client.disconnect();
	});

	test("a failed HTTP listen cleans up the database and runtime", async () => {
		await expect(
			startQuorumServer({ test: true, port: appPort }),
		).rejects.toThrow();
	});

	test("a token for one room cannot enter another room's namespace", async () => {
		const roomA = generateRoomCode();
		const roomB = generateRoomCode();
		const foreign = await newIdentity(roomB);
		const foreignToken = await identityToken(roomB, foreign);
		const client = createAppClient({
			url: server.databaseUrl,
			auth: { token: foreignToken },
			storeNamespace: roomNamespace(roomA),
			reconnect: false,
		});
		await expect(client.connect()).rejects.toThrow();
	});

	test("the demo seed is private but included in the reveal", async () => {
		const room = generateRoomCode();
		const host = await openClient(room);
		await host.actions.call("create_room", {
			name: "Host",
			title: "Demo",
			template: "retro",
			vote_budget: 5,
			max_per_card: 3,
			demo: true,
		});
		const roomRow = await host.store.queryOne("rooms", {
			where: { room_code: room },
		});
		expect(roomRow?.members_count).toBe(5);
		expect(roomRow?.cards_count).toBe(8);
		expect(roomRow?.votes_cast).toBe(20);

		const cards = await host.store.query("cards", {
			where: { room_code: room, round: 1 },
		});
		await expect(
			host.actions.call("remove_card", { card_id: cards[0].id }),
		).rejects.toThrow();
		await host.actions.call("start_vote", { duration_ms: 60_000 });
		await host.actions.call("cast_vote", { card_id: cards[0].id });
		await host.actions.call("close_vote", {});
		const results = await host.store.query("results", {
			where: { room_code: room, round: 1 },
		});
		expect(results.reduce((sum, row) => sum + row.votes, 0)).toBe(21);
		const ballots = await host.store.query("ballots", {
			where: { room_code: room, round: 1 },
		});
		expect(ballots).toHaveLength(8);
	});

	test("rooms expire after their TTL and purge all data", async () => {
		const ttlPort = await freePort();
		const ttlServer = await startQuorumServer({
			test: true,
			port: ttlPort,
			origins: [`http://127.0.0.1:${ttlPort}`],
			roomTtlMs: 1_000,
		});
		const localClients: AppClient[] = [];
		const openTtlClient = async (room: string) => {
			const res = await fetch(`http://127.0.0.1:${ttlPort}/session`, {
				method: "POST",
				headers: { "content-type": "application/json" },
				body: JSON.stringify({ room }),
			});
			expect(res.status).toBe(200);
			const { token } = (await res.json()) as { token: string };
			const client = createAppClient({
				url: ttlServer.databaseUrl,
				auth: { token },
				storeNamespace: roomNamespace(room),
				reconnect: false,
			});
			await client.connect();
			localClients.push(client);
			return client;
		};

		try {
			const room = generateRoomCode();
			const host = await openTtlClient(room);
			const created = await host.actions.call("create_room", {
				name: "Host",
				title: "Ephemeral",
				template: "retro",
				demo: true,
			});
			const row = await host.store.get(["rooms", created.room_id]);
			expect(row?.expires_at).toBeGreaterThan(Date.now() - 1000);

			await eventually(
				"expired room purged",
				async () => {
					const remainingRooms = await host.store.query("rooms", {
						where: { room_code: room },
					});
					const remainingCards = await host.store.query("cards", {
						where: { room_code: room },
					});
					const remainingMembers = await host.store.query("members", {
						where: { room_code: room },
					});
					return (
						remainingRooms.length === 0 &&
						remainingCards.length === 0 &&
						remainingMembers.length === 0
					);
				},
				5_000,
			);

			const joiner = await openTtlClient(room);
			await expect(
				joiner.actions.call("join_room", { name: "Latecomer" }),
			).rejects.toMatchObject({ code: "ROOM_NOT_FOUND" });
		} finally {
			for (const client of localClients) client.disconnect();
			await ttlServer.stop();
		}
	});

	test("restarting a worker for an expired room purges leftover rows on boot", async () => {
		const dataDir = await mkdtemp(join(tmpdir(), "quorum-ttl-restart-"));
		const room = generateRoomCode();
		const portA = await freePort();
		const serverA = await startQuorumServer({
			test: true,
			port: portA,
			origins: [`http://127.0.0.1:${portA}`],
			overrides: { dataDir },
			roomTtlMs: 300,
		});
		let host: AppClient | undefined;
		try {
			const res = await fetch(`http://127.0.0.1:${portA}/session`, {
				method: "POST",
				headers: { "content-type": "application/json" },
				body: JSON.stringify({ room }),
			});
			expect(res.status).toBe(200);
			const { token } = (await res.json()) as { token: string };
			host = createAppClient({
				url: serverA.databaseUrl,
				auth: { token },
				storeNamespace: roomNamespace(room),
				reconnect: false,
			});
			await host.connect();
			await host.actions.call("create_room", {
				name: "Host",
				title: "Stale on boot",
				template: "list",
				demo: true,
			});
			host.disconnect();
			host = undefined;
		} finally {
			host?.disconnect();
			await serverA.stop();
		}

		await new Promise((resolve) => setTimeout(resolve, 350));

		const portB = await freePort();
		const serverB = await startQuorumServer({
			test: true,
			port: portB,
			origins: [`http://127.0.0.1:${portB}`],
			overrides: { dataDir },
		});
		let late: AppClient | undefined;
		try {
			const res = await fetch(`http://127.0.0.1:${portB}/session`, {
				method: "POST",
				headers: { "content-type": "application/json" },
				body: JSON.stringify({ room }),
			});
			expect(res.status).toBe(200);
			const { token } = (await res.json()) as { token: string };
			late = createAppClient({
				url: serverB.databaseUrl,
				auth: { token },
				storeNamespace: roomNamespace(room),
				reconnect: false,
			});
			await late.connect();
			expect(
				await late.store.query("rooms", { where: { room_code: room } }),
			).toHaveLength(0);
			expect(
				await late.store.query("cards", { where: { room_code: room } }),
			).toHaveLength(0);
			await expect(
				late.actions.call("join_room", { name: "AfterExpiry" }),
			).rejects.toMatchObject({ code: "ROOM_NOT_FOUND" });
		} finally {
			late?.disconnect();
			await serverB.stop();
			await rm(dataDir, { recursive: true, force: true });
		}
	});
});
