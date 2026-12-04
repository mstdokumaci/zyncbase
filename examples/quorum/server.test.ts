import { afterAll, beforeAll, expect, setDefaultTimeout, test } from "bun:test";
import { mkdtemp, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import {
	clearInheritedRuntimeEnv,
	eventually,
	freePort,
	recordWebSockets,
} from "../shared/test-helpers";
import { startQuorumServer } from "./server";
import { generateRoomCode } from "./shared";
import { startWorker } from "./worker";

setDefaultTimeout(120_000);
clearInheritedRuntimeEnv();

let server: Awaited<ReturnType<typeof startQuorumServer>>;
let dataDir: string;
let appPort: number;
let databasePort: number;

beforeAll(async () => {
	dataDir = await mkdtemp(join(tmpdir(), "quorum-server-"));
	[appPort, databasePort] = await Promise.all([freePort(), freePort()]);
	server = await startQuorumServer({
		port: appPort,
		databasePort,
		dataDir,
		quiet: true,
	});
});

afterAll(async () => {
	await server.stop();
	await rm(dataDir, { recursive: true, force: true });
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
				url: `ws://127.0.0.1:${databasePort}/ws`,
				tokenProvider: async () => token,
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
