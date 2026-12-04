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
import { startVersoServer } from "./server";

setDefaultTimeout(120_000);
clearInheritedRuntimeEnv();

let server: Awaited<ReturnType<typeof startVersoServer>>;
let dataDir: string;
let serviceSockets: WebSocket[];

beforeAll(async () => {
	dataDir = await mkdtemp(join(tmpdir(), "verso-server-"));
	const [port, databasePort] = await Promise.all([freePort(), freePort()]);
	// The compactor's client is the only socket the server opens.
	const recorder = recordWebSockets();
	try {
		server = await startVersoServer({
			port,
			databasePort,
			dataDir,
			quiet: true,
		});
	} finally {
		recorder.restore();
	}
	serviceSockets = recorder.sockets;
});

afterAll(async () => {
	await server.stop();
	await rm(dataDir, { recursive: true, force: true });
});

test("the compactor's client reconnects after its connection drops", async () => {
	expect(server.client.status).toBe("connected");
	const dropped = new Promise<void>((resolve) => {
		server.client.on("disconnected", () => resolve());
	});
	for (const socket of serviceSockets) socket.close();
	await dropped;
	await eventually(
		"compactor client reconnected",
		() => server.client.status === "connected",
		15_000,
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
