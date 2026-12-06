import { afterAll, beforeAll, expect, setDefaultTimeout, test } from "bun:test";
import { join } from "node:path";
import {
	createTestRuntime,
	dropSockets,
	eventually,
	nextPresence,
	once,
	recordWebSockets,
	subscribeRows,
	type TestRuntime,
} from "../src/index.js";

setDefaultTimeout(60_000);

let rt: TestRuntime;
beforeAll(async () => {
	rt = await createTestRuntime({
		config: join(import.meta.dir, "../test/fixtures/zyncbase-config.json"),
	});
});
afterAll(() => rt.stop());

test("eventually resolves and times out", async () => {
	let count = 0;
	await expect(
		eventually("count to 3", () => (++count >= 3 ? count : 0)),
	).resolves.toBe(3);
	await expect(eventually("never", () => false, 100)).rejects.toThrow(
		"Timed out: never",
	);
});

test("subscribeRows resolves on matching rows and times out", async () => {
	const writer = await rt.connect({ auth: rt.anonymousAuth() });
	const reader = await rt.connect({ auth: rt.anonymousAuth() });
	const owner = crypto.randomUUID();
	const rows = await subscribeRows(reader, "tasks", {
		where: { owner: { eq: owner } },
	});
	expect(rows.rows).toEqual([]);

	await writer.store.create("tasks", { status: "active", owner });
	const matched = await rows.next((current) => current.length === 1);
	expect(matched[0]).toMatchObject({ status: "active", owner });

	await expect(
		rows.next((current) => current.length === 2, { timeoutMs: 100 }),
	).rejects.toThrow(/Timed out after 100ms waiting for rows in "tasks"/);
	await rows.unsubscribe();
});

test("subscribeRows resolves immediately and rejects waiters on unsubscribe", async () => {
	const reader = await rt.connect({ auth: rt.anonymousAuth() });
	const rows = await subscribeRows(reader, "tasks", {});
	await expect(rows.next(() => true)).resolves.toBeDefined();

	const pending = rows.next(() => false);
	await rows.unsubscribe();
	await expect(pending).rejects.toThrow("unsubscribed");
});

test("nextPresence waits for another user", async () => {
	const alice = await rt.connect({ auth: rt.userAuth({ sub: "u:alice" }) });
	const bob = await rt.connect({ auth: rt.userAuth({ sub: "u:bob" }) });
	await alice.presence.set({ status: "online" });

	const users = await nextPresence(
		bob,
		(current) => current.some((entry) => entry.data.status === "online"),
		{ timeoutMs: 5_000 },
	);
	expect(users.some((entry) => entry.data.status === "online")).toBe(true);
});

test("dropSockets disconnects and the client reconnects", async () => {
	const recorder = recordWebSockets();
	try {
		const client = await rt.connect({
			auth: rt.anonymousAuth(),
			reconnectDelay: 50,
		});
		const disconnected = once(client, "disconnected", { timeoutMs: 5_000 });
		dropSockets(recorder);
		const [detail] = await disconnected;
		expect(detail.code).toBeTruthy();
		await eventually(
			"reconnected",
			() => client.status === "connected",
			10_000,
		);
	} finally {
		recorder.restore();
	}
});
