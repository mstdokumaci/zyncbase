import { createHash } from "node:crypto";
import { join, resolve } from "node:path";
import {
	appUrl,
	databaseUrlFor,
	isAllowedOrigin,
	mintToken,
	serviceAuth,
} from "@zyncbase/backend";
import { startYjsCompactor } from "@zyncbase/backend/yjs";
import { isUniqueViolation } from "@zyncbase/client";
import { ZyncBaseYjsProvider } from "@zyncbase/client/yjs";
import * as Y from "yjs";
import { startZyncBase, type ZyncBaseRuntimeOptions } from "zyncbase/dev";
import { deployCredentials, startAssetDeployer } from "../shared/deploy";
import {
	json,
	readJsonObject,
	requestPath,
	SECURITY_HEADERS,
	serveTls,
} from "../shared/http";
import { createAppClient } from "./schema-types";
import { writeWelcome } from "./seed";
import { type AppClient, collections, STORE_NAMESPACE } from "./shared";

const WORKSPACE = "main";
const WELCOME_SLUG = "welcome";

export { collections };

/** Runtime options pass through to `startZyncBase`; the app fixes the config. */
export type VersoServerOptions = Omit<ZyncBaseRuntimeOptions, "config"> & {
	assetsDir?: string;
	/** Compactor pass interval; tests shorten it. */
	compactorIntervalMs?: number;
	/** UTC hour (0-23) for scheduled daily workspace reset; unset disables. */
	dailyResetUtcHour?: number;
	/** One-shot reset delay in milliseconds; tests shorten it. */
	dailyResetDelayMs?: number;
};

export interface VersoServerHandle {
	port: number;
	/** The URL this process reaches ZyncBase at; browsers get theirs from `/session`. */
	databaseUrl: string;
	url: string;
	client: AppClient;
	stop: () => Promise<void>;
	stopOnSignals: () => void;
}

// Bun.file infers each content type from the extension.
const ASSETS = new Map([
	["/", "index.html"],
	["/client.js", "client.js"],
	["/style.css", "style.css"],
	["/favicon.svg", "favicon.svg"],
]);

/**
 * Claimed identity: the same email always resolves to the same user id, so two
 * tabs with different emails are two users. No verification — see README.
 */
export function subjectForEmail(email: string): string {
	const hex = createHash("sha256").update(email).digest("hex");
	const variant = ((Number.parseInt(hex[16] ?? "8", 16) & 0x3) | 0x8).toString(
		16,
	);
	const id = `${hex.slice(0, 8)}-${hex.slice(8, 12)}-8${hex.slice(13, 16)}-${variant}${hex.slice(17, 20)}-${hex.slice(20, 32)}`;
	return `u:${id}`;
}

export function normalizeEmail(value: string): string {
	return value.trim().toLowerCase();
}

/** Milliseconds until the next `HH:00:00.000 UTC` strictly after `now`. */
export function nextUtcHourMs(now: number, utcHour: number): number {
	const target = new Date(now);
	target.setUTCHours(utcHour, 0, 0, 0);
	if (target.getTime() <= now) {
		target.setUTCDate(target.getUTCDate() + 1);
	}
	return target.getTime() - now;
}

/** Deletes all pages (cascading changes and snapshots) and re-seeds Welcome. */
export async function resetWorkspace(client: AppClient): Promise<void> {
	for (let pass = 0; pass < 10; pass++) {
		const pages = await client.store.queryAll("pages", { pageSize: 200 });
		if (pages.length === 0) break;
		const roots = pages.filter((page) => !page.parent_id);
		const targets = roots.length > 0 ? roots : pages;
		for (let index = 0; index < targets.length; index += 400) {
			await client.store.batch(
				targets.slice(index, index + 400).map((page) => ({
					op: "remove" as const,
					path: ["pages", page.id] as const,
				})),
			);
		}
	}
	await ensureWelcome(client);
}

function resolveDailyResetHour(
	option: number | undefined,
	isTest: boolean | undefined,
): number | undefined {
	if (option !== undefined) {
		if (!Number.isInteger(option) || option < 0 || option > 23) {
			throw new Error("dailyResetUtcHour must be an integer from 0 to 23");
		}
		return option;
	}
	if (isTest === true) return undefined;
	const raw = process.env.VERSO_DAILY_RESET_UTC_HOUR;
	if (raw === undefined || raw === "") return undefined;
	const hour = Number(raw);
	if (!Number.isInteger(hour) || hour < 0 || hour > 23) {
		throw new Error(
			"VERSO_DAILY_RESET_UTC_HOUR must be an integer from 0 to 23",
		);
	}
	return hour;
}

async function ensureWelcome(client: AppClient): Promise<void> {
	const existing = await client.store.queryOne("pages", {
		where: { slug: WELCOME_SLUG },
	});
	if (existing !== null) return;
	let pageId: string;
	try {
		pageId = await client.store.create("pages", {
			slug: WELCOME_SLUG,
			title: "Welcome",
			icon: "🌱",
			position: 1000,
			compaction_version: 0,
		});
	} catch (error) {
		// Another server instance claimed the slug first.
		if (!isUniqueViolation(error)) throw error;
		return;
	}
	const doc = new Y.Doc();
	const provider = new ZyncBaseYjsProvider(client, pageId, doc, {
		collections,
		connect: false,
	});
	await provider.connect();
	doc.transact(() => writeWelcome(doc.getXmlFragment("default")));
	await provider.flush();
	provider.destroy();
}

export async function startVersoServer(
	options: VersoServerOptions = {},
): Promise<VersoServerHandle> {
	const {
		assetsDir = resolve(
			process.env.VERSO_ASSETS_DIR ?? join(import.meta.dir, "dist"),
		),
		compactorIntervalMs = 20_000,
		dailyResetUtcHour: dailyResetUtcHourOption,
		dailyResetDelayMs,
		...runtimeOptions
	} = options;
	const dailyResetUtcHour = resolveDailyResetHour(
		dailyResetUtcHourOption,
		options.test,
	);
	if (
		dailyResetDelayMs !== undefined &&
		(!Number.isSafeInteger(dailyResetDelayMs) || dailyResetDelayMs <= 0)
	) {
		throw new Error("dailyResetDelayMs must be a positive integer");
	}
	const runtime = await startZyncBase({
		...runtimeOptions,
		config: join(import.meta.dir, "zyncbase-config.json"),
	});
	let ready = true;
	let stopping = false;
	const quiet = runtime.quiet;
	const mint = (sub: string) =>
		mintToken({
			secret: runtime.jwtSecret,
			sub,
			claims: { workspace: WORKSPACE },
			ttlSeconds: 86_400,
		});

	// serviceAuth mints a fresh token per handshake, so the compactor survives
	// dropped connections and token expiry; the client reconnects on its own.
	const appClient = createAppClient({
		url: runtime.databaseUrl,
		auth: serviceAuth({
			secret: runtime.serviceSecret,
			sub: "service:compactor",
			claims: { workspace: WORKSPACE },
		}),
		storeNamespace: STORE_NAMESPACE,
	});
	runtime.onStop(() => appClient.disconnect());
	try {
		await appClient.connect();
		await ensureWelcome(appClient);
		// A compactor that rejects its options must still stop the runtime.
		const compactor = startYjsCompactor(appClient, {
			collections,
			intervalMs: compactorIntervalMs,
			updateRetentionMs: 7 * 24 * 60 * 60_000,
			snapshotRetentionMs: 60 * 60_000,
			onError: (error, context) => {
				if (!quiet) console.error("Verso compactor:", context.phase, error);
			},
		});
		runtime.onStop(() => compactor.stop().catch(() => {}));
	} catch (error) {
		await runtime.stop();
		throw error;
	}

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
				const asset = ASSETS.get(path);
				if (asset) {
					return new Response(Bun.file(join(assetsDir, asset)), {
						headers: SECURITY_HEADERS,
					});
				}
				if (path === "/health") {
					return json({ ready, now: Date.now() }, ready ? 200 : 503);
				}
				if (path === "/session" && req.method === "POST") {
					if (!ready) return json({ error: "Verso is restarting" }, 503);
					if (Date.now() - loginWindow > 60_000) {
						logins = 0;
						loginWindow = Date.now();
					}
					if (++logins > 240) {
						return json({ error: "Please wait a minute" }, 429);
					}
					const input = await readJsonObject(req);
					if (typeof input.email !== "string" || input.email.length > 200) {
						return json({ error: "Enter an email address" }, 400);
					}
					const email = normalizeEmail(input.email);
					if (!/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(email)) {
						return json({ error: "That is not an email address" }, 400);
					}
					const origin = req.headers.get("origin");
					const browserDatabaseUrl =
						process.env.VERSO_SAME_ORIGIN_WS === "1" && origin !== null
							? `${origin.replace(/^http/, "ws")}/ws`
							: runtime.external
								? runtime.databaseUrl
								: databaseUrlFor(req, runtime.databasePort);
					return json({
						token: mint(subjectForEmail(email)),
						database_url: browserDatabaseUrl,
						email,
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

	// Best-effort daily sandbox wipe: in-memory schedule only, no catch-up across
	// restarts and no retries on failure (waits for the next scheduled boundary).
	let resetTimer: ReturnType<typeof setTimeout> | undefined;
	const runReset = async () => {
		if (stopping) return;
		try {
			await resetWorkspace(appClient);
			if (!quiet) console.log("Verso daily reset complete.");
		} catch (error) {
			if (!stopping) console.error("Verso daily reset failed:", error);
		}
	};
	const armDailyReset = (utcHour: number) => {
		if (stopping) return;
		const now = Date.now();
		const delay = nextUtcHourMs(now, utcHour);
		const target = now + delay;
		resetTimer = setTimeout(() => {
			resetTimer = undefined;
			if (stopping) return;
			if (Date.now() < target) {
				armDailyReset(utcHour);
				return;
			}
			void runReset().finally(() => armDailyReset(utcHour));
		}, delay);
		resetTimer.unref();
	};
	if (dailyResetDelayMs !== undefined) {
		resetTimer = setTimeout(() => {
			resetTimer = undefined;
			void runReset();
		}, dailyResetDelayMs);
		resetTimer.unref();
	} else if (dailyResetUtcHour !== undefined) {
		armDailyReset(dailyResetUtcHour);
	}
	runtime.onStop(() => {
		clearTimeout(resetTimer);
		resetTimer = undefined;
	});

	const deployer = startAssetDeployer({
		assetsDir,
		stateDir: runtime.dataDir,
		configPath: join(import.meta.dir, "wrangler.jsonc"),
		credentials: deployCredentials(
			options.test !== true && process.env.VERSO_DEPLOY !== "0",
		),
		log: (message) => console.log(`Verso: ${message}`),
	});
	runtime.onStop(() => deployer.stop());

	void runtime.exited.then((code) => {
		if (stopping) return;
		ready = false;
		console.error(`Verso ZyncBase exited with code ${code}`);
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
		client: appClient,
		stop: runtime.stop,
		stopOnSignals: runtime.stopOnSignals,
	};
}

if (import.meta.main) {
	const handle = await startVersoServer({
		overrides: { reset: process.argv.includes("--reset") },
	});
	console.log(`Verso app on ${handle.port}, ZyncBase on ${handle.databaseUrl}`);
	handle.stopOnSignals();
}
