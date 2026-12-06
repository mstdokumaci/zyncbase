import { expect, test } from "bun:test";
import {
	decodeJwt,
	dropSockets,
	freePort,
	recordWebSockets,
	waitForHttp,
} from "../src/index.js";

test("freePort returns a usable port", async () => {
	const port = await freePort();
	expect(port).toBeGreaterThan(0);
});

test("waitForHttp gives up on a server that never answers", async () => {
	const server = Bun.serve({
		port: 0,
		hostname: "127.0.0.1",
		fetch: () => new Promise<Response>(() => {}),
	});
	try {
		await expect(
			waitForHttp(server.url.href, { timeoutMs: 200, label: "stalled" }),
		).rejects.toThrow("Timed out waiting for stalled");
	} finally {
		server.stop(true);
	}
});

test("recordWebSockets records and restores the constructor", () => {
	const Native = globalThis.WebSocket;
	const recorder = recordWebSockets();
	try {
		expect(globalThis.WebSocket).not.toBe(Native);
	} finally {
		recorder.restore();
	}
	expect(globalThis.WebSocket).toBe(Native);
});

test("dropSockets closes recorded sockets", () => {
	const recorder = recordWebSockets();
	try {
		const socket = new WebSocket("ws://127.0.0.1:1");
		socket.addEventListener("error", () => {});
		expect(recorder.sockets).toHaveLength(1);
		dropSockets(recorder);
		expect([WebSocket.CLOSING, WebSocket.CLOSED]).toContain(socket.readyState);
	} finally {
		recorder.restore();
	}
});

test("decodeJwt reads the payload", () => {
	const token = `x.${Buffer.from(JSON.stringify({ sub: "u:1" })).toString("base64url")}.y`;
	expect(decodeJwt(token)).toEqual({ sub: "u:1" });
});
