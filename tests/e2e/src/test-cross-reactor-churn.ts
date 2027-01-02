import { createClient, type ZyncBaseClient } from "@zyncbase/client";
import { dropSockets, recordWebSockets } from "@zyncbase/testing";

import {
	createTestJwt,
	PRESENCE_E2E_JWT_SECRET,
	SANITIZER_RUN,
} from "./harness";

type Row = Record<string, unknown>;
type Observer = { ns: number; rows: () => readonly Row[] };
// "*" matches one colon-separated namespace segment, so use flat names.
const NAMESPACES = ["tsan-ns-a", "tsan-ns-b"];
const WRITERS_PER_NS = 4;
const BATCHES_PER_WRITER = 120;
const OBSERVERS_PER_NS = 6;
const CHURN_PER_NS = 12;
const DROP_ROUNDS = 10;
const DROP_INTERVAL_MS = 140;
const CONVERGENCE_TIMEOUT_MS = SANITIZER_RUN ? 60_000 : 20_000;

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

function isTransient(err: unknown): boolean {
	const e = err as { code?: string; category?: string };
	return (
		e.category === "network" ||
		e.code === "TIMEOUT" ||
		e.code === "SESSION_NOT_READY" ||
		e.code === "CONNECTION_FAILED"
	);
}

function canonical(rows: readonly Row[]): string {
	return JSON.stringify(
		rows
			.map((r) => ({
				id: r.id,
				title: r.title,
				status: r.status,
				seq: r.seq,
			}))
			.sort((a, b) => String(a.id).localeCompare(String(b.id))),
	);
}

function makeClient(
	port: number,
	subject: string,
	unexpectedErrors: unknown[],
): ZyncBaseClient {
	const client = createClient({
		url: `ws://127.0.0.1:${port}`,
		auth: { token: createTestJwt(PRESENCE_E2E_JWT_SECRET, subject) },
		presenceNamespace: "tsan-presence",
		reconnect: true,
		reconnectDelay: 60,
	});
	client.on("error", (err) => {
		if (!isTransient(err)) unexpectedErrors.push(err);
	});
	return client;
}

async function createObservers(
	port: number,
	clients: ZyncBaseClient[],
	unexpectedErrors: unknown[],
): Promise<Observer[]> {
	const observers: Observer[] = [];
	for (let ns = 0; ns < NAMESPACES.length; ns += 1) {
		for (let i = 0; i < OBSERVERS_PER_NS; i += 1) {
			const client = makeClient(port, `observer-${ns}-${i}`, unexpectedErrors);
			clients.push(client);
			await client.connect();
			await client.setStoreNamespace(NAMESPACES[ns]);
			let latest: readonly Row[] = [];
			// Passive observers never write: snapshots only carry committed
			// server rows, so no optimistic `pending` filtering is needed.
			const sub = client.store.subscribe(
				"items",
				{ where: { status: "open" } },
				(rows) => {
					latest = rows as readonly Row[];
				},
			);
			await sub.ready;
			observers.push({ ns, rows: () => latest });
		}
	}
	return observers;
}

async function runChurnTask(
	client: ZyncBaseClient,
	ns: number,
	index: number,
	active: { value: boolean },
	unexpectedErrors: unknown[],
): Promise<void> {
	let currentNs = index % 2;
	await client.setStoreNamespace(NAMESPACES[currentNs]);
	const sub = client.store.subscribe(
		"items",
		{ where: { status: "open" } },
		() => {},
	);
	await sub.ready;
	try {
		for (let round = 0; active.value && round < 8; round += 1) {
			currentNs = 1 - currentNs;
			await client.setStoreNamespace(NAMESPACES[currentNs]);
			await client.presence.set({
				name: `churn-${ns}-${index}`,
				status: round % 2 === 0 ? "active" : "idle",
			});
			await client.presence.setShared({
				slide: round,
				playing: round % 2 === 0,
			});
			await client.store.get(["items", `w-${ns}-${round % 20}-0`]);
		}
	} catch (err) {
		if (!isTransient(err)) unexpectedErrors.push(err);
	} finally {
		sub.unsubscribe();
	}
}

async function runWriterTask(
	client: ZyncBaseClient,
	ns: number,
	worker: number,
	unexpectedErrors: unknown[],
): Promise<void> {
	for (let batch = 0; batch < BATCHES_PER_WRITER; batch += 1) {
		const seq = batch + 1;
		const status = batch % 3 === 0 ? "closed" : "open";
		try {
			await client.store.batch(
				[
					{
						op: "set",
						path: ["items", `w-${ns}-${worker}-${batch % 20}`],
						value: { title: `w${worker}-${batch}`, status, seq },
					},
					{
						op: "set",
						path: ["items", `w-${ns}-${worker}-${(batch + 10) % 20}`],
						value: { title: `b${worker}-${batch}`, status, seq },
					},
				],
				{ optimistic: false },
			);
		} catch (err) {
			// dropSockets intentionally closes in-flight writers.
			if (!isTransient(err)) unexpectedErrors.push(err);
		}
	}
}

async function verifyConvergence(
	port: number,
	clients: ZyncBaseClient[],
	observers: Observer[],
): Promise<void> {
	for (let ns = 0; ns < NAMESPACES.length; ns += 1) {
		const sentinelId = `sentinel-${ns}`;
		const writer = clients.find((c) => c.status === "connected");
		if (!writer) throw new Error("No connected client for sentinel barrier");
		await writer.setStoreNamespace(NAMESPACES[ns]);
		await writer.store.set(
			["items", sentinelId],
			{ title: "sentinel", status: "open", seq: 999999 },
			{ optimistic: false },
		);
		const nsObservers = observers.filter((o) => o.ns === ns);
		await waitUntil(
			`observers in ${NAMESPACES[ns]} to see sentinel barrier`,
			() => nsObservers.every((o) => o.rows().some((r) => r.id === sentinelId)),
			CONVERGENCE_TIMEOUT_MS,
		);
		const ground = await writer.store.query("items", {
			where: { status: "open" },
			limit: 500,
		});
		const expected = canonical(ground as readonly Row[]);
		for (const observer of nsObservers) {
			if (canonical(observer.rows()) !== expected) {
				throw new Error(
					`Observer in ${NAMESPACES[ns]} diverged from SQLite ground truth`,
				);
			}
		}
	}
	const health = await fetch(`http://127.0.0.1:${port}/health`);
	if (!health.ok)
		throw new Error(`Server unhealthy after churn: ${health.status}`);
}

export async function run(port: number): Promise<void> {
	const recorder = recordWebSockets();
	const clients: ZyncBaseClient[] = [];
	const unexpectedErrors: unknown[] = [];
	const active = { value: true };
	let dropTimer: ReturnType<typeof setInterval> | undefined;
	let drops = 0;

	try {
		const observers = await createObservers(port, clients, unexpectedErrors);
		const churnTasks: Promise<void>[] = [];
		const writerTasks: Promise<void>[] = [];

		for (let ns = 0; ns < NAMESPACES.length; ns += 1) {
			for (let i = 0; i < CHURN_PER_NS; i += 1) {
				const client = makeClient(port, `churn-${ns}-${i}`, unexpectedErrors);
				clients.push(client);
				await client.connect();
				churnTasks.push(runChurnTask(client, ns, i, active, unexpectedErrors));
			}
			for (let w = 0; w < WRITERS_PER_NS; w += 1) {
				const client = makeClient(port, `writer-${ns}-${w}`, unexpectedErrors);
				clients.push(client);
				await client.connect();
				await client.setStoreNamespace(NAMESPACES[ns]);
				writerTasks.push(runWriterTask(client, ns, w, unexpectedErrors));
			}
		}

		dropTimer = setInterval(() => {
			drops += 1;
			dropSockets(recorder);
			if (drops >= DROP_ROUNDS && dropTimer) {
				clearInterval(dropTimer);
				dropTimer = undefined;
			}
		}, DROP_INTERVAL_MS);

		const [, churnResults] = await Promise.all([
			Promise.all(writerTasks),
			Promise.allSettled(churnTasks),
		]);
		active.value = false;
		if (dropTimer) {
			clearInterval(dropTimer);
			dropTimer = undefined;
		}
		for (const result of churnResults) {
			if (result.status === "rejected") throw result.reason;
		}
		if (unexpectedErrors.length > 0) {
			throw new Error(
				`Unexpected churn errors: ${String(unexpectedErrors[0])}`,
			);
		}

		await waitUntil(
			"all clients to reconnect",
			() => clients.every((c) => c.status === "connected"),
			CONVERGENCE_TIMEOUT_MS,
		);
		await verifyConvergence(port, clients, observers);
	} finally {
		if (dropTimer) clearInterval(dropTimer);
		for (const client of clients) client.disconnect();
		recorder.restore();
	}
}
