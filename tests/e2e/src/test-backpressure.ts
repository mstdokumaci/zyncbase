import net from "node:net";

import { createClient, type ZyncBaseClient } from "@zyncbase/client";
import { once } from "@zyncbase/testing";

import {
	createTestJwt,
	PRESENCE_E2E_JWT_SECRET,
	SANITIZER_RUN,
} from "./harness";

type Row = Record<string, unknown>;
const OPS_PER_BATCH = 20;
const DOC_COUNT = 40;
const PAYLOAD = "x".repeat(8_000);
const TARGET_PAYLOAD_BYTES = 96 * 1024 * 1024;

async function waitUntil(
	label: string,
	condition: () => Promise<boolean> | boolean,
	timeoutMs: number,
): Promise<void> {
	const deadline = Date.now() + timeoutMs;
	while (Date.now() < deadline) {
		if (await condition()) return;
		await new Promise((resolve) => setTimeout(resolve, 25));
	}
	throw new Error(`Timed out waiting for ${label}`);
}

type Proxy = {
	port: number;
	pauseDownstream: () => void;
	resumeAndDrain: () => void;
	isClosed: () => boolean;
	closed: Promise<void>;
	close: () => void;
};

async function startProxy(serverPort: number): Promise<Proxy> {
	const sockets = new Set<net.Socket>();
	let paused = false;
	let closed = false;
	let resolveClosed = () => {};
	const closedPromise = new Promise<void>((resolve) => {
		resolveClosed = resolve;
	});
	let upstreamPrimary: net.Socket | undefined;
	let clientPrimary: net.Socket | undefined;

	const server = net.createServer((clientSock) => {
		sockets.add(clientSock);
		if (!clientPrimary) clientPrimary = clientSock;
		clientSock.on("error", () => {});
		clientSock.on("close", () => sockets.delete(clientSock));

		const upstream = net.connect(serverPort, "127.0.0.1");
		sockets.add(upstream);
		upstream.on("error", () => {});
		upstream.on("close", () => {
			sockets.delete(upstream);
			if (upstream === upstreamPrimary) {
				closed = true;
				resolveClosed();
			}
		});
		if (!upstreamPrimary) upstreamPrimary = upstream;

		clientSock.pipe(upstream, { end: false });
		if (!paused) upstream.pipe(clientSock, { end: false });
	});

	await new Promise<void>((resolve, reject) => {
		server.once("error", reject);
		server.listen(0, "127.0.0.1", resolve);
	});
	const address = server.address();
	if (!address || typeof address === "string") throw new Error("No proxy port");

	return {
		port: address.port,
		pauseDownstream: () => {
			paused = true;
			if (upstreamPrimary) {
				upstreamPrimary.unpipe();
				upstreamPrimary.pause();
			}
		},
		resumeAndDrain: () => {
			if (upstreamPrimary && !upstreamPrimary.destroyed) {
				// Forward the server's ServerDisconnect / WS close frame so the
				// client SDK can surface the exact BACKPRESSURE_LIMIT code.
				upstreamPrimary.on("data", (chunk) => {
					if (clientPrimary && !clientPrimary.destroyed) {
						clientPrimary.write(chunk);
					}
				});
				upstreamPrimary.resume();
			}
		},
		isClosed: () => closed,
		closed: closedPromise,
		close: () => {
			for (const socket of sockets) socket.destroy();
			server.close();
		},
	};
}

function makeClient(port: number, subject: string): ZyncBaseClient {
	return createClient({
		url: `ws://127.0.0.1:${port}`,
		auth: { token: createTestJwt(PRESENCE_E2E_JWT_SECRET, subject) },
		reconnect: false,
	});
}

function canonical(rows: readonly Row[]): string {
	return JSON.stringify(
		rows
			.map((r) => ({ id: r.id, seq: r.seq, status: r.status }))
			.sort((a, b) => String(a.id).localeCompare(String(b.id))),
	);
}

export async function run(port: number): Promise<void> {
	const proxy = await startProxy(port);
	const clients: ZyncBaseClient[] = [];
	let peerDisconnects = 0;
	let sentPayloadBytes = 0;
	let seq = 0;

	try {
		// Slow subscriber: normal SDK client over a TCP proxy whose server-facing
		// socket we pause, triggering real kernel + uWS backpressure.
		const slowClient = makeClient(proxy.port, "backpressure-slow");
		clients.push(slowClient);
		await slowClient.connect();
		const slowSub = slowClient.store.subscribe("items", {}, () => {});
		await slowSub.ready;
		const slowDisconnected = once(slowClient, "disconnected", {
			timeoutMs: SANITIZER_RUN ? 60_000 : 20_000,
		});

		const peers: { client: ZyncBaseClient; rows: () => readonly Row[] }[] = [];
		for (let i = 0; i < 4; i += 1) {
			const client = makeClient(port, `backpressure-peer-${i}`);
			clients.push(client);
			client.on("disconnected", () => {
				peerDisconnects += 1;
			});
			await client.connect();
			let latest: readonly Row[] = [];
			const sub = client.store.subscribe("items", {}, (rows) => {
				latest = rows as readonly Row[];
			});
			await sub.ready;
			peers.push({ client, rows: () => latest });
		}

		const writers: ZyncBaseClient[] = [];
		for (let i = 0; i < 4; i += 1) {
			const client = makeClient(port, `backpressure-writer-${i}`);
			clients.push(client);
			writers.push(client);
			await client.connect();
		}

		// Stop forwarding upstream -> slow client so TCP fills, uWS buffers up to
		// maxBackpressure, and the server's send path drops the slow subscriber.
		proxy.pauseDownstream();

		const deadline = Date.now() + (SANITIZER_RUN ? 60_000 : 30_000);
		const writerTasks = writers.map(async (client, workerIdx) => {
			while (
				!proxy.isClosed() &&
				sentPayloadBytes < TARGET_PAYLOAD_BYTES &&
				Date.now() < deadline
			) {
				const ops = Array.from({ length: OPS_PER_BATCH }, (_, i) => {
					seq += 1;
					const value = seq;
					return {
						op: "set" as const,
						path: [
							"items",
							`p-${(workerIdx * OPS_PER_BATCH + i + value) % DOC_COUNT}`,
						],
						value: { payload: PAYLOAD, status: "open", seq: value },
					};
				});
				await client.store.batch(ops, { optimistic: false });
				sentPayloadBytes += ops.length * PAYLOAD.length;
			}
		});
		await Promise.all(writerTasks);

		proxy.resumeAndDrain();
		let closeTimer: ReturnType<typeof setTimeout> | undefined;
		const closedOutcome = await Promise.race([
			proxy.closed.then(() => "closed" as const),
			new Promise<"timeout">((resolve) => {
				closeTimer = setTimeout(() => resolve("timeout"), 20_000);
			}),
		]).finally(() => {
			if (closeTimer) clearTimeout(closeTimer);
		});
		if (closedOutcome !== "closed" || !proxy.isClosed()) {
			throw new Error(
				`Slow consumer was not closed by backpressure after ${Math.round(sentPayloadBytes / (1024 * 1024))} MiB`,
			);
		}
		const [detail] = await slowDisconnected;
		const disconnectCode = (detail as { code?: string }).code;
		if (disconnectCode !== "BACKPRESSURE_LIMIT") {
			throw new Error(
				`Expected BACKPRESSURE_LIMIT disconnect code, got ${String(disconnectCode)}`,
			);
		}

		if (peerDisconnects !== 0) {
			throw new Error(
				`Server closed ${peerDisconnects} healthy peer subscribers`,
			);
		}
		const health = await fetch(`http://127.0.0.1:${port}/health`);
		if (!health.ok)
			throw new Error(
				`Server unhealthy after backpressure close: ${health.status}`,
			);

		// Barrier: one final sentinel doc proves peers caught up to committed state.
		await writers[0].store.set(
			["items", "sentinel"],
			{ payload: "end", status: "open", seq: 999_999 },
			{ optimistic: false },
		);
		await waitUntil(
			"every peer to see the sentinel barrier",
			() => peers.every((p) => p.rows().some((r) => r.id === "sentinel")),
			SANITIZER_RUN ? 60_000 : 20_000,
		);
		const ground = await writers[0].store.query("items", { limit: 500 });
		const expected = canonical(ground as readonly Row[]);
		for (const peer of peers) {
			const actual = canonical(peer.rows());
			if (actual !== expected) {
				throw new Error(
					"Healthy peer diverged from SQLite ground truth after backpressure close",
				);
			}
		}
	} finally {
		for (const client of clients) client.disconnect();
		proxy.close();
	}
}
