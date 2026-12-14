import * as fs from "node:fs";

import { createClient, type ZyncBaseClient } from "@zyncbase/client";

import { createTestJwt, type E2ETestContext, SERVER_BIN } from "./harness";

// Regression: a connection over security.maxConnections used to deadlock the
// whole server (the rejection path ended the socket while holding the
// connection-manager mutex, and µWS fires the close handler synchronously
// from end(), re-locking the same mutex). The over-limit attempt must be
// rejected promptly and existing clients must keep working.
const JWT_SECRET = "e2e-connection-limit-secret-32bytes";
const LIMIT = 2;
const READY_MARKER = "Server started successfully";
// Generous vs. the 90 s bun test timeout: on EDR-loaded machines a ticket
// fetch + session resolution after a load test can take seconds.
const SETTLE_MS = 10_000;

type Outcome<T> =
	| { kind: "ok"; value: T }
	| { kind: "err"; error: unknown }
	| { kind: "timeout" };

async function settle<T>(
	promise: Promise<T>,
	ms = SETTLE_MS,
): Promise<Outcome<T>> {
	return Promise.race([
		promise.then(
			(value): Outcome<T> => ({ kind: "ok", value }),
			(error): Outcome<T> => ({ kind: "err", error }),
		),
		Bun.sleep(ms).then((): Outcome<T> => ({ kind: "timeout" })),
	]);
}

function assert(condition: unknown, message: string): asserts condition {
	if (!condition) throw new Error(message);
}

function describe<T>(outcome: Outcome<T>): string {
	if (outcome.kind === "err") return `err (${String(outcome.error)})`;
	return outcome.kind;
}

export async function run(ctx: E2ETestContext): Promise<void> {
	const dataDir = ctx.dataPath("connection-limit");
	fs.mkdirSync(dataDir, { recursive: true });
	const configPath = ctx.artifactPath("connection-limit-config.json");
	fs.writeFileSync(
		configPath,
		JSON.stringify({
			server: { port: ctx.port },
			dataDir,
			schema: ctx.schemaPath("schema-sync.json"),
			authentication: {
				jwt: { secret: JWT_SECRET, algorithm: "HS256" },
				ticket: { secret: "e2e-connection-limit-ticket-secret" },
			},
			security: { maxConnections: LIMIT },
		}),
	);

	// Own spawn (like test-shutdown): the shared harness stop path is
	// SIGTERM + await-exit, which hangs forever on a wedged server.
	const proc = Bun.spawn([SERVER_BIN, "--config", configPath], {
		cwd: process.cwd(),
		stdio: ["ignore", "ignore", "pipe"],
	});
	let log = "";
	const drained = (async () => {
		const reader = proc.stderr.getReader();
		const decoder = new TextDecoder();
		for (;;) {
			const { value, done } = await reader.read();
			if (done) return;
			log += decoder.decode(value, { stream: true });
		}
	})();

	const clients: ZyncBaseClient[] = [];
	const client = (sub: string): ZyncBaseClient => {
		const c = createClient({
			url: `ws://127.0.0.1:${ctx.port}`,
			auth: { token: createTestJwt(JWT_SECRET, sub) },
			storeNamespace: "public",
			reconnect: false,
			liveness: { enabled: false },
		} as never);
		clients.push(c);
		return c;
	};

	try {
		const deadline = Date.now() + 15_000;
		while (!log.includes(READY_MARKER)) {
			assert(
				Date.now() < deadline &&
					proc.exitCode === null &&
					proc.signalCode === null,
				`server did not start\n${log}`,
			);
			await Bun.sleep(25);
		}

		const held = [client("limit-a"), client("limit-b")];
		for (const c of held) {
			const connected = await settle(c.connect());
			assert(
				connected.kind === "ok",
				`connect under limit failed: ${describe(connected)}\n${log}`,
			);
		}
		const writeBefore = await settle(
			held[0].store.set("tasks.t1", { title: "before" }),
		);
		assert(
			writeBefore.kind === "ok",
			`write under limit failed: ${describe(writeBefore)}\n${log}`,
		);

		const over = await settle(client("limit-over").connect());
		const overCode =
			over.kind === "err"
				? (over.error as { code?: unknown } | null)?.code
				: undefined;
		assert(
			over.kind === "err" && overCode === "MAX_CONNECTIONS",
			`over-limit connect must be rejected promptly with MAX_CONNECTIONS, got ${describe(over)} code=${String(overCode)}\n${log}`,
		);

		const writeAfter = await settle(
			held[0].store.set("tasks.t2", { title: "after" }),
		);
		assert(
			writeAfter.kind === "ok",
			`existing client write failed after over-limit rejection: ${describe(writeAfter)}\n${log}`,
		);

		const health = await settle(
			fetch(`http://127.0.0.1:${ctx.port}/health`).then((r) => r.status),
		);
		assert(
			health.kind === "ok" && health.value === 200,
			`health check failed after rejection: ${describe(health)}\n${log}`,
		);

		proc.kill("SIGTERM");
		const exited = await settle(
			proc.exited.then(() => proc.exitCode),
			10_000,
		);
		assert(
			exited.kind === "ok" && exited.value === 0,
			`SIGTERM did not shut down cleanly: ${describe(exited)} exit=${proc.exitCode}\n${log}`,
		);
	} finally {
		for (const c of clients) {
			try {
				c.disconnect();
			} catch {
				// Best-effort cleanup; the assertions above already failed if relevant.
			}
		}
		if (proc.exitCode === null && proc.signalCode === null)
			proc.kill("SIGKILL");
		await settle(
			proc.exited.then(() => 0),
			10_000,
		);
		await drained.catch(() => {});
	}
}
