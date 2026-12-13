import {
	createHmac,
	randomBytes,
	randomUUID,
	timingSafeEqual,
} from "node:crypto";
import { mkdir, readFile, writeFile } from "node:fs/promises";
import { join, resolve } from "node:path";
import {
	appUrl,
	createActionWorkerPool,
	databaseUrlFor,
	isAllowedOrigin,
	mintToken,
	serviceAuth,
} from "@zyncbase/backend";
import { startZyncBase, type ZyncBaseRuntimeOptions } from "zyncbase/dev";
import { startAssetDeployer } from "../shared/deploy";
import { json, readJsonObject, requestPath, serveTls } from "../shared/http";
import { DEFAULT_ROOM_TTL_MS, isRoomExpired } from "./shared";
import { startWorker, type WorkerHandle } from "./worker";

/** Runtime options pass through to `startZyncBase`; the app fixes the config. */
export type QuorumServerOptions = Omit<ZyncBaseRuntimeOptions, "config"> & {
	/** Room lifetime from creation before automatic deletion; tests shorten it. */
	roomTtlMs?: number;
};

export interface QuorumServerHandle {
	port: number;
	/** The URL this process reaches ZyncBase at; browsers get theirs from `/session`. */
	databaseUrl: string;
	url: string;
	stop: () => Promise<void>;
	stopOnSignals: () => void;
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
	const { roomTtlMs: roomTtlMsOption, ...runtimeOptions } = options;
	const roomTtlMs =
		roomTtlMsOption ??
		Number(process.env.QUORUM_ROOM_TTL_MS ?? DEFAULT_ROOM_TTL_MS);
	if (!Number.isSafeInteger(roomTtlMs) || roomTtlMs <= 0) {
		throw new Error("QUORUM_ROOM_TTL_MS must be a positive integer");
	}
	const runtime = await startZyncBase({
		...runtimeOptions,
		config: join(import.meta.dir, "zyncbase-config.json"),
	});
	let ready = true;
	let stopping = false;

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
				roomTtlMs,
				auth: serviceAuth({
					secret: runtime.serviceSecret,
					sub: `service:${code}`,
					claims: { room: code },
				}),
			}),
		maxWorkers: 100,
		canEvict: async (code, handle) => {
			const room = await handle.client.store
				.queryOne("rooms", { where: { room_code: code } })
				.catch(() => undefined);
			if (room === undefined) return false;
			return room === null || room.phase === "closed" || isRoomExpired(room);
		},
		onError: (error, code) => {
			console.error(`Quorum worker ${code}:`, error);
		},
	});
	runtime.onStop(() => workers.stop());

	let logins = 0;
	let loginWindow = Date.now();
	let server: Bun.Server<undefined>;
	try {
		server = Bun.serve({
			hostname: runtime.host,
			port: runtime.port,
			tls: serveTls(runtime.tls),
			maxRequestBodySize: 2048,
			// biome-ignore lint/complexity/noExcessiveCognitiveComplexity: request routing and session minting stay in one place.
			async fetch(req) {
				const path = requestPath(req);
				if (!isAllowedOrigin(req, runtime.origins)) {
					return json({ error: "Origin is not allowed" }, 403);
				}
				if (path === "/health") {
					return json(
						{ ready, rooms: workers.size, now: Date.now() },
						ready ? 200 : 503,
					);
				}
				if (path === "/session" && req.method === "POST") {
					if (!ready) return json({ error: "Quorum is starting" }, 503);
					if (Date.now() - loginWindow > 60_000) {
						logins = 0;
						loginWindow = Date.now();
					}
					if (++logins > 240) {
						return json({ error: "Please wait a minute" }, 429);
					}
					const input = await readJsonObject(req);
					if (!validRoom(input.room)) {
						return json({ error: "Invalid room code" }, 400);
					}
					let subject: string;
					let credential: string | undefined;
					if (input.credential !== undefined) {
						const verified = verifyCredential(input.credential);
						if (!verified) {
							return json({ error: "Session expired" }, 401);
						}
						subject = verified;
					} else {
						subject = `u:${randomUUID()}`;
						credential = signCredential(subject);
					}
					try {
						await workers.acquire(input.room);
					} catch {
						return json({ error: "That room could not be started" }, 503);
					}
					const origin = req.headers.get("origin");
					// Behind the Vite proxy the browser must keep using that origin,
					// while workers still use the internal ZYNCBASE_URL.
					const browserDatabaseUrl =
						process.env.QUORUM_SAME_ORIGIN_WS === "1" && origin !== null
							? `${origin.replace(/^http/, "ws")}/ws`
							: runtime.external
								? runtime.databaseUrl
								: databaseUrlFor(req, runtime.databasePort);
					return json({
						token: mintToken({
							secret: runtime.jwtSecret,
							sub: subject,
							claims: { role: "member", room: input.room },
							ttlSeconds: 86_400,
						}),
						database_url: browserDatabaseUrl,
						room: input.room,
						...(credential ? { credential } : {}),
					});
				}
				return json({ error: "Not found" }, 404);
			},
			error(error) {
				return json(
					{ error: error instanceof Error ? error.message : "Invalid request" },
					400,
				);
			},
		});
	} catch (error) {
		await runtime.stop();
		throw error;
	}
	runtime.onStop(() => server.stop(true));
	// Registered last so it runs first: a database exit during shutdown is expected.
	runtime.onStop(() => {
		stopping = true;
		ready = false;
	});

	const deployer = startAssetDeployer({
		assetsDir: resolve(
			process.env.QUORUM_ASSETS_DIR ?? join(import.meta.dir, "dist"),
		),
		stateDir: runtime.dataDir,
		configPath: join(import.meta.dir, "wrangler.jsonc"),
		enabled: options.test !== true && process.env.QUORUM_DEPLOY !== "0",
		accountId: process.env.CLOUDFLARE_ACCOUNT_ID,
		apiToken: process.env.CLOUDFLARE_API_TOKEN,
		log: (message) => console.log(`Quorum: ${message}`),
	});
	runtime.onStop(() => deployer.stop());

	void runtime.exited.then((code) => {
		if (stopping) return;
		ready = false;
		console.error(`Quorum ZyncBase exited with code ${code}`);
	});

	return {
		port: runtime.port,
		databaseUrl: runtime.databaseUrl,
		url: appUrl(
			runtime.host,
			runtime.port,
			runtime.tls !== undefined,
			runtime.origins,
		),
		stop: runtime.stop,
		stopOnSignals: runtime.stopOnSignals,
	};
}

if (import.meta.main) {
	const handle = await startQuorumServer({
		overrides: { reset: process.argv.includes("--reset") },
	});
	console.log(
		`Quorum app server on :${handle.port} (database ${handle.databaseUrl})`,
	);
	handle.stopOnSignals();
}
