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
