import {
	createHmac,
	randomBytes,
	randomUUID,
	timingSafeEqual,
} from "node:crypto";
import { mkdir, readFile, writeFile } from "node:fs/promises";
import { join } from "node:path";
import { createActionWorkerPool, mintToken } from "@zyncbase/backend";
import { startZyncBase } from "zyncbase/dev";
import {
	appUrl,
	createAppServer,
	databaseUrlFor,
	isAllowedOrigin,
	readJsonObject,
	requestPath,
	sendJson,
} from "../shared/http";
import { type StaticAssets, serveStatic } from "../shared/static";
import { startWorker, type WorkerHandle } from "./worker";

export interface QuorumServerOptions {
	port?: number;
	databasePort?: number;
	host?: string;
	origin?: string;
	origins?: string[];
	dataDir?: string;
	serverBin?: string;
	assetsDir?: string;
	quiet?: boolean;
	reset?: boolean;
}

export interface QuorumServerHandle {
	port: number;
	databasePort: number;
	url: string;
	stop: () => Promise<void>;
}

const ASSETS: StaticAssets = new Map([
	["/", ["index.html", "text/html"]],
	["/client.js", ["client.js", "text/javascript"]],
	["/style.css", ["style.css", "text/css"]],
	["/favicon.svg", ["favicon.svg", "image/svg+xml"]],
]);

function isSpaPath(path: string): boolean {
	return path === "/" || /^\/r\/[a-z0-9]+\/?$/.test(path);
}

function validRoom(value: unknown): value is string {
	return (
		typeof value === "string" &&
		value.length >= 6 &&
		value.length <= 12 &&
		/^[a-z0-9]+$/.test(value)
	);
}

export async function startQuorumServer(
	options: QuorumServerOptions = {},
): Promise<QuorumServerHandle> {
	const runtime = await startZyncBase({
		name: "quorum",
		schema: join(import.meta.dir, "schema.json"),
		authorization: join(import.meta.dir, "authorization.json"),
		claims: { role: "role", room: "room", sub: "external" },
		security: {
			maxConnections: 2048,
			maxMessagesPerSecond: 2000,
			maxMessageSize: 1_048_576,
		},
		port: options.port,
		databasePort: options.databasePort,
		host: options.host,
		origins:
			options.origins && options.origins.length > 0
				? options.origins
				: options.origin
					? [options.origin]
					: undefined,
		dataDir: options.dataDir,
		serverBin: options.serverBin,
		quiet: options.quiet,
		reset: options.reset,
	});
	const assetsDir = options.assetsDir ?? join(import.meta.dir, "dist");

	let sessionKey: Buffer;
	try {
		await mkdir(runtime.dataDir, { recursive: true });
		const sessionKeyPath = join(runtime.dataDir, "session.key");
		try {
			sessionKey = await readFile(sessionKeyPath);
			if (sessionKey.length !== 32) throw new Error("invalid session key");
		} catch {
			sessionKey = randomBytes(32);
			await writeFile(sessionKeyPath, sessionKey, { mode: 0o600 });
		}
	} catch (error) {
		await runtime.stop();
		throw error;
	}

	function signCredential(subject: string): string {
		const signature = createHmac("sha256", sessionKey)
			.update(subject)
			.digest("base64url");
		return `${subject}.${signature}`;
	}

	function verifyCredential(value: unknown): string | null {
		if (typeof value !== "string" || value.length > 200) return null;
		const separator = value.lastIndexOf(".");
		if (separator <= 0) return null;
		const subject = value.slice(0, separator);
		const signature = value.slice(separator + 1);
		if (!/^u:[0-9a-f-]{36}$/.test(subject)) return null;
		const expected = createHmac("sha256", sessionKey).update(subject).digest();
		const received = Buffer.from(signature, "base64url");
		if (received.length !== expected.length) return null;
		return timingSafeEqual(received, expected) ? subject : null;
	}

	const workers = createActionWorkerPool<string, WorkerHandle>({
		start: (code) =>
			startWorker({
				code,
				url: runtime.databaseUrl,
				tokenProvider: async () =>
					mintToken({
						secret: runtime.jwtSecret,
						sub: `service:${code}`,
						claims: { role: "service", room: code },
						ttlSeconds: 86_400,
					}),
			}),
		maxWorkers: 100,
		idleMs: 10 * 60_000,
		sweepIntervalMs: 60_000,
		canEvict: async (code, handle) => {
			const rooms = await handle.client.store
				.query("rooms", { where: { room_code: code }, limit: 1 })
				.catch(() => null);
			if (rooms === null) return false;
			return rooms.length === 0 || rooms[0]?.phase === "closed";
		},
		onError: (error, code) => {
			console.error(`Quorum worker ${code}:`, error);
		},
	});

	let ready = true;
	let runtimeStopping = false;
	let logins = 0;
	let loginWindow = Date.now();
	// biome-ignore lint/complexity/noExcessiveCognitiveComplexity: request routing and session minting stay in one place.
	const server = await createAppServer(runtime.tls, async (req, res) => {
		try {
			const path = requestPath(req);
			res.setHeader("X-Content-Type-Options", "nosniff");
			res.setHeader("Referrer-Policy", "no-referrer");
			if (!isAllowedOrigin(req, runtime.origins)) {
				return sendJson(res, 403, { error: "Origin is not allowed" });
			}
			if (
				await serveStatic(res, path, assetsDir, ASSETS, {
					spaFallback: isSpaPath,
				})
			) {
				return;
			}
			if (path === "/health") {
				return sendJson(res, ready ? 200 : 503, {
					ready,
					rooms: workers.size,
					now: Date.now(),
				});
			}
			if (path === "/session" && req.method === "POST") {
				if (!ready) return sendJson(res, 503, { error: "Quorum is starting" });
				if (Date.now() - loginWindow > 60_000) {
					logins = 0;
					loginWindow = Date.now();
				}
				if (++logins > 240) {
					return sendJson(res, 429, { error: "Please wait a minute" });
				}
				const input = await readJsonObject(req);
				if (!validRoom(input.room)) {
					return sendJson(res, 400, { error: "Invalid room code" });
				}
				let subject: string;
				let credential: string | undefined;
				if (input.credential !== undefined) {
					const verified = verifyCredential(input.credential);
					if (!verified) {
						return sendJson(res, 401, { error: "Session expired" });
					}
					subject = verified;
				} else {
					subject = `u:${randomUUID()}`;
					credential = signCredential(subject);
				}
				try {
					await workers.acquire(input.room);
				} catch {
					return sendJson(res, 503, {
						error: "That room could not be started",
					});
				}
				return sendJson(res, 200, {
					token: mintToken({
						secret: runtime.jwtSecret,
						sub: subject,
						claims: { role: "member", room: input.room },
						ttlSeconds: 86_400,
					}),
					database_url: runtime.external
						? runtime.databaseUrl
						: databaseUrlFor(req, runtime.databasePort),
					room: input.room,
					...(credential ? { credential } : {}),
				});
			}
			return sendJson(res, 404, { error: "Not found" });
		} catch (error) {
			if (!res.headersSent) {
				sendJson(res, 400, {
					error: error instanceof Error ? error.message : "Invalid request",
				});
			} else {
				res.destroy();
			}
		}
	}).catch(async (error) => {
		runtimeStopping = true;
		await runtime.stop();
		throw error;
	});

	void runtime.exited.then((code) => {
		if (runtimeStopping) return;
		ready = false;
		console.error(`Quorum ZyncBase exited with code ${code}`);
	});

	// Every caller waits for the same shutdown, so a repeated signal cannot
	// exit while the database is still stopping.
	let stopping: Promise<void> | undefined;
	const stop = (): Promise<void> => {
		stopping ??= (async () => {
			runtimeStopping = true;
			ready = false;
			server.closeAllConnections();
			if (server.listening) {
				await new Promise<void>((resolveClose) =>
					server.close(() => resolveClose()),
				);
			}
			await workers.stop();
			await runtime.stop();
		})();
		return stopping;
	};

	try {
		await new Promise<void>((resolveListen, reject) => {
			server.once("error", reject);
			server.listen(runtime.port, runtime.host, resolveListen);
		});
	} catch (error) {
		await stop();
		throw error;
	}

	return {
		port: runtime.port,
		databasePort: runtime.databasePort,
		url: appUrl(
			runtime.host,
			runtime.port,
			runtime.tls !== undefined,
			runtime.origins,
		),
		stop,
	};
}

if (import.meta.main) {
	const handle = await startQuorumServer({
		reset: process.argv.includes("--reset"),
	});
	console.log(
		`Quorum app server on :${handle.port} (database :${handle.databasePort})`,
	);
	const shutdown = () => {
		void handle.stop().then(
			() => process.exit(0),
			() => process.exit(1),
		);
	};
	process.on("SIGINT", shutdown);
	process.on("SIGTERM", shutdown);
}
