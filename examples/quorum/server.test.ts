import { afterAll, beforeAll, expect, setDefaultTimeout, test } from "bun:test";
import { eventually, freePort, recordWebSockets } from "@zyncbase/testing";
import { startQuorumServer } from "./server";
import { generateRoomCode } from "./shared";
import { startWorker } from "./worker";

setDefaultTimeout(120_000);

let server: Awaited<ReturnType<typeof startQuorumServer>>;
let appPort: number;

beforeAll(async () => {
	appPort = await freePort();
	server = await startQuorumServer({ port: appPort, test: true });
});

afterAll(async () => {
	await server.stop();
});

async function memberToken(room: string): Promise<string> {
	const response = await fetch(`http://127.0.0.1:${appPort}/session`, {
		method: "POST",
		headers: { "content-type": "application/json" },
		body: JSON.stringify({ room }),
	});
	expect(response.status).toBe(200);
	return ((await response.json()) as { token: string }).token;
}

test("a worker whose handler registration fails closes its connection", async () => {
	const room = generateRoomCode();
	// Members may invoke actions but not register handlers for them.
	const token = await memberToken(room);
	const recorder = recordWebSockets();
	try {
		await expect(
			startWorker({
				code: room,
				url: server.databaseUrl,
				auth: { token },
			}),
		).rejects.toThrow();
	} finally {
		recorder.restore();
	}
	expect(recorder.sockets.length).toBeGreaterThan(0);
	await eventually(
		"failed worker sockets closed",
		() =>
			recorder.sockets.every(
				(socket) => socket.readyState === WebSocket.CLOSED,
			),
		5_000,
	);
});

test("same-origin mode hands the browser its own origin for /ws", async () => {
	const port = await freePort();
	const runtime = await startQuorumServer({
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
			body: JSON.stringify({ room: generateRoomCode() }),
		});
		expect(response.status).toBe(200);
		return (await response.json()) as { database_url: string };
	};
	try {
		expect((await session()).database_url).toBe(runtime.databaseUrl);
		process.env.QUORUM_SAME_ORIGIN_WS = "1";
		expect((await session()).database_url).toBe("ws://localhost:5173/ws");
	} finally {
		delete process.env.QUORUM_SAME_ORIGIN_WS;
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
