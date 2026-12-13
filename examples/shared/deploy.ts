import { createHash } from "node:crypto";
import { mkdir, readdir, readFile, stat, writeFile } from "node:fs/promises";
import { extname, join, relative, sep } from "node:path";

export type DeployResult = "deployed" | "unchanged" | "skipped" | "failed";
export type AssetManifest = Record<string, { hash: string; size: number }>;
export type Publish = (assetsDir: string) => Promise<void>;

const HASH_FILE = "deploy-hash";
const API = "https://api.cloudflare.com/client/v4";
const API_TIMEOUT_MS = 120_000;
const CONTROL_FILES = new Set(["/_headers", "/_redirects"]);
const DEPLOY_MAX_ATTEMPTS = 6;
const DEPLOY_RETRY_DELAY_MS = 300_000;
// Assets-only Workers still carry a module so misses have a defined response.
const NOOP_MODULE =
	'export default { fetch() { return new Response("Not found", { status: 404 }); } };\n';
const MIME_TYPES: Record<string, string> = {
	html: "text/html",
	js: "text/javascript",
	mjs: "text/javascript",
	css: "text/css",
	json: "application/json",
	png: "image/png",
	svg: "image/svg+xml",
	ico: "image/x-icon",
	woff2: "font/woff2",
	webp: "image/webp",
	txt: "text/plain",
	webmanifest: "application/manifest+json",
	map: "application/json",
};

/** Sorted asset file paths under `assetsDir`, skipping dotfiles/dotdirs. */
async function walkAssetFiles(assetsDir: string): Promise<string[]> {
	const files: string[] = [];
	const walk = async (dir: string) => {
		for (const entry of await readdir(dir, { withFileTypes: true })) {
			if (entry.name.startsWith(".")) continue;
			const path = join(dir, entry.name);
			if (entry.isDirectory()) await walk(path);
			else if (entry.isFile()) files.push(path);
		}
	};
	await walk(assetsDir);
	files.sort();
	return files;
}

/** sha256 over sorted relative paths and contents of every asset file. */
export async function computeAssetsHash(assetsDir: string): Promise<string> {
	const files = await walkAssetFiles(assetsDir);
	const hash = createHash("sha256");
	for (const file of files) {
		hash.update(relative(assetsDir, file));
		hash.update(await readFile(file));
	}
	return hash.digest("hex");
}

async function computeDeployFingerprint(
	assetsDir: string,
	configPath?: string,
): Promise<string> {
	const assetsHash = await computeAssetsHash(assetsDir);
	if (!configPath) return assetsHash;
	const { name, compatibilityDate, htmlHandling, notFoundHandling } =
		await readWorkerConfig(configPath);
	const hash = createHash("sha256");
	hash.update(assetsHash);
	hash.update(
		JSON.stringify({
			name,
			compatibilityDate,
			htmlHandling: htmlHandling ?? null,
			notFoundHandling: notFoundHandling ?? null,
		}),
	);
	return hash.digest("hex");
}

/**
 * Deploys the asset directory only when its content hash changed since the
 * last successful deploy. Failures never throw; the caller may retry.
 */
export async function deployIfChanged(options: {
	assetsDir: string;
	stateDir: string;
	configPath?: string;
	publish: Publish;
	log?: (message: string) => void;
}): Promise<DeployResult> {
	const { assetsDir, stateDir, configPath, publish, log = () => {} } = options;
	if (!(await exists(join(assetsDir, "index.html")))) {
		log("Deploy skipped: assets directory has no index.html");
		return "skipped";
	}
	let hash: string;
	try {
		hash = await computeDeployFingerprint(assetsDir, configPath);
	} catch (error) {
		const message = error instanceof Error ? error.message : String(error);
		log(`Deploy failed: ${message}`);
		return "failed";
	}
	const stateFile = join(stateDir, HASH_FILE);
	const previous = await readFile(stateFile, "utf8").catch(() => "");
	if (previous.trim() === hash) return "unchanged";
	try {
		await publish(assetsDir);
	} catch (error) {
		const message = error instanceof Error ? error.message : String(error);
		log(`Deploy failed: ${message}`);
		return "failed";
	}
	await mkdir(stateDir, { recursive: true });
	await writeFile(stateFile, hash);
	return "deployed";
}

/** Manifest for the Workers assets-upload-session call. */
export async function buildAssetManifest(
	assetsDir: string,
): Promise<AssetManifest> {
	const manifest: AssetManifest = {};
	for (const path of await walkAssetFiles(assetsDir)) {
		const relativePath = `/${relative(assetsDir, path).split(sep).join("/")}`;
		if (CONTROL_FILES.has(relativePath)) continue;
		const content = await readFile(path);
		const extension = extname(relativePath).slice(1);
		manifest[relativePath] = {
			hash: createHash("sha256")
				.update(content.toString("base64"))
				.update(extension)
				.digest("hex")
				.slice(0, 32),
			size: content.byteLength,
		};
	}
	return manifest;
}

/**
 * Publishes the asset directory through the Cloudflare Workers API: create an
 * asset upload session, upload the returned buckets as base64 parts, then PUT
 * the Worker metadata with the completion token. No wrangler or workerd.
 */
export async function publishAssets(
	assetsDir: string,
	options: {
		accountId: string;
		apiToken: string;
		configPath: string;
		fetch?: typeof fetch;
		log?: (message: string) => void;
	},
): Promise<void> {
	const {
		accountId,
		apiToken,
		configPath,
		fetch: fetchImpl = globalThis.fetch,
		log = () => {},
	} = options;
	const config = await readWorkerConfig(configPath);
	const manifest = await buildAssetManifest(assetsDir);
	const files = Object.keys(manifest).length;
	log(`Publishing ${files} assets to Worker "${config.name}"...`);

	const session = await apiCall(
		fetchImpl,
		`${API}/accounts/${accountId}/workers/scripts/${config.name}/assets-upload-session`,
		{
			method: "POST",
			headers: {
				Authorization: `Bearer ${apiToken}`,
				"Content-Type": "application/json",
			},
			body: JSON.stringify({ manifest }),
		},
		"start the asset upload session",
	);
	const uploadToken = session.jwt;
	if (typeof uploadToken !== "string")
		throw new Error("Asset upload session returned no token");
	let completionToken = uploadToken;
	const pathsByHash = new Map(
		Object.entries(manifest).map(([path, entry]) => [entry.hash, path]),
	);
	const buckets = Array.isArray(session.buckets)
		? (session.buckets as string[][])
		: [];
	for (const bucket of buckets) {
		const form = new FormData();
		for (const hash of bucket) {
			const path = pathsByHash.get(hash);
			if (!path) throw new Error(`Upload bucket has unknown hash ${hash}`);
			const content = await readFile(join(assetsDir, path));
			form.append(
				hash,
				new Blob([content.toString("base64")], { type: mimeType(path) }),
				hash,
			);
		}
		const uploaded = await apiCall(
			fetchImpl,
			`${API}/accounts/${accountId}/workers/assets/upload?base64=true`,
			{
				method: "POST",
				headers: { Authorization: `Bearer ${uploadToken}` },
				body: form,
			},
			"upload assets",
		);
		if (typeof uploaded.jwt === "string") completionToken = uploaded.jwt;
	}

	const [_headers, _redirects] = await Promise.all([
		readOptionalText(join(assetsDir, "_headers")),
		readOptionalText(join(assetsDir, "_redirects")),
	]);
	const assetConfig: Record<string, string> = {};
	if (config.htmlHandling) assetConfig.html_handling = config.htmlHandling;
	if (config.notFoundHandling)
		assetConfig.not_found_handling = config.notFoundHandling;
	if (_headers !== undefined) assetConfig._headers = _headers;
	if (_redirects !== undefined) assetConfig._redirects = _redirects;

	const form = new FormData();
	form.append(
		"metadata",
		new Blob(
			[
				JSON.stringify({
					main_module: "noop.js",
					assets: {
						jwt: completionToken,
						...(Object.keys(assetConfig).length > 0
							? { config: assetConfig }
							: {}),
					},
					compatibility_date: config.compatibilityDate,
				}),
			],
			{ type: "application/json" },
		),
	);
	form.append(
		"noop.js",
		new Blob([NOOP_MODULE], { type: "application/javascript+module" }),
		"noop.js",
	);
	await apiCall(
		fetchImpl,
		`${API}/accounts/${accountId}/workers/scripts/${config.name}`,
		{
			method: "PUT",
			headers: { Authorization: `Bearer ${apiToken}` },
			body: form,
		},
		"publish the Worker",
	);
	log(`Worker "${config.name}" published with ${files} assets.`);
}

async function apiCall(
	fetchImpl: typeof fetch,
	url: string,
	init: RequestInit,
	action: string,
): Promise<Record<string, unknown>> {
	const response = await fetchImpl(url, {
		...init,
		signal: init.signal ?? AbortSignal.timeout(API_TIMEOUT_MS),
	});
	const text = await response.text();
	let body: { result?: unknown; errors?: { message?: string }[] } = {};
	try {
		body = text ? JSON.parse(text) : {};
	} catch {
		// Non-JSON error pages fall back to the status text below.
	}
	if (!response.ok) {
		const detail =
			body.errors?.[0]?.message ?? `${response.status} ${response.statusText}`;
		throw new Error(`Failed to ${action}: ${detail}`);
	}
	const result = body.result;
	return (result && typeof result === "object" ? result : body) as Record<
		string,
		unknown
	>;
}

export interface DeployCredentials {
	accountId: string;
	apiToken: string;
}

export interface AssetDeployerHandle {
	stop: () => void;
}

/** Reads Cloudflare credentials when `enabled` and both env vars are set. */
export function deployCredentials(
	enabled: boolean,
): DeployCredentials | undefined {
	if (!enabled) return undefined;
	const accountId = process.env.CLOUDFLARE_ACCOUNT_ID;
	const apiToken = process.env.CLOUDFLARE_API_TOKEN;
	if (!accountId || !apiToken) return undefined;
	return { accountId, apiToken };
}

/** Runs non-blocking hash-gated asset deploys on boot with bounded retries. */
export function startAssetDeployer(options: {
	assetsDir: string;
	stateDir: string;
	configPath: string;
	credentials?: DeployCredentials;
	log?: (message: string) => void;
}): AssetDeployerHandle {
	const {
		assetsDir,
		stateDir,
		configPath,
		credentials,
		log = () => {},
	} = options;
	if (!credentials) {
		return { stop: () => {} };
	}

	let stopped = false;
	let timer: ReturnType<typeof setTimeout> | undefined;

	const schedule = (attempt: number) => {
		if (stopped) return;
		timer = setTimeout(() => void run(attempt), DEPLOY_RETRY_DELAY_MS);
		timer.unref();
	};

	const run = async (attempt: number) => {
		if (stopped) return;
		try {
			const result = await deployIfChanged({
				assetsDir,
				stateDir,
				configPath,
				publish: (dir) =>
					publishAssets(dir, {
						accountId: credentials.accountId,
						apiToken: credentials.apiToken,
						configPath,
						log,
					}),
				log,
			});
			if (result === "deployed") log("Cloudflare assets deployed.");
			else if (result === "failed" && attempt < DEPLOY_MAX_ATTEMPTS) {
				schedule(attempt + 1);
			}
		} catch (error) {
			const message = error instanceof Error ? error.message : String(error);
			log(`Deploy failed: ${message}`);
			if (attempt < DEPLOY_MAX_ATTEMPTS) schedule(attempt + 1);
		}
	};

	void run(0);

	return {
		stop: () => {
			stopped = true;
			clearTimeout(timer);
		},
	};
}

async function readWorkerConfig(configPath: string) {
	const source = await readFile(configPath, "utf8");
	const parsed = Bun.JSONC.parse(source) as {
		name?: unknown;
		compatibility_date?: unknown;
		assets?: {
			not_found_handling?: unknown;
			html_handling?: unknown;
		};
	};
	if (typeof parsed.name !== "string" || !parsed.name)
		throw new Error("wrangler.jsonc is missing a Worker name");
	if (
		typeof parsed.compatibility_date !== "string" ||
		!parsed.compatibility_date
	)
		throw new Error("wrangler.jsonc is missing compatibility_date");
	const notFoundHandling =
		typeof parsed.assets?.not_found_handling === "string" &&
		parsed.assets.not_found_handling
			? parsed.assets.not_found_handling
			: undefined;
	const htmlHandling =
		typeof parsed.assets?.html_handling === "string" &&
		parsed.assets.html_handling
			? parsed.assets.html_handling
			: undefined;
	return {
		name: parsed.name,
		compatibilityDate: parsed.compatibility_date,
		notFoundHandling,
		htmlHandling,
	};
}

async function readOptionalText(path: string): Promise<string | undefined> {
	try {
		return await readFile(path, "utf8");
	} catch {
		return undefined;
	}
}

function mimeType(path: string) {
	return (
		MIME_TYPES[extname(path).slice(1).toLowerCase()] ??
		"application/octet-stream"
	);
}

async function exists(path: string) {
	try {
		await stat(path);
		return true;
	} catch {
		return false;
	}
}
