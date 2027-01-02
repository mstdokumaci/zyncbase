import { test as bunTest } from "bun:test";
import * as fs from "node:fs";
import * as net from "node:net";
import * as path from "node:path";
import { format } from "node:util";
import { mintToken } from "@zyncbase/backend";

const DATA_DIR = "tests/e2e/data";
const ARTIFACT_DIR = "test-artifacts/e2e";
export const SERVER_BIN =
	process.env.ZYNCBASE_TEST_SERVER_BIN || "./zig-out/bin/zyncbase";
const VERBOSE =
	process.argv.includes("--verbose") ||
	process.env.ZYNCBASE_TEST_VERBOSE === "1";
const CAPTURE_LOGS =
	!VERBOSE &&
	(process.argv.includes("--capture-logs") ||
		process.env.ZYNCBASE_TEST_CAPTURE_LOGS === "1");
export const SANITIZER_RUN = process.env.ZYNCBASE_TEST_SANITIZER === "1";
const MAX_CAPTURED_LOG_LINES = 1000;
const originalConsoleLog = console.log.bind(console);
const capturedConsoleLogs: string[] = [];
const capturedServerLogs: string[] = [];

export const PRESENCE_E2E_JWT_SECRET = "e2e-presence-secret-at-least-32bytes";
/** `authentication.service.secret` of every JWT-enabled e2e server. */
export const E2E_SERVICE_SECRET = "e2e-service-secret-at-least-32bytes";

export function createTestJwt(
	secret: string,
	subject: string,
	extraClaims: Record<string, unknown> = {},
): string {
	return mintToken({
		secret,
		sub: subject,
		claims: extraClaims,
		ttlSeconds: 600,
	});
}

type RunningServer = {
	process: Bun.Subprocess;
	stdoutText: Promise<string>;
	stderrText: Promise<string>;
	configPath: string;
};

type CapturedProcessOutput = {
	stdout?: unknown;
	stderr?: unknown;
};

export type E2ETestContext = {
	artifactDir: string;
	dataDir: string;
	port: number;
	artifactPath: (...parts: string[]) => string;
	dataPath: (...parts: string[]) => string;
	schemaPath: (fileName: string) => string;
};

export type ServerOptions = {
	schemaPath: string;
	dataDir: string;
	configName?: string;
	authPath?: string;
	jwtSecret?: string;
	/** Override `server.idleTimeoutSeconds` (2-239). */
	idleTimeoutSeconds?: number;
	/** Override `security.maxQueryResponseSize` (bytes). */
	maxQueryResponseSize?: number;
	/** Override `security.maxMessagesPerSecond` for unthrottled harnesses. */
	maxMessagesPerSecond?: number;
	/** Override `security.maxConnections` for load tests. */
	maxConnections?: number;
	/** Override `security.maxConnectionsPerSubject`. */
	maxConnectionsPerSubject?: number;
	/** Override `security.allowedOrigins`. */
	allowedOrigins?: string[];
	/** Override `security.allowLocalhost`. */
	allowLocalhost?: boolean;
	/** Set `security.statsToken`; without it /stats and /metrics return 404. */
	statsToken?: string;
	/** Override `performance.*` values for stress scenarios. */
	performance?: Record<string, number>;
};

export type ServerHandle = {
	port: number;
	configPath: string;
	dataDir: string;
	process: Bun.Subprocess;
};

function captureLines(target: string[], text: string) {
	if (target.length > MAX_CAPTURED_LOG_LINES) return;
	for (const line of text.split(/\r?\n/)) {
		if (line.length === 0) continue;
		if (target.length < MAX_CAPTURED_LOG_LINES) {
			target.push(line);
		} else {
			target.push("... captured logs truncated ...");
			break;
		}
	}
}

function log(message: string) {
	const timeStr = new Date().toLocaleTimeString("en-GB", { hour12: false });
	originalConsoleLog(`[${timeStr}] ${message}`);
}

function status(message: string) {
	originalConsoleLog(message);
}

function decodeOutput(output: unknown): string {
	if (output == null) return "";
	if (typeof output === "string") return output;
	if (output instanceof Uint8Array) return new TextDecoder().decode(output);
	return String(output);
}

function countNewlines(text: string): number {
	let count = 0;
	for (const ch of text) {
		if (ch === "\n") count++;
	}
	return count;
}

async function readStream(
	stream: ReadableStream<Uint8Array> | null | undefined,
): Promise<string> {
	if (!stream) return "";
	const reader = stream.getReader();
	const decoder = new TextDecoder();
	const parts: string[] = [];
	let lineCount = 0;
	let truncated = false;
	try {
		while (true) {
			const { done, value } = await reader.read();
			if (done) break;
			if (truncated) continue;
			const text = decoder.decode(value, { stream: true });
			lineCount += countNewlines(text);
			parts.push(text);
			if (lineCount >= MAX_CAPTURED_LOG_LINES) {
				truncated = true;
				parts.push("... captured logs truncated ...\n");
			}
		}
		return parts.join("");
	} catch (err) {
		return `failed to read process output: ${String(err)}`;
	} finally {
		reader.releaseLock();
	}
}

async function collectServerLogs(server: RunningServer) {
	if (VERBOSE || (!CAPTURE_LOGS && !SANITIZER_RUN)) return;
	const [stdout, stderr] = await Promise.all([
		server.stdoutText,
		server.stderrText,
	]);
	if (stdout.trim().length > 0) {
		captureLines(
			capturedServerLogs,
			`--- server stdout (${server.configPath}) ---\n${stdout}`,
		);
	}
	if (stderr.trim().length > 0) {
		captureLines(
			capturedServerLogs,
			`--- server stderr (${server.configPath}) ---\n${stderr}`,
		);
	}
}

function clearCapturedLogs() {
	capturedConsoleLogs.length = 0;
	capturedServerLogs.length = 0;
}

function printCapturedLogs() {
	if (VERBOSE) return;

	if (capturedConsoleLogs.length > 0) {
		status("\n--- captured e2e console.log ---");
		for (const line of capturedConsoleLogs) status(line);
	}
	if (capturedServerLogs.length > 0) {
		status("\n--- captured server logs ---");
		for (const line of capturedServerLogs) status(line);
	}
	if (
		capturedConsoleLogs.length === 0 &&
		capturedServerLogs.length === 0 &&
		!CAPTURE_LOGS &&
		!SANITIZER_RUN
	) {
		status(
			"Suppressed logs were discarded. Re-run with ZYNCBASE_TEST_VERBOSE=1 or ZYNCBASE_TEST_CAPTURE_LOGS=1 to see them.",
		);
	}
}

function withConsoleCapture<T>(callback: () => Promise<T>): Promise<T> {
	if (VERBOSE) return callback();

	const previousLog = console.log;
	const previousWarn = console.warn;
	console.log = (...args: unknown[]) => {
		if (
			(CAPTURE_LOGS || SANITIZER_RUN) &&
			capturedConsoleLogs.length <= MAX_CAPTURED_LOG_LINES
		) {
			captureLines(capturedConsoleLogs, format(...args));
		}
	};
	console.warn = (...args: unknown[]) => {
		if (
			(CAPTURE_LOGS || SANITIZER_RUN) &&
			capturedConsoleLogs.length <= MAX_CAPTURED_LOG_LINES
		) {
			captureLines(capturedConsoleLogs, format(...args));
		}
	};

	return callback().finally(() => {
		console.log = previousLog;
		console.warn = previousWarn;
	});
}

function ensureDir(dir: string) {
	fs.mkdirSync(dir, { recursive: true });
}

function removeDir(dir: string) {
	if (fs.existsSync(dir)) {
		fs.rmSync(dir, { recursive: true, force: true });
	}
}

function isRuntimeSourceFile(fileName: string): boolean {
	if (
		fileName.endsWith("_test.zig") ||
		fileName.endsWith("_test_helpers.zig") ||
		fileName === "test_all.zig" ||
		fileName === "timed_test_runner.zig"
	) {
		return false;
	}

	return (
		fileName.endsWith(".zig") ||
		fileName.endsWith(".c") ||
		fileName.endsWith(".cpp") ||
		fileName.endsWith(".h")
	);
}

function scanSourceDir(d: string, latest: number): number {
	let currentLatest = latest;
	const entries = fs.readdirSync(d, { withFileTypes: true });
	for (const entry of entries) {
		const fullPath = path.join(d, entry.name);
		if (entry.isDirectory()) {
			currentLatest = scanSourceDir(fullPath, currentLatest);
		} else if (isRuntimeSourceFile(entry.name)) {
			const stats = fs.statSync(fullPath);
			if (stats.mtimeMs > currentLatest) {
				currentLatest = stats.mtimeMs;
			}
		}
	}
	return currentLatest;
}

function getLatestSourceTimestamp(dirs: string[]): number {
	let latest = 0;
	for (const dir of dirs) {
		const fullDir = path.resolve(dir);
		if (!fs.existsSync(fullDir)) continue;
		latest = scanSourceDir(fullDir, latest);
	}
	return latest;
}

function shouldBuildServer(): boolean {
	const forceBuild = process.argv.includes("--force-build");
	if (forceBuild) return true;

	const latestSource = getLatestSourceTimestamp(["src", "vendor"]);
	const binaryStats = fs.existsSync(SERVER_BIN)
		? fs.statSync(SERVER_BIN)
		: null;

	return !binaryStats || latestSource > binaryStats.mtimeMs;
}

function printBuildFailure(result: CapturedProcessOutput) {
	console.error("Build failed");
	if (VERBOSE) return;

	const stdout = decodeOutput(result.stdout);
	const stderr = decodeOutput(result.stderr);
	if (stdout.trim().length > 0) status(stdout);
	if (stderr.trim().length > 0) console.error(stderr);
}

function slugify(name: string): string {
	const slug = name
		.toLowerCase()
		.replace(/[^a-z0-9]+/g, "-")
		.replace(/^-+|-+$/g, "");
	return slug.length > 0 ? slug : "scenario";
}

async function getFreePort(): Promise<number> {
	return await new Promise((resolve, reject) => {
		const server = net.createServer();
		server.on("error", reject);
		server.listen(0, "127.0.0.1", () => {
			const address = server.address();
			if (typeof address !== "object" || address === null) {
				server.close(() => reject(new Error("Failed to allocate a free port")));
				return;
			}
			const port = address.port;
			server.close((err) => {
				if (err) reject(err);
				else resolve(port);
			});
		});
	});
}

async function waitForPort(
	port: number,
	retries = SANITIZER_RUN ? 300 : 50,
): Promise<void> {
	for (let i = 0; i < retries; i++) {
		try {
			await new Promise<void>((resolve, reject) => {
				const timeout = setTimeout(() => {
					reject(new Error("timeout"));
				}, 100);
				Bun.connect({
					hostname: "127.0.0.1",
					port,
					socket: {
						open(socket) {
							clearTimeout(timeout);
							socket.end();
							resolve();
						},
						data() {},
						error(_socket, err) {
							clearTimeout(timeout);
							reject(err);
						},
					},
				}).catch((err) => {
					clearTimeout(timeout);
					reject(err);
				});
			});
			return;
		} catch (_err) {
			await new Promise((resolve) => setTimeout(resolve, 100));
		}
	}
	throw new Error(`Timeout waiting for port ${port}`);
}

async function startServer(
	configPath: string,
	port: number,
): Promise<RunningServer> {
	const captureOutput = VERBOSE || CAPTURE_LOGS || SANITIZER_RUN;
	const serverProcess = Bun.spawn([SERVER_BIN, "--config", configPath], {
		stdio: VERBOSE
			? ["inherit", "inherit", "inherit"]
			: captureOutput
				? ["ignore", "pipe", "pipe"]
				: ["ignore", "ignore", "ignore"],
		cwd: process.cwd(),
	});
	const server: RunningServer = {
		process: serverProcess,
		stdoutText: captureOutput
			? readStream(serverProcess.stdout)
			: Promise.resolve(""),
		stderrText: captureOutput
			? readStream(serverProcess.stderr)
			: Promise.resolve(""),
		configPath,
	};
	try {
		await waitForPort(port);
		return server;
	} catch (err) {
		serverProcess.kill();
		await serverProcess.exited.catch(() => {});
		await collectServerLogs(server);
		throw err;
	}
}

function assertNoSanitizerOutput(
	code: number | null,
	stderr: string,
	label: string,
): void {
	if (stderr.includes("ThreadSanitizer") || code === 66) {
		throw new Error(
			`${label}: ThreadSanitizer failure (exit=${code}):\n${stderr}`,
		);
	}
}

async function stopServer(server: RunningServer) {
	server.process.kill();
	await server.process.exited.catch(() => {});
	await collectServerLogs(server);
	if (SANITIZER_RUN) {
		assertNoSanitizerOutput(
			server.process.exitCode,
			await server.stderrText,
			`server ${server.configPath}`,
		);
	}
}

export function buildServerIfNeeded() {
	if (SANITIZER_RUN || process.env.ZYNCBASE_TEST_SERVER_BIN) return;
	if (!shouldBuildServer()) {
		log("Server binary up to date, skipping build.");
		return;
	}

	log("Building ZyncBase server (ReleaseFast)...");
	const start = Date.now();
	const result = Bun.spawnSync(["zig", "build", "-Doptimize=ReleaseFast"], {
		stdio: VERBOSE
			? ["inherit", "inherit", "inherit"]
			: ["ignore", "pipe", "pipe"],
	});
	if (result.exitCode !== 0) {
		printBuildFailure(result);
		throw new Error("Failed to build ZyncBase server");
	}
	const duration = ((Date.now() - start) / 1000).toFixed(1);
	log(`Build finished in ${duration}s.`);
}

export function resetE2ERoots() {
	removeDir(DATA_DIR);
	removeDir(ARTIFACT_DIR);
	ensureDir(DATA_DIR);
	ensureDir(ARTIFACT_DIR);
}

export function cleanupE2EArtifacts() {
	removeDir(ARTIFACT_DIR);
}

export async function createE2ETestContext(
	name: string,
): Promise<E2ETestContext> {
	const slug = `${slugify(name)}-${crypto.randomUUID().slice(0, 8)}`;
	// Absolute: the server resolves relative config paths against the config's directory.
	const artifactDir = path.resolve(ARTIFACT_DIR, slug);
	const dataDir = path.resolve(DATA_DIR, slug);
	ensureDir(artifactDir);
	ensureDir(dataDir);
	const port = await getFreePort();

	return {
		artifactDir,
		dataDir,
		port,
		artifactPath: (...parts: string[]) => path.join(artifactDir, ...parts),
		dataPath: (...parts: string[]) => path.join(dataDir, ...parts),
		schemaPath: (fileName: string) => path.resolve("tests/e2e", fileName),
	};
}

/** Curated scenarios exercised under ThreadSanitizer; stress and slow tests excluded. */
const SANITIZER_E2E_TESTS = new Set([
	"bi-directional sync, batch operations, and error reporting",
	"conditional writes and atomic increments",
	"persistence survives server restart",
	"filtered subscriptions stay consistent",
	"subscribing to a non-namespaced collection sees changes from other namespaces",
	"actions: service workers, dispatchers, draining stop, errors, and authorization",
	"auth refresh with changed claims reconnects and re-authorizes",
	"Yjs provider syncs, chunks, snapshots, and cascades",
	"backup, verify, and restore",
	"schema migrations: refuse, scaffold, check, and apply at startup",
	"committed writes survive SIGKILL",
	"cross-reactor subscription churn converges under concurrent writes",
	"SIGTERM under active load drains and preserves committed writes",
	"slow consumer backpressure closes only the slow subscriber",
]);

/** Wraps bun:test's `test` to skip scenarios outside the sanitizer allowlist. */
export function test(name: string, fn: () => Promise<void>) {
	if (SANITIZER_RUN && !SANITIZER_E2E_TESTS.has(name)) {
		bunTest.skip(name, fn);
		return;
	}
	bunTest(name, fn);
}

export async function runE2ETest(
	name: string,
	callback: (ctx: E2ETestContext) => Promise<void>,
) {
	clearCapturedLogs();
	log(`--- ${name} ---`);
	const ctx = await createE2ETestContext(name);

	try {
		await withConsoleCapture(() => callback(ctx));
	} catch (err) {
		printCapturedLogs();
		throw err;
	}
}

export type CliResult = {
	code: number;
	stdout: string;
	stderr: string;
};

const CLI_TIMEOUT_MS = SANITIZER_RUN ? 120_000 : 30_000;

/** Runs a `zyncbase <command>` CLI invocation to completion. */
export function runCli(args: string[]): CliResult {
	const result = Bun.spawnSync([SERVER_BIN, ...args], {
		cwd: process.cwd(),
		timeout: CLI_TIMEOUT_MS,
	});
	const stderr = result.stderr.toString();
	if (SANITIZER_RUN) {
		assertNoSanitizerOutput(result.exitCode, stderr, `CLI ${args.join(" ")}`);
	}
	return {
		code: result.exitCode ?? -1,
		stdout: result.stdout.toString(),
		stderr,
	};
}

export function expectOk(result: CliResult, label: string): void {
	if (result.code !== 0) {
		throw new Error(
			`${label} failed with exit ${result.code}\n${result.stdout}\n${result.stderr}`,
		);
	}
}

const STARTUP_FAILURE_TIMEOUT_MS = SANITIZER_RUN ? 60_000 : 30_000;

/**
 * Starts the server and expects it to exit with an error before serving,
 * e.g. when the schema needs a migration. Returns its output.
 */
export async function startServerExpectFailure(
	ctx: E2ETestContext,
	options: ServerOptions,
): Promise<CliResult> {
	const configPath = writeServerConfig(ctx, options);
	log(`Starting server with ${options.schemaPath}, expecting it to refuse...`);
	const serverProcess = Bun.spawn([SERVER_BIN, "--config", configPath], {
		stdio: ["ignore", "pipe", "pipe"],
		cwd: process.cwd(),
	});
	const stdoutText = readStream(serverProcess.stdout);
	const stderrText = readStream(serverProcess.stderr);
	const timeout = setTimeout(
		() => serverProcess.kill(),
		STARTUP_FAILURE_TIMEOUT_MS,
	);
	const code = await serverProcess.exited.finally(() => clearTimeout(timeout));
	const result = { code, stdout: await stdoutText, stderr: await stderrText };
	if (SANITIZER_RUN) {
		assertNoSanitizerOutput(
			code,
			result.stderr,
			"expected-startup-failure server",
		);
	}
	if (code === 0 || serverProcess.signalCode !== null) {
		throw new Error(
			`server did not refuse to start (exit ${code}, signal ${serverProcess.signalCode})\n${result.stderr}`,
		);
	}
	return result;
}

/** Writes the server config for `options` and returns its path. */
export function writeServerConfig(
	ctx: E2ETestContext,
	options: ServerOptions,
): string {
	ensureDir(options.dataDir);
	const configPath = ctx.artifactPath(
		options.configName ?? "zyncbase-config.json",
	);

	const config: Record<string, unknown> = {
		server: {
			port: ctx.port,
			...(options.idleTimeoutSeconds !== undefined
				? { idleTimeoutSeconds: options.idleTimeoutSeconds }
				: {}),
		},
		dataDir: options.dataDir,
		schema: options.schemaPath,
		authentication: options.jwtSecret
			? {
					jwt: { secret: options.jwtSecret, algorithm: "HS256" },
					service: { secret: E2E_SERVICE_SECRET },
					// Identity mapping so tests can mint JWT claims that land in
					// `$session.<name>` (and thus ActionContext.claims).
					session: {
						claims: { role: "role", corr: "corr", tenant: "tenant" },
					},
					ticket: { secret: "e2e-test-ticket-secret-32-bytes!" },
				}
			: {
					anonymous: { enabled: true },
					ticket: { secret: "e2e-test-ticket-secret-32-bytes!" },
				},
	};
	if (options.authPath) {
		config.authorization = options.authPath;
	}
	const security: Record<string, number | boolean | string[] | string> = {};
	if (options.allowedOrigins !== undefined)
		security.allowedOrigins = options.allowedOrigins;
	if (options.allowLocalhost !== undefined)
		security.allowLocalhost = options.allowLocalhost;
	if (options.statsToken !== undefined)
		security.statsToken = options.statsToken;
	if (options.maxQueryResponseSize !== undefined)
		security.maxQueryResponseSize = options.maxQueryResponseSize;
	if (options.maxMessagesPerSecond !== undefined)
		security.maxMessagesPerSecond = options.maxMessagesPerSecond;
	if (options.maxConnections !== undefined)
		security.maxConnections = options.maxConnections;
	if (options.maxConnectionsPerSubject !== undefined)
		security.maxConnectionsPerSubject = options.maxConnectionsPerSubject;
	if (Object.keys(security).length > 0) config.security = security;
	if (options.performance) config.performance = options.performance;
	fs.writeFileSync(configPath, JSON.stringify(config));
	return configPath;
}

export async function withServer<T>(
	ctx: E2ETestContext,
	options: ServerOptions,
	callback: (server: ServerHandle) => Promise<T>,
): Promise<T> {
	const configPath = writeServerConfig(ctx, options);
	log(`Starting server with ${options.schemaPath} on port ${ctx.port}...`);
	const server = await startServer(configPath, ctx.port);
	try {
		return await callback({
			port: ctx.port,
			configPath,
			dataDir: options.dataDir,
			process: server.process,
		});
	} finally {
		await stopServer(server);
	}
}
