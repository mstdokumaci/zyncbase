import { createClient, type ZyncBaseClient } from "@zyncbase/client";

import {
	createTestJwt,
	type E2ETestContext,
	PRESENCE_E2E_JWT_SECRET,
	SANITIZER_RUN,
	SERVER_BIN,
	writeServerConfig,
} from "./harness";

type Row = Record<string, unknown>;
const WRITERS = 6;
const DOCS_PER_WRITER = 4;
const OBSERVERS = 8;
const READY_MARKER = "Server started successfully";
const GRACEFUL_MARKER = "Graceful shutdown complete";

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

type Spawned = {
	proc: Bun.Subprocess;
	exited: Promise<void>;
	log: () => string;
};

async function startServer(configPath: string, port: number): Promise<Spawned> {
	const proc = Bun.spawn([SERVER_BIN, "--config", configPath], {
		cwd: process.cwd(),
		stdio: ["ignore", "ignore", "pipe"],
	});
	let log = "";
	let readyResolve = () => {};
	const ready = new Promise<void>((resolve) => {
		readyResolve = resolve;
	});
	const exited = proc.exited.then(() => {});
	const reader = proc.stderr.getReader();
	const decoder = new TextDecoder();
	const drained = (async () => {
		for (;;) {
			const { value, done } = await reader.read();
			if (done) return;
			log += decoder.decode(value, { stream: true });
			if (log.includes(READY_MARKER)) readyResolve();
		}
	})();

	const readyTimeout = SANITIZER_RUN ? 60_000 : 15_000;
	let readyTimer: ReturnType<typeof setTimeout> | undefined;
	const outcome = await Promise.race([
		Promise.race([ready, exited.then(() => "exited" as const)]).then(
			() => "ready" as const,
		),
		new Promise<"timeout" | "ready">((resolve) => {
			readyTimer = setTimeout(() => resolve("timeout"), readyTimeout);
		}),
	]).finally(() => {
		if (readyTimer) clearTimeout(readyTimer);
	});
	if (
		outcome === "timeout" ||
		proc.exitCode !== null ||
		proc.signalCode !== null
	) {
		proc.kill("SIGKILL");
		await exited;
		await drained;
		throw new Error(
			`Server failed to start on port ${port}\n${log.slice(-3000)}`,
		);
	}
	return { proc, exited, log: () => log };
}

async function stopServer(spawned: Spawned): Promise<void> {
	if (spawned.log().includes("ThreadSanitizer")) {
		throw new Error(
			`ThreadSanitizer report during shutdown:\n${spawned.log()}`,
		);
	}
	if (spawned.proc.exitCode === null && spawned.proc.signalCode === null) {
		spawned.proc.kill("SIGTERM");
	}
	const timeout = SANITIZER_RUN ? 30_000 : 10_000;
	let stopTimer: ReturnType<typeof setTimeout> | undefined;
	const result = await Promise.race([
		spawned.exited.then(() => "exited" as const),
		new Promise<"timeout">((resolve) => {
			stopTimer = setTimeout(() => resolve("timeout"), timeout);
		}),
	]).finally(() => {
		if (stopTimer) clearTimeout(stopTimer);
	});
	if (result === "timeout") {
		spawned.proc.kill("SIGKILL");
		await spawned.exited;
	}
}

function makeClient(
	port: number,
	subject: string,
	presenceNamespace?: string,
): ZyncBaseClient {
	return createClient({
		url: `ws://127.0.0.1:${port}`,
		auth: { token: createTestJwt(PRESENCE_E2E_JWT_SECRET, subject) },
		...(presenceNamespace ? { presenceNamespace } : {}),
		reconnect: false,
	});
}

type LoadState = {
	loading: boolean;
	ledger: Map<string, number>;
	resolvedCount: number;
};

async function startLoad(
	port: number,
	clients: ZyncBaseClient[],
	state: LoadState,
): Promise<Promise<void>[]> {
	const loops: Promise<void>[] = [];
	for (let w = 0; w < WRITERS; w += 1) {
		const client = makeClient(port, `shutdown-w-${w}`);
		clients.push(client);
		await client.connect();
		const docs = Array.from(
			{ length: DOCS_PER_WRITER },
			(_, d) => `shutdown-${w}-${d}`,
		);
		const seqs = new Map<string, number>();
		loops.push(
			(async () => {
				let idx = 0;
				while (state.loading && client.status === "connected") {
					const doc = docs[idx % docs.length];
					idx += 1;
					const next = (seqs.get(doc) ?? 0) + 1;
					seqs.set(doc, next);
					await client.store
						.set(
							["items", doc],
							{ seq: next, status: "open" },
							{ optimistic: false },
						)
						.then(() => {
							const prev = state.ledger.get(doc) ?? 0;
							if (next > prev) state.ledger.set(doc, next);
							state.resolvedCount += 1;
						})
						.catch(() => {});
				}
			})(),
		);
	}

	for (let i = 0; i < OBSERVERS; i += 1) {
		const client = makeClient(port, `shutdown-sub-${i}`);
		clients.push(client);
		await client.connect();
		const sub = client.store.subscribe("items", {}, () => {});
		await sub.ready;
	}

	const presenceClients: ZyncBaseClient[] = [];
	for (let i = 0; i < 2; i += 1) {
		const client = makeClient(port, `shutdown-pres-${i}`, "shutdown-room");
		clients.push(client);
		presenceClients.push(client);
		await client.connect();
	}
	loops.push(
		(async () => {
			let slide = 0;
			while (state.loading) {
				slide += 1;
				await Promise.all(
					presenceClients.map((c) =>
						c.presence.setShared({ slide, playing: slide % 2 === 0 }),
					),
				).catch(() => {});
				await new Promise((resolve) => setTimeout(resolve, 15));
			}
		})(),
	);
	return loops;
}

function assertGracefulExit(proc: Spawned): void {
	const log = proc.log();
	if (proc.proc.exitCode !== 0 || proc.proc.signalCode !== null) {
		throw new Error(
			`Expected graceful SIGTERM exit 0, got exit=${proc.proc.exitCode} signal=${proc.proc.signalCode}\n${log.slice(-4000)}`,
		);
	}
	if (!log.includes(GRACEFUL_MARKER)) {
		throw new Error(`Graceful shutdown marker missing\n${log.slice(-4000)}`);
	}
	if (log.includes("ThreadSanitizer")) {
		throw new Error(`ThreadSanitizer report during shutdown:\n${log}`);
	}
}

async function verifyLedger(
	port: number,
	clients: ZyncBaseClient[],
	ledger: Map<string, number>,
): Promise<void> {
	const verifier = makeClient(port, "shutdown-verify");
	clients.push(verifier);
	await verifier.connect();
	for (const [doc, maxSeq] of ledger) {
		const row = (await verifier.store.get(["items", doc])) as Row | null;
		// A disconnect can hide the outcome of a write that still committed
		// during the shutdown drain, so the persisted seq may be newer.
		if (!row || typeof row.seq !== "number" || row.seq < maxSeq) {
			throw new Error(
				`Resolved write ${doc} seq=${maxSeq} lost after graceful shutdown: ${JSON.stringify(row)}`,
			);
		}
	}
	const health = await fetch(`http://127.0.0.1:${port}/health`);
	if (!health.ok)
		throw new Error(`Server unhealthy after restart: ${health.status}`);
}

export async function run(ctx: E2ETestContext): Promise<void> {
	const configPath = writeServerConfig(ctx, {
		schemaPath: ctx.schemaPath("schema-tsan.json"),
		dataDir: ctx.dataPath("shutdown-load"),
		configName: "zyncbase-config-shutdown-load.json",
		authPath: ctx.schemaPath("auth-allow-all.json"),
		jwtSecret: PRESENCE_E2E_JWT_SECRET,
	});

	const clients: ZyncBaseClient[] = [];
	const state: LoadState = {
		loading: true,
		ledger: new Map(),
		resolvedCount: 0,
	};
	let proc: Spawned | undefined;

	try {
		proc = await startServer(configPath, ctx.port);
		const loops = await startLoad(ctx.port, clients, state);
		await waitUntil(
			"confirmed writes under active load",
			() => state.ledger.size >= 12 && state.resolvedCount >= 60,
			SANITIZER_RUN ? 40_000 : 15_000,
		);
		await new Promise((resolve) => setTimeout(resolve, 150));

		// SIGTERM while writers, readers and presence are still active.
		proc.proc.kill("SIGTERM");
		await proc.exited;
		state.loading = false;
		for (const client of clients) client.disconnect();
		await Promise.allSettled(loops);
		await new Promise((resolve) => setTimeout(resolve, 0));
		assertGracefulExit(proc);

		// Restart on the same dataDir: every resolved write must have survived.
		proc = await startServer(configPath, ctx.port);
		await verifyLedger(ctx.port, clients, state.ledger);
	} finally {
		state.loading = false;
		for (const client of clients) client.disconnect();
		if (proc) await stopServer(proc);
	}
}
