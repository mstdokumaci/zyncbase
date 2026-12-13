import { afterAll, beforeAll, expect, setDefaultTimeout, test } from "bun:test";
import {
	dropSockets,
	eventually,
	freePort,
	once,
	recordWebSockets,
	type WebSocketRecorder,
} from "@zyncbase/testing";
import { startVersoServer } from "./server";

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
