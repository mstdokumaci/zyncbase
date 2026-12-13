import { afterAll, beforeAll, expect, setDefaultTimeout, test } from "bun:test";
import {
	dropSockets,
	eventually,
	freePort,
	once,
	recordWebSockets,
	type WebSocketRecorder,
} from "@zyncbase/testing";
import { nextUtcHourMs, startVersoServer } from "./server";

setDefaultTimeout(120_000);

let server: Awaited<ReturnType<typeof startVersoServer>>;
let recorder: WebSocketRecorder;

beforeAll(async () => {
	// The compactor's client is the only socket the server opens.
	recorder = recordWebSockets();
	try {
		server = await startVersoServer({ port: await freePort(), test: true });
	} finally {
		recorder.restore();
	}
});

afterAll(async () => {
	await server.stop();
});

test("the compactor's client reconnects after its connection drops", async () => {
	expect(server.client.status).toBe("connected");
	const dropped = once(server.client, "disconnected");
	dropSockets(recorder);
	await dropped;
	await eventually(
		"compactor client reconnected",
		() => server.client.status === "connected",
		15_000,
	);
});

test("same-origin mode hands the browser its own origin for /ws", async () => {
	const port = await freePort();
	const runtime = await startVersoServer({
		port,
		origins: ["http://localhost:5173"],
		test: true,
	});
	const session = async () => {
		const response = await fetch(`http://127.0.0.1:${port}/session`, {
			method: "POST",
			headers: {
				"content-type": "application/json",
				origin: "http://localhost:5173",
			},
			body: JSON.stringify({ email: "ada@verso.test" }),
		});
		expect(response.status).toBe(200);
		return (await response.json()) as { database_url: string };
	};
	try {
		expect((await session()).database_url).toBe(runtime.databaseUrl);
		process.env.VERSO_SAME_ORIGIN_WS = "1";
		expect((await session()).database_url).toBe("ws://localhost:5173/ws");
	} finally {
		delete process.env.VERSO_SAME_ORIGIN_WS;
		await runtime.stop();
	}
});

test("nextUtcHourMs schedules the next UTC hour boundary strictly ahead", () => {
	expect(nextUtcHourMs(Date.UTC(2026, 0, 1, 3, 59, 59), 4)).toBe(1000);
	expect(nextUtcHourMs(Date.UTC(2026, 0, 1, 4, 0, 0), 4)).toBe(86_400_000);
	expect(nextUtcHourMs(Date.UTC(2026, 0, 1, 15, 30, 0), 4)).toBe(
		12.5 * 3_600_000,
	);
});

test("scheduled reset wipes user pages and re-seeds Welcome", async () => {
	const port = await freePort();
	const runtime = await startVersoServer({
		port,
		test: true,
		dailyResetDelayMs: 1_500,
	});
	try {
		const initialWelcome = await runtime.client.store.queryOne("pages", {
			where: { slug: "welcome" },
		});
		expect(initialWelcome).not.toBeNull();
		const rootId = await runtime.client.store.create("pages", {
			title: "Scratchpad",
			icon: "📝",
			position: 2000,
			compaction_version: 0,
		});
		await runtime.client.store.create("pages", {
			title: "Nested note",
			icon: "📄",
			parent_id: rootId,
			position: 1000,
			compaction_version: 0,
		});
		expect(
			await runtime.client.store.queryAll("pages", { pageSize: 200 }),
		).toHaveLength(3);

		await eventually(
			"workspace reset re-seeds welcome and removes user pages",
			async () => {
				const pages = await runtime.client.store.queryAll("pages", {
					pageSize: 200,
				});
				return (
					pages.length === 1 &&
					pages[0]?.slug === "welcome" &&
					pages[0]?.id !== initialWelcome?.id
				);
			},
			10_000,
		);
	} finally {
		await runtime.stop();
	}
});

// Runs last: it stops the shared server.
test("a second stop() waits for the first one to finish", async () => {
	let firstDone = false;
	const first = server.stop().then(() => {
		firstDone = true;
	});
	await server.stop();
	expect(firstDone).toBe(true);
	await first;
});
