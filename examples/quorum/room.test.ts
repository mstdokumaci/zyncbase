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
import { eventually } from "@zyncbase/testing";
import type { AppClient } from "./schema-types";
import { generateRoomCode, roomNamespace } from "./shared";
import { createQuorumTestClient, startQuorumTestRuntime } from "./test-runtime";

setDefaultTimeout(120_000);

let runtime: Awaited<ReturnType<typeof startQuorumTestRuntime>> | undefined;
const clients: AppClient[] = [];

function testRuntime(): Awaited<ReturnType<typeof startQuorumTestRuntime>> {
	if (!runtime) throw new Error("Quorum test runtime is not ready");
	return runtime;
}

async function openClient(
	room: string,
	db: Awaited<ReturnType<typeof startQuorumTestRuntime>> = testRuntime(),
	track = true,
): Promise<AppClient> {
	const client = createQuorumTestClient({
		url: db.url,
		auth: { anonymous: true },
		storeNamespace: roomNamespace(room),
		reconnect: false,
	});
	await client.connect();
	if (track) clients.push(client);
	return client;
}

beforeAll(async () => {
	runtime = await startQuorumTestRuntime();
});

afterAll(async () => {
	for (const client of clients) client.disconnect();
	await runtime?.stop();
});

describe("quorum anonymous rooms", () => {
	test("a cold room call starts its worker and records the anonymous user", async () => {
		const room = generateRoomCode();
		const host = await openClient(room);
		const created = await host.actions.call("create_room", {
			name: "Host",
			title: "Cold room",
			template: "retro",
		});

		expect(created.user_id).toBeTruthy();
		expect(await host.store.get(["users", created.user_id])).not.toBeNull();
		expect(await host.store.get(["rooms", created.room_id])).toMatchObject({
			host_user_id: created.user_id,
			room_code: room,
		});
	});

	test("members read only their own referenced ballots", async () => {
		const room = generateRoomCode();
		const host = await openClient(room);
		const created = await host.actions.call("create_room", {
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

		const guest = await openClient(room);
		const joined = await guest.actions.call("join_room", { name: "Guest" });
		expect(joined.user_id).not.toBe(created.user_id);
		const hostBudgets = await host.store.query("budgets", {
			where: { room_code: room },
		});
		const guestBudgets = await guest.store.query("budgets", {
			where: { room_code: room },
		});
		expect(hostBudgets).toHaveLength(1);
		expect(hostBudgets[0]?.user_id).toBe(created.user_id);
		expect(guestBudgets).toHaveLength(1);
		expect(guestBudgets[0]?.user_id).toBe(joined.user_id);
		const hostBallots = await host.store.query("ballots", {
			where: { room_code: room },
		});
		expect(hostBallots[0]?.user_id).toBe(created.user_id);
		const guestBallots = await guest.store.query("ballots", {
			where: { room_code: room },
		});
		expect(hostBallots).toHaveLength(1);
		expect(guestBallots).toHaveLength(1);
		expect(guestBallots[0]?.user_id).toBe(joined.user_id);
		expect(await guest.store.get(["ballots", hostBallots[0]?.id])).toBeNull();
		expect(await host.store.get(["ballots", guestBallots[0]?.id])).toBeNull();
	});

	test("enforces the vote budget and per-card cap under concurrent votes", async () => {
		const room = generateRoomCode();
		const host = await openClient(room);
		const created = await host.actions.call("create_room", {
			name: "Host",
			title: "Budget",
			template: "retro",
			vote_budget: 5,
			max_per_card: 3,
		});
		const first = await host.actions.call("add_card", {
			lane: "Start",
			text: "First",
		});
		const second = await host.actions.call("add_card", {
			lane: "Stop",
			text: "Second",
		});
		await host.actions.call("start_vote", { duration_ms: 60_000 });

		const firstVotes = await Promise.allSettled(
			Array.from({ length: 4 }, () =>
				host.actions.call("cast_vote", { card_id: first.card_id }),
			),
		);
		const secondVotes = await Promise.allSettled(
			Array.from({ length: 4 }, () =>
				host.actions.call("cast_vote", { card_id: second.card_id }),
			),
		);
		expect(
			firstVotes.filter((vote) => vote.status === "fulfilled"),
		).toHaveLength(3);
		expect(
			secondVotes.filter((vote) => vote.status === "fulfilled"),
		).toHaveLength(2);
		expect(await host.store.get(["rooms", created.room_id])).toMatchObject({
			votes_cast: 5,
		});
	});

	test("close is transactional and remains idempotent", async () => {
		const room = generateRoomCode();
		const host = await openClient(room);
		const created = await host.actions.call("create_room", {
			name: "Host",
			title: "Close",
			template: "retro",
		});
		const card = await host.actions.call("add_card", {
			lane: "Start",
			text: "Keep the idea",
		});
		await host.actions.call("start_vote", { duration_ms: 60_000 });
		await host.actions.call("cast_vote", { card_id: card.card_id });

		const closes = await Promise.all([
			host.actions.call("close_vote", {}),
			host.actions.call("close_vote", {}),
		]);
		expect(closes.every((result) => result.closed)).toBe(true);
		expect(closes[0]?.results_count).toBe(1);
		await expect(
			host.actions.call("cast_vote", { card_id: card.card_id }),
		).rejects.toThrow();
		await host.actions.call("start_discussion", {});
		await host.actions.call("focus_topic", { card_id: card.card_id });
		await host.actions.call("add_decision", { text: "Keep it" });
		await host.actions.call("close_room", {});
		expect(await host.store.get(["rooms", created.room_id])).toMatchObject({
			phase: "closed",
		});
	});

	test("concurrent vote extensions add to the same deadline", async () => {
		const room = generateRoomCode();
		const host = await openClient(room);
		const created = await host.actions.call("create_room", {
			name: "Host",
			title: "Extend",
			template: "list",
		});
		await host.actions.call("add_card", { lane: "Ideas", text: "One idea" });
		const started = await host.actions.call("start_vote", {
			duration_ms: 60_000,
		});
		const [first, second] = await Promise.all([
			host.actions.call("extend_vote", { duration_ms: 60_000 }),
			host.actions.call("extend_vote", { duration_ms: 60_000 }),
		]);
		const finalDeadline = Math.max(first.vote_ends_at, second.vote_ends_at);
		expect(finalDeadline).toBeGreaterThanOrEqual(
			started.vote_ends_at + 120_000,
		);
		expect(await host.store.get(["rooms", created.room_id])).toMatchObject({
			vote_ends_at: finalDeadline,
		});
	});

	test("demo users and room data are removed after the room TTL", async () => {
		const shortRuntime = await startQuorumTestRuntime({ roomTtlMs: 1_000 });
		const room = generateRoomCode();
		const host = await openClient(room, shortRuntime, false);
		try {
			const created = await host.actions.call("create_room", {
				name: "Host",
				title: "Demo cleanup",
				template: "retro",
				demo: true,
			});
			const row = await host.store.get(["rooms", created.room_id]);
			const demoUserIds = (row?.demo_user_ids ?? []).filter(
				(value): value is string => typeof value === "string",
			);
			expect(demoUserIds).toHaveLength(4);
			for (const userId of demoUserIds) {
				expect(await host.store.get(["users", userId])).not.toBeNull();
			}
			await eventually(
				"room and demo users purged",
				async () => {
					const rooms = await host.store.query("rooms", {
						where: { room_code: room },
					});
					const users = await Promise.all(
						demoUserIds.map((id) => host.store.get(["users", id])),
					);
					return rooms.length === 0 && users.every((user) => user === null);
				},
				5_000,
			);
		} finally {
			host.disconnect();
			await shortRuntime.stop();
		}
	});

	test("a worker starting after expiry purges persisted demo users", async () => {
		const dataDir = await mkdtemp(join(tmpdir(), "quorum-ttl-restart-"));
		const room = generateRoomCode();
		let firstRuntime:
			| Awaited<ReturnType<typeof startQuorumTestRuntime>>
			| undefined;
		let host: AppClient | undefined;
		let demoUserIds: string[] = [];
		try {
			firstRuntime = await startQuorumTestRuntime({
				roomTtlMs: 300,
				overrides: { dataDir },
			});
			host = await openClient(room, firstRuntime, false);
			const created = await host.actions.call("create_room", {
				name: "Host",
				title: "Stale on boot",
				template: "list",
				demo: true,
			});
			demoUserIds = (
				(await host.store.get(["rooms", created.room_id]))?.demo_user_ids ?? []
			).filter((value): value is string => typeof value === "string");
			host.disconnect();
			host = undefined;
			await firstRuntime.stop();
			firstRuntime = undefined;

			await new Promise((resolve) => setTimeout(resolve, 350));
			const nextRuntime = await startQuorumTestRuntime({
				overrides: { dataDir },
			});
			const late = await openClient(room, nextRuntime, false);
			try {
				// The worker purges the expired room on boot, before it serves the call.
				await expect(
					late.actions.call("join_room", { name: "After expiry" }),
				).rejects.toMatchObject({ code: "ROOM_NOT_FOUND" });
				for (const userId of demoUserIds) {
					expect(await late.store.get(["users", userId])).toBeNull();
				}
			} finally {
				late.disconnect();
				await nextRuntime.stop();
			}
		} finally {
			host?.disconnect();
			await firstRuntime?.stop();
			await rm(dataDir, { recursive: true, force: true });
		}
	});
});
