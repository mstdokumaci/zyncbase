import { createHash } from "node:crypto";
import { join } from "node:path";
import { mintToken, serviceAuth } from "@zyncbase/backend";
import { startYjsCompactor } from "@zyncbase/backend/yjs";
import { createClient } from "@zyncbase/client";
import { ZyncBaseYjsProvider } from "@zyncbase/client/yjs";
import * as Y from "yjs";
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
import type { ZyncBasePresence, ZyncBaseSchema } from "./schema-types";
import { writeWelcome } from "./seed";
import { type AppClient, collections, STORE_NAMESPACE } from "./shared";

const WORKSPACE = "main";
const WELCOME_SLUG = "welcome";

export { collections };

export interface VersoServerOptions {
	port?: number;
	databasePort?: number;
	host?: string;
	origins?: readonly string[];
	dataDir?: string;
	serverBin?: string;
	assetsDir?: string;
	quiet?: boolean;
	reset?: boolean;
	/** Compactor pass interval; tests shorten it. */
	compactorIntervalMs?: number;
}

export interface VersoServerHandle {
	port: number;
	databasePort: number;
	url: string;
	client: AppClient;
	stop: () => Promise<void>;
}

const ASSETS: StaticAssets = new Map([
	["/", ["index.html", "text/html"]],
	["/client.js", ["client.js", "text/javascript"]],
	["/style.css", ["style.css", "text/css"]],
	["/favicon.svg", ["favicon.svg", "image/svg+xml"]],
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

async function ensureWelcome(client: AppClient): Promise<void> {
	const existing = await client.store.query("pages", {
		where: { slug: WELCOME_SLUG },
		limit: 1,
	});
	if (existing.length > 0) return;
	let pageId: string;
	try {
		pageId = await client.store.create("pages", {
			slug: WELCOME_SLUG,
			title: "Welcome",
			icon: "🌱",
			position: 1000,
			compaction_version: 0,
		});
	} catch {
		// Another server instance claimed the slug first.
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
	const runtime = await startZyncBase({
		name: "verso",
		schema: join(import.meta.dir, "schema.json"),
		authorization: join(import.meta.dir, "authorization.json"),
		claims: { sub: "external", workspace: "workspace" },
		security: {
			maxConnections: 256,
			maxMessagesPerSecond: 2000,
			maxMessageSize: 1_048_576,
		},
		port: options.port,
		databasePort: options.databasePort,
		host: options.host,
		origins:
			options.origins && options.origins.length > 0
				? [...options.origins]
				: undefined,
		dataDir: options.dataDir,
		serverBin: options.serverBin,
		quiet: options.quiet,
		reset: options.reset,
	});
	const assetsDir = options.assetsDir ?? join(import.meta.dir, "dist");
	const quiet = options.quiet === true;
	const mint = (sub: string) =>
		mintToken({
			secret: runtime.jwtSecret,
			sub,
			claims: { workspace: WORKSPACE },
			ttlSeconds: 86_400,
		});

	let client: AppClient | undefined;
	let compactor: ReturnType<typeof startYjsCompactor> | undefined;
	try {
		// serviceAuth mints a fresh token per handshake, so the compactor survives
		// dropped connections and token expiry; the client reconnects on its own.
		const connected: AppClient = createClient<
			ZyncBaseSchema,
			never,
			ZyncBasePresence
		>({
			url: runtime.databaseUrl,
			auth: serviceAuth({
				secret: runtime.serviceSecret,
				sub: "service:compactor",
				claims: { workspace: WORKSPACE },
			}),
			storeNamespace: STORE_NAMESPACE,
		});
		client = connected;
		await connected.connect();
		await ensureWelcome(connected);
		compactor = startYjsCompactor(connected, {
			collections,
			intervalMs: options.compactorIntervalMs ?? 20_000,
			updateRetentionMs: 7 * 24 * 60 * 60_000,
			snapshotRetentionMs: 60 * 60_000,
			onError: (error, context) => {
				if (!quiet) console.error("Verso compactor:", context.phase, error);
			},
		});
	} catch (error) {
		await compactor?.stop().catch(() => {});
		client?.disconnect();
		await runtime.stop();
		throw error;
	}
	if (!client || !compactor) {
		await runtime.stop();
		throw new Error("Verso initialization failed");
	}
	const appClient = client;
	const appCompactor = compactor;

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
			if (await serveStatic(res, path, assetsDir, ASSETS)) return;
			if (path === "/health") {
				return sendJson(res, ready ? 200 : 503, { ready, now: Date.now() });
			}
			if (path === "/session" && req.method === "POST") {
				if (!ready) {
					return sendJson(res, 503, { error: "Verso is restarting" });
				}
				if (Date.now() - loginWindow > 60_000) {
					logins = 0;
					loginWindow = Date.now();
				}
				if (++logins > 240) {
					return sendJson(res, 429, { error: "Please wait a minute" });
				}
				const input = await readJsonObject(req);
				if (typeof input.email !== "string" || input.email.length > 200) {
					return sendJson(res, 400, { error: "Enter an email address" });
				}
				const email = normalizeEmail(input.email);
				if (!/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(email)) {
					return sendJson(res, 400, {
						error: "That is not an email address",
					});
				}
				return sendJson(res, 200, {
					token: mint(subjectForEmail(email)),
					database_url: runtime.external
						? runtime.databaseUrl
						: databaseUrlFor(req, runtime.databasePort),
					email,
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
		await appCompactor.stop().catch(() => {});
		appClient.disconnect();
		await runtime.stop();
		throw error;
	});

	void runtime.exited.then((code) => {
		if (runtimeStopping) return;
		ready = false;
		console.error(`Verso ZyncBase exited with code ${code}`);
	});

	// Every caller waits for the same shutdown, so a repeated signal cannot
	// exit while the database is still stopping.
	let stopping: Promise<void> | undefined;
	const shutdown = (): Promise<void> => {
		stopping ??= (async () => {
			runtimeStopping = true;
			ready = false;
			await appCompactor.stop().catch(() => {});
			appClient.disconnect();
			await new Promise<void>((resolveClose) =>
				server.close(() => resolveClose()),
			);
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
		// The compactor and client are already running; a failed bind must not
		// leave them behind.
		await shutdown();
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
		client: appClient,
		stop: shutdown,
	};
}

if (import.meta.main) {
	const handle = await startVersoServer({
		reset: process.argv.includes("--reset"),
	});
	console.log(
		`Verso app on ${handle.port}, ZyncBase on ${handle.databasePort}`,
	);
	for (const signal of ["SIGINT", "SIGTERM"] as const) {
		process.on(signal, () => {
			void handle.stop().then(
				() => process.exit(0),
				() => process.exit(1),
			);
		});
	}
}
