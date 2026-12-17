import { expect } from "bun:test";
import { connect } from "node:net";
import { createClient } from "@zyncbase/client";

const MAX_TICKET_BODY_BYTES = 4 * 1024;
/** Must match the server's `security.allowedOrigins` in e2e.test.ts. */
export const ALLOWED_ORIGIN = "https://app.example.test";
export const WILDCARD_ORIGIN = "https://*.wild.example.test";
const FORBIDDEN_ORIGIN = "https://evil.example.test";
const WILDCARD_SUBDOMAIN = "https://tenant.wild.example.test";
const WILDCARD_DEEP_SUBDOMAIN = "https://a.b.wild.example.test";
const WILDCARD_APEX = "https://wild.example.test";
const WILDCARD_SIBLING = "https://evilwild.example.test";

/** Status of a raw WebSocket upgrade, read before any handshake completes. */
function upgradeStatus(port: number, origin: string): Promise<number> {
	return new Promise((resolve, reject) => {
		const socket = connect(port, "127.0.0.1", () => {
			socket.write(
				[
					"GET /?ticket=zyc_tk_invalid.ticket HTTP/1.1",
					`Host: 127.0.0.1:${port}`,
					"Connection: Upgrade",
					"Upgrade: websocket",
					"Sec-WebSocket-Version: 13",
					"Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==",
					`Origin: ${origin}`,
					"",
					"",
				].join("\r\n"),
			);
		});
		let statusLine = "";
		socket.on("data", (chunk) => {
			statusLine += chunk.toString();
			const lineEnd = statusLine.indexOf("\r\n");
			if (lineEnd === -1) return;
			resolve(Number(statusLine.slice(0, lineEnd).split(" ")[1]));
			socket.destroy();
		});
		socket.once("error", reject);
	});
}

async function checkOrigins(port: number, endpoint: string): Promise<void> {
	// Preflight: allowed origins get the CORS grant, others and no-Origin get 403.
	const preflight = await fetch(endpoint, {
		method: "OPTIONS",
		headers: {
			Origin: ALLOWED_ORIGIN,
			"Access-Control-Request-Method": "POST",
			"Access-Control-Request-Headers": "content-type",
		},
	});
	expect(preflight.status).toBe(204);
	expect(preflight.headers.get("access-control-allow-origin")).toBe(
		ALLOWED_ORIGIN,
	);
	expect(preflight.headers.get("vary")).toBe("Origin");
	expect(preflight.headers.get("access-control-allow-methods")).toBe("POST");
	expect(preflight.headers.get("access-control-allow-headers")).toContain(
		"content-type",
	);
	for (const headers of [{ Origin: FORBIDDEN_ORIGIN }, {}] as Array<
		Record<string, string>
	>) {
		const denied = await fetch(endpoint, { method: "OPTIONS", headers });
		expect(denied.status).toBe(403);
		await denied.body?.cancel();
	}

	// POST: an allowed origin (any case) can read the ticket; another cannot get one.
	const upper = ALLOWED_ORIGIN.toUpperCase();
	const allowed = await fetch(endpoint, {
		method: "POST",
		headers: { "Content-Type": "application/json", Origin: upper },
		body: anonymousBody(),
	});
	expect(allowed.status).toBe(200);
	expect(allowed.headers.get("access-control-allow-origin")).toBe(upper);
	await allowed.body?.cancel();
	const forbidden = await fetch(endpoint, {
		method: "POST",
		headers: { "Content-Type": "application/json", Origin: FORBIDDEN_ORIGIN },
		body: anonymousBody(),
	});
	expect(forbidden.status).toBe(403);
	expect(await forbidden.json()).toMatchObject({ code: "PERMISSION_DENIED" });

	// Wildcard: a leftmost `*.` entry matches one or more subdomain labels.
	for (const origin of [WILDCARD_SUBDOMAIN, WILDCARD_DEEP_SUBDOMAIN]) {
		const preflight = await fetch(endpoint, {
			method: "OPTIONS",
			headers: { Origin: origin, "Access-Control-Request-Method": "POST" },
		});
		expect(preflight.status).toBe(204);
		expect(preflight.headers.get("access-control-allow-origin")).toBe(origin);
	}
	const wildcardTicket = await fetch(endpoint, {
		method: "POST",
		headers: { "Content-Type": "application/json", Origin: WILDCARD_SUBDOMAIN },
		body: anonymousBody(),
	});
	expect(wildcardTicket.status).toBe(200);
	expect(wildcardTicket.headers.get("access-control-allow-origin")).toBe(
		WILDCARD_SUBDOMAIN,
	);
	await wildcardTicket.body?.cancel();
	for (const origin of [
		WILDCARD_APEX,
		WILDCARD_SIBLING,
		"http://tenant.wild.example.test", // scheme differs
		"https://tenant.wild.example.test:8443", // port differs
	]) {
		const denied = await fetch(endpoint, {
			method: "OPTIONS",
			headers: { Origin: origin, "Access-Control-Request-Method": "POST" },
		});
		expect(denied.status).toBe(403);
		await denied.body?.cancel();
	}

	// Upgrade: the origin is checked before the ticket, so a forbidden origin
	// is 403 even with a bad ticket, and an allowed one reaches the ticket check.
	expect(await upgradeStatus(port, FORBIDDEN_ORIGIN)).toBe(403);
	expect(await upgradeStatus(port, ALLOWED_ORIGIN)).toBe(401);
	expect(await upgradeStatus(port, "http://localhost:5173")).toBe(401);
	expect(await upgradeStatus(port, WILDCARD_SUBDOMAIN)).toBe(401);
	expect(await upgradeStatus(port, WILDCARD_APEX)).toBe(403);
}

// RFC 6455 §5.1: a server MUST close the connection on an unmasked client
// frame. Each case fetches its own single-use ticket.
async function checkUnmaskedFrameRejected(
	port: number,
	endpoint: string,
	frame: Buffer,
): Promise<void> {
	const issued = await fetch(endpoint, {
		method: "POST",
		headers: { "Content-Type": "application/json" },
		body: anonymousBody(),
	});
	expect(issued.status).toBe(200);
	const ticket = ((await issued.json()) as { ticket?: string })
		.ticket as string;

	const socket = connect(port, "127.0.0.1");
	let timer: ReturnType<typeof setTimeout> | undefined;
	try {
		await new Promise<void>((resolve, reject) => {
			socket.once("connect", resolve);
			socket.once("error", reject);
		});
		socket.write(
			[
				`GET /?ticket=${encodeURIComponent(ticket)} HTTP/1.1`,
				`Host: 127.0.0.1:${port}`,
				"Upgrade: websocket",
				"Connection: Upgrade",
				"Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==",
				"Sec-WebSocket-Version: 13",
				`Origin: ${ALLOWED_ORIGIN}`,
				"",
				"",
			].join("\r\n"),
		);
		const head = await new Promise<string>((resolve, reject) => {
			let data = "";
			timer = setTimeout(() => reject(new Error("upgrade timeout")), 5000);
			socket.on("data", (chunk: Buffer) => {
				data += chunk.toString("latin1");
				if (data.includes("\r\n\r\n")) {
					resolve(data);
				}
			});
			socket.once("error", reject);
		});
		expect(head.split("\r\n")[0]).toBe("HTTP/1.1 101 Switching Protocols");

		const closed = new Promise<void>((resolve) =>
			socket.once("close", resolve),
		);
		socket.write(frame);
		await Promise.race([
			closed,
			Bun.sleep(5000).then(() => {
				throw new Error("server kept unmasked-frame connection open");
			}),
		]);
	} finally {
		if (timer) clearTimeout(timer);
		socket.destroy();
	}
}

function anonymousBody(): string {
	const hex = crypto.randomUUID().replaceAll("-", "");
	return JSON.stringify({ anonymousSubject: `anon:${hex}` });
}

export async function run(port: number): Promise<void> {
	const endpoint = `http://127.0.0.1:${port}/auth/ticket`;

	// An oversized body is answered once the whole body is read, and repeats
	// must not exhaust or corrupt per-request state.
	for (let i = 0; i < 3; i++) {
		const res = await fetch(endpoint, {
			method: "POST",
			headers: { "Content-Type": "application/json" },
			body: "x".repeat(64 * 1024),
		});
		expect(res.status).toBe(413);
		expect(await res.json()).toMatchObject({ code: "MESSAGE_TOO_LARGE" });
	}

	// A body exactly at the cap is parsed normally (and rejected as malformed).
	const atCap = await fetch(endpoint, {
		method: "POST",
		headers: { "Content-Type": "application/json" },
		body: " ".repeat(MAX_TICKET_BODY_BYTES),
	});
	expect(atCap.status).toBe(400);
	await atCap.body?.cancel();

	// Normal ticket issuance still works afterwards.
	const ok = await fetch(endpoint, {
		method: "POST",
		headers: { "Content-Type": "application/json" },
		body: anonymousBody(),
	});
	expect(ok.status).toBe(200);
	// No Origin header (a non-browser client): no CORS grant is needed.
	expect(ok.headers.get("access-control-allow-origin")).toBeNull();
	const ticket = (await ok.json()) as { ticket?: string };
	expect(typeof ticket.ticket).toBe("string");

	await checkOrigins(port, endpoint);
	// FIN + binary, payload length 4, MASK bit clear (complete 6-byte frame).
	await checkUnmaskedFrameRejected(
		port,
		endpoint,
		Buffer.from([0x82, 0x04, 0x01, 0x02, 0x03, 0x04]),
	);
	// FIN + ping, empty payload, MASK bit clear (complete 2-byte frame).
	await checkUnmaskedFrameRejected(port, endpoint, Buffer.from([0x89, 0x00]));

	// The SDK sends no Origin, so it still connects.
	const client = createClient({ url: `ws://127.0.0.1:${port}` });
	try {
		await client.connect();
	} finally {
		client.disconnect();
	}
}
