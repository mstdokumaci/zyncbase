import * as fs from "node:fs";
import { connect } from "node:net";
import { createClient, type ZyncBaseClient } from "@zyncbase/client";
import { createTestJwt, type E2ETestContext, SERVER_BIN } from "./harness";

const JWT_SECRET = "e2e-log-resilience-secret-32bytes";
const TICKET_SECRET = "e2e-log-resilience-ticket-secret-32bytes";
const ALLOWED_ORIGIN = "https://app.example.test";
const EVIL_ORIGIN = "https://evil.example.test";
const STATS_TOKEN = "e2e-log-stats-token";
const SCHEMA_FILE = "schema-sync.json";

type Outcome<T> =
	| { kind: "ok"; value: T }
	| { kind: "err"; error: unknown }
	| { kind: "timeout" };

function assert(condition: unknown, message: string): asserts condition {
	if (!condition) throw new Error(message);
}

function describeOutcome<T>(outcome: Outcome<T>): string {
	if (outcome.kind === "ok") return "ok";
	if (outcome.kind === "timeout") return "timeout";
	return `err (${String(outcome.error)})`;
}

function settle<T>(promise: Promise<T>, ms = 5_000): Promise<Outcome<T>> {
	return new Promise((resolve) => {
		const timer = setTimeout(() => resolve({ kind: "timeout" }), ms);
		promise.then(
			(value) => {
				clearTimeout(timer);
				resolve({ kind: "ok", value });
			},
			(error: unknown) => {
				clearTimeout(timer);
				resolve({ kind: "err", error });
			},
		);
	});
}

function makeSdkClient(port: number, sub: string): ZyncBaseClient {
	return createClient({
		url: `ws://127.0.0.1:${port}`,
		auth: { token: createTestJwt(JWT_SECRET, sub) },
		storeNamespace: "public",
		reconnect: false,
		liveness: { enabled: false },
	} as never);
}

function writeConfig(
	ctx: E2ETestContext,
	name: string,
	extra: Record<string, unknown>,
): string {
	const dataDir = ctx.dataPath(name);
	fs.mkdirSync(dataDir, { recursive: true });
	const configPath = ctx.artifactPath(`${name}-config.json`);
	fs.writeFileSync(
		configPath,
		JSON.stringify(
			{
				server: { port: ctx.port },
				dataDir,
				schema: ctx.schemaPath(SCHEMA_FILE),
				authentication: {
					jwt: { secret: JWT_SECRET, algorithm: "HS256" },
					ticket: { secret: TICKET_SECRET },
				},
				...extra,
			},
			null,
			2,
		),
	);
	return configPath;
}

function rawUpgrade(
	port: number,
	path: string,
	origin?: string,
): Promise<number> {
	return new Promise((resolve, reject) => {
		const socket = connect(port, "127.0.0.1", () => {
			const lines = [
				`GET ${path} HTTP/1.1`,
				`Host: 127.0.0.1:${port}`,
				"Connection: Upgrade",
				"Upgrade: websocket",
				"Sec-WebSocket-Version: 13",
				"Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==",
			];
			if (origin) lines.push(`Origin: ${origin}`);
			lines.push("", "");
			socket.write(lines.join("\r\n"));
		});
		const timer = setTimeout(() => {
			socket.destroy();
			reject(new Error(`upgrade timed out: ${path}`));
		}, 5_000);
		let buf = "";
		let gotStatus = false;
		socket.on("data", (chunk) => {
			buf += chunk.toString();
			const idx = buf.indexOf("\r\n");
			if (idx === -1) return;
			gotStatus = true;
			clearTimeout(timer);
			resolve(Number(buf.slice(0, idx).split(" ")[1]));
			socket.destroy();
		});
		socket.once("error", (err) => {
			clearTimeout(timer);
			reject(err);
		});
		socket.once("close", () => {
			clearTimeout(timer);
			if (!gotStatus) {
				reject(new Error(`upgrade closed before status: ${path}`));
			}
		});
	});
}

async function mintTicket(port: number, sub: string): Promise<string> {
	const res = await fetch(`http://127.0.0.1:${port}/auth/ticket`, {
		method: "POST",
		headers: {
			Authorization: `Bearer ${createTestJwt(JWT_SECRET, sub)}`,
			Origin: ALLOWED_ORIGIN,
		},
		body: "{}",
	});
	if (res.status !== 200) {
		throw new Error(`ticket mint failed: ${res.status} ${await res.text()}`);
	}
	const body = (await res.json()) as { ticket?: unknown };
	assert(
		typeof body.ticket === "string",
		"ticket response missing ticket string",
	);
	return body.ticket;
}

async function openRawWebSocket(
	port: number,
	ticket: string,
): Promise<{ ws: WebSocket; frameCount: () => number }> {
	const url = `ws://127.0.0.1:${port}/?ticket=${encodeURIComponent(ticket)}`;
	const ws = new WebSocket(url);
	ws.binaryType = "arraybuffer";
	let frames = 0;
	ws.addEventListener("message", () => {
		frames += 1;
	});
	return new Promise((resolve, reject) => {
		const timer = setTimeout(() => {
			ws.close();
			reject(new Error("raw WebSocket open timed out"));
		}, 10_000);
		ws.addEventListener(
			"open",
			() => {
				clearTimeout(timer);
				const waitForSchemaSync = async () => {
					const deadline = Date.now() + 10_000;
					while (frames === 0 && Date.now() < deadline) {
						await Bun.sleep(20);
					}
					if (frames === 0) {
						reject(new Error("SchemaSync frame not received"));
						return;
					}
					resolve({ ws, frameCount: () => frames });
				};
				void waitForSchemaSync();
			},
			{ once: true },
		);
		ws.addEventListener(
			"error",
			() => {
				clearTimeout(timer);
				reject(new Error("raw WebSocket failed to open"));
			},
			{ once: true },
		);
	});
}

function closeWsBestEffort(ws: WebSocket): void {
	try {
		ws.close();
	} catch {
		// Best-effort cleanup.
	}
}

async function fetchStatus(url: string, token?: string): Promise<number> {
	const headers: Record<string, string> = {};
	if (token) headers.Authorization = `Bearer ${token}`;
	const res = await fetch(url, { headers });
	return res.status;
}

// biome-ignore lint/complexity/noExcessiveCognitiveComplexity: linear E2E scenario with per-step assertions
export async function runLogHygiene(ctx: E2ETestContext): Promise<void> {
	const configPath = writeConfig(ctx, "log-hygiene", {
		security: {
			allowedOrigins: [ALLOWED_ORIGIN],
			statsToken: STATS_TOKEN,
		},
		logging: { level: "info", format: "json" },
	});
	const port = ctx.port;
	const proc = Bun.spawn([SERVER_BIN, "--config", configPath], {
		cwd: process.cwd(),
		stdio: ["ignore", "ignore", "pipe"],
	});
	let log = "";
	const reader = proc.stderr.getReader();
	const decoder = new TextDecoder();
	const drained = (async () => {
		for (;;) {
			const { value, done } = await reader.read();
			if (done) return;
			log += decoder.decode(value, { stream: true });
		}
	})();

	const sdkClients: ZyncBaseClient[] = [];
	const rawSockets: WebSocket[] = [];
	try {
		const deadline = Date.now() + 15_000;
		while (!log.includes("Server started successfully")) {
			assert(
				Date.now() < deadline &&
					proc.exitCode === null &&
					proc.signalCode === null,
				`server did not start\n${log}`,
			);
			await Bun.sleep(25);
		}
		assert(
			(await fetchStatus(`http://127.0.0.1:${port}/health`)) === 200,
			"health check failed at startup",
		);
		const startIdx = log.length;

		// Pre-auth WebSocket upgrade rejects (origin, missing ticket, bad ticket).
		for (let i = 0; i < 50; i++) {
			assert(
				(await rawUpgrade(
					port,
					"/?ticket=zyc_tk_invalid.ticket",
					EVIL_ORIGIN,
				)) === 403,
				"origin reject status mismatch",
			);
			assert(
				(await rawUpgrade(port, "/", ALLOWED_ORIGIN)) === 401,
				"missing ticket status mismatch",
			);
			assert(
				(await rawUpgrade(port, "/?ticket=bogus.ticket", ALLOWED_ORIGIN)) ===
					401,
				"invalid ticket status mismatch",
			);
		}

		// Pre-auth POST /auth/ticket InvalidMessage rejects.
		for (let i = 0; i < 50; i++) {
			const res = await fetch(`http://127.0.0.1:${port}/auth/ticket`, {
				method: "POST",
				headers: {
					Authorization: "not-bearer",
					Origin: ALLOWED_ORIGIN,
				},
				body: "{}",
			});
			assert(res.status === 400, `bad auth header ticket status ${res.status}`);
			await res.text();
		}

		// Sub-rate-limit malformed envelopes: replies still flow, connection stays open.
		{
			const ticket = await mintTicket(port, "malformed-sub");
			const raw = await openRawWebSocket(port, ticket);
			rawSockets.push(raw.ws);
			const before = raw.frameCount();
			for (let i = 0; i < 50; i++) {
				raw.ws.send(Uint8Array.of(0x91, 0x01));
				if (i % 10 === 9) await Bun.sleep(5);
			}
			await Bun.sleep(300);
			assert(
				raw.ws.readyState === WebSocket.OPEN,
				"malformed sub-limit connection was closed",
			);
			assert(
				raw.frameCount() > before,
				"malformed sub-limit envelopes produced no wire error replies",
			);
			closeWsBestEffort(raw.ws);
		}

		// Rate-limit burst: metric still increments while warn is gone.
		{
			const ticket = await mintTicket(port, "rate-limit-sub");
			const raw = await openRawWebSocket(port, ticket);
			rawSockets.push(raw.ws);
			for (let i = 0; i < 500; i++) {
				raw.ws.send(Uint8Array.of(0x92, 0x63, 0x01));
			}
			await Bun.sleep(300);
			closeWsBestEffort(raw.ws);
			const metricsText = await (
				await fetch(`http://127.0.0.1:${port}/metrics`, {
					headers: { Authorization: `Bearer ${STATS_TOKEN}` },
				})
			).text();
			const match = /zyncbase_rate_limit_rejections_total\s+(\d+)/.exec(
				metricsText,
			);
			assert(match !== null, "rate limit metric not found in /metrics");
			assert(
				Number(match[1]) > 0,
				"rate limit rejections metric did not increase",
			);
		}

		// Non-binary text frame closes with 1003 and zero error reply frames.
		{
			const ticket = await mintTicket(port, "text-frame-sub");
			const raw = await openRawWebSocket(port, ticket);
			rawSockets.push(raw.ws);
			const closePromise = new Promise<CloseEvent>((resolve) => {
				raw.ws.addEventListener("close", (ev) => resolve(ev), { once: true });
			});
			const before = raw.frameCount();
			raw.ws.send("plain text frame");
			const closeEvent = await settle(closePromise, 5_000);
			assert(
				closeEvent.kind === "ok",
				`text frame did not close promptly: ${describeOutcome(closeEvent)}`,
			);
			assert(
				closeEvent.value.code === 1003,
				`expected close code 1003, got ${closeEvent.value.code}`,
			);
			assert(
				raw.frameCount() === before,
				"server sent an in-band frame in reply to text frame",
			);
			assert(
				(await fetchStatus(`http://127.0.0.1:${port}/health`)) === 200,
				"server unhealthy after text-frame close",
			);
		}

		// Positive baseline: ordinary connect emits an info log -> proves stderr
		// capture works and level=info is active (not error-only or broken logging).
		{
			const c = makeSdkClient(port, "baseline-sub");
			sdkClients.push(c);
			const connected = await settle(c.connect(), 10_000);
			assert(
				connected.kind === "ok",
				`baseline connect failed: ${describeOutcome(connected)}`,
			);
			c.disconnect();
		}
		await Bun.sleep(300);

		const attackLog = log.slice(startIdx);
		assert(
			attackLog.includes("Client connected"),
			`baseline Client connected info log missing -> log assertion invalid\n${attackLog}`,
		);
		const forbidden = [
			"Rate limit exceeded",
			"Failed to extract envelope",
			"Rejected non-binary",
			"Rejecting connection: origin not allowed",
			"Rejecting connection: missing ticket",
			"Ticket verification failed:",
			"Error handling ticket POST",
		];
		for (const needle of forbidden) {
			assert(
				!attackLog.includes(needle),
				`unexpected log line found: ${needle}\n${attackLog}`,
			);
		}

		// Graceful SIGTERM with normally drained stderr exits 0.
		proc.kill("SIGTERM");
		const exited = await settle(
			proc.exited.then(() => proc.exitCode),
			10_000,
		);
		assert(
			exited.kind === "ok" && exited.value === 0,
			`SIGTERM exit failed: ${describeOutcome(exited)} exit=${proc.exitCode}`,
		);
	} finally {
		for (const ws of rawSockets) closeWsBestEffort(ws);
		for (const c of sdkClients) {
			try {
				c.disconnect();
			} catch {
				// Best-effort cleanup.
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

export async function runStderrBackpressure(
	ctx: E2ETestContext,
): Promise<void> {
	for (const format of ["json", "text"] as const) {
		await runPipeBlockScenario(ctx, format);
	}
}

// biome-ignore lint/complexity/noExcessiveCognitiveComplexity: linear E2E scenario with per-step assertions
async function runPipeBlockScenario(
	ctx: E2ETestContext,
	format: "json" | "text",
): Promise<void> {
	const configPath = writeConfig(ctx, `pipe-block-${format}`, {
		logging: { level: "info", format },
	});
	const port = ctx.port;
	const proc = Bun.spawn([SERVER_BIN, "--config", configPath], {
		cwd: process.cwd(),
		stdio: ["ignore", "ignore", "pipe"],
	});
	const reader = proc.stderr.getReader();
	const decoder = new TextDecoder();

	const sentinels: ZyncBaseClient[] = [];
	let stop = false;
	const churnPromises: Promise<void>[] = [];

	try {
		// Drain stderr until startup markers prove info logs reach stderr.
		let startupLog = "";
		const readyDeadline = Date.now() + 20_000;
		while (
			!(
				startupLog.includes("Server started successfully") &&
				startupLog.includes("Listening on")
			)
		) {
			assert(
				Date.now() < readyDeadline &&
					proc.exitCode === null &&
					proc.signalCode === null,
				`server did not become ready with drained stderr\n${startupLog}`,
			);
			const step = await settle(
				reader.read(),
				Math.max(0, readyDeadline - Date.now()),
			);
			assert(
				step.kind === "ok",
				`server did not become ready with drained stderr\n${startupLog}`,
			);
			if (step.value.done) break;
			startupLog += decoder.decode(step.value.value, { stream: true });
		}
		assert(
			startupLog.includes("Server started successfully") &&
				startupLog.includes("Listening on"),
			`missing startup log markers\n${startupLog}`,
		);
		assert(
			(await fetchStatus(`http://127.0.0.1:${port}/health`)) === 200,
			"health check failed before pipe-block test",
		);

		// Establish sentinel connections while stderr is still being drained.
		for (let i = 0; i < 4; i++) {
			const s = makeSdkClient(port, `sentinel-${i}`);
			sentinels.push(s);
			const connected = await settle(s.connect(), 10_000);
			assert(
				connected.kind === "ok",
				`sentinel connect failed before pipe fill: ${describeOutcome(connected)}`,
			);
		}

		// STOP READING stderr here. No read is pending, so Bun's stdio stream stops
		// pulling and the OS pipe fills under churn. Never call reader.read() or
		// reader.cancel() until after process exit is confirmed in finally.

		let completedChurn = 0;
		let churnFailures = 0;
		let firstChurnError = "";

		for (let w = 0; w < 16; w++) {
			churnPromises.push(
				// biome-ignore lint/complexity/noExcessiveCognitiveComplexity: bounded churn worker with failure accounting
				(async () => {
					let seq = 0;
					while (!stop) {
						const c = makeSdkClient(port, `churn-${format}-${w}-${seq++}`);
						try {
							const r = await settle(c.connect(), 3_000);
							if (r.kind === "ok") {
								completedChurn += 1;
							} else {
								churnFailures += 1;
								if (!firstChurnError) firstChurnError = describeOutcome(r);
							}
						} catch (err) {
							churnFailures += 1;
							if (!firstChurnError) firstChurnError = String(err);
						} finally {
							try {
								c.disconnect();
							} catch {
								// Best-effort cleanup.
							}
						}
					}
				})(),
			);
		}

		try {
			// Warm-up fills the stderr pipe and wedges reactors on blocking loggers.
			await Bun.sleep(2_000);

			// Measurement window: reactor store writes must keep succeeding while
			// stderr stays 100% full and unread.
			const measureEnd = Date.now() + 6_000;
			let tick = 0;
			while (Date.now() < measureEnd) {
				const results = await Promise.all(
					sentinels.map((s, i) =>
						settle(
							s.store.set(`tasks.s${i}`, { title: `probe-${tick}` }),
							2_000,
						),
					),
				);
				for (const r of results) {
					assert(
						r.kind === "ok",
						`sentinel write failed with full stderr pipe (${format}): ${describeOutcome(r)} completedChurn=${completedChurn} failures=${churnFailures} firstErr=${firstChurnError}`,
					);
				}
				tick += 1;
				await Bun.sleep(50);
			}
		} finally {
			stop = true;
			await Promise.all(churnPromises);
		}

		assert(
			completedChurn >= 100,
			`churn throughput floor not met (${completedChurn}) -> test may not have stressed logging enough`,
		);
		assert(
			churnFailures === 0,
			`${churnFailures} churn connects failed with full stderr pipe: ${firstChurnError}`,
		);

		// Graceful SIGTERM while stderr is STILL full and undrained must exit 0.
		proc.kill("SIGTERM");
		const exited = await settle(
			proc.exited.then(() => proc.exitCode),
			10_000,
		);
		assert(
			exited.kind === "ok" && exited.value === 0,
			`SIGTERM with full stderr pipe failed to exit 0 (${format}): ${describeOutcome(exited)} exit=${proc.exitCode}`,
		);
	} finally {
		stop = true;
		await Promise.allSettled(churnPromises);
		for (const s of sentinels) {
			try {
				s.disconnect();
			} catch {
				// Best-effort cleanup.
			}
		}
		if (proc.exitCode === null && proc.signalCode === null)
			proc.kill("SIGKILL");
		await settle(
			proc.exited.then(() => 0),
			10_000,
		);
		await reader.cancel().catch(() => {});
	}
}
