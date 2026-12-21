import { type ChildProcess, spawn, spawnSync } from "node:child_process";
import { randomBytes } from "node:crypto";
import { existsSync, type FSWatcher, watch as fsWatch } from "node:fs";
import { mkdir, mkdtemp, readFile, rm, writeFile } from "node:fs/promises";
import { connect } from "node:net";
import { networkInterfaces, tmpdir } from "node:os";
import { basename, dirname, join, resolve } from "node:path";
import { createInterface } from "node:readline";
import type { Readable } from "node:stream";
import { releaseBinary } from "./binary";

export interface TlsFiles {
	certFile: string;
	keyFile: string;
}

/**
 * The only changes `startZyncBase` makes to the config file. It also sets
 * `security.allowLocalhost: true`, appends the app origins to
 * `security.allowedOrigins`, and generates unset `${ZYNCBASE_*}` secrets.
 * Every override is printed at startup unless `quiet`.
 */
export interface ZyncBaseDevOverrides {
	/** Data directory, relative to the working directory. Defaults to `ZYNCBASE_DATA_DIR`. */
	dataDir?: string;
	/** Use a new temporary data directory and delete it on `stop()`. */
	ephemeral?: boolean;
	/** Remove the data directory before starting. */
	reset?: boolean;
	/**
	 * `server.port`; defaults to `ZYNCBASE_PORT`. `0` lets the server pick a
	 * free port; `runtime.databasePort` reports it. With `0`, a `warn` or
	 * `error` log level is raised to `info`, whose log line reports the port.
	 */
	databasePort?: number;
	/**
	 * Bind address for ZyncBase and the app; defaults to `HOST`. A wildcard or
	 * LAN address adds the matching LAN origins.
	 */
	host?: string;
}

export interface ZyncBaseRuntimeOptions {
	/**
	 * Path to `zyncbase-config.json`. Relative paths inside it resolve against
	 * its directory, as the server resolves them.
	 */
	config: string;
	overrides?: ZyncBaseDevOverrides;
	/** Application listener. ZyncBase does not start it. */
	port?: number;
	/**
	 * Browser origins of the application listener, also allowed by the
	 * server; defaults to `ORIGINS`.
	 */
	origins?: string[];
	/** Connect to an already running server instead of spawning one. */
	databaseUrl?: string;
	/**
	 * `false` ignores `PORT`, `HOST`, `ORIGINS` and `ZYNCBASE_*` from the
	 * shell, so a test does not pick up the developer's environment. Other
	 * `${NAME}` placeholders in the config still resolve from the shell. The
	 * binary variables (`ZYNCBASE_SERVER_BIN`, `ZYNCBASE_BINARY`,
	 * `ZYNCBASE_RELEASE_BASE_URL`, `ZYNCBASE_CACHE_DIR`) still apply.
	 */
	env?: boolean;
	/**
	 * Server executable. Defaults to `ZYNCBASE_SERVER_BIN` or
	 * `ZYNCBASE_BINARY`, then `zig-out/bin/zyncbase` in the working directory,
	 * then the release binary for this package version, downloaded on first use.
	 */
	serverBin?: string;
	/**
	 * Silences the server log and the override report. A server that fails to
	 * start still reports its last log lines in the thrown error.
	 */
	quiet?: boolean;
	/**
	 * A throwaway runtime for tests. Fills in, unless set: `env: false`,
	 * `quiet: true`, `overrides.databasePort: 0`, and `overrides.ephemeral:
	 * true` when there is no `overrides.dataDir`. Rejects `databaseUrl`.
	 */
	test?: boolean;
}

export interface ZyncBaseRuntime {
	readonly host: string;
	readonly port: number;
	readonly origins: readonly string[];
	readonly dataDir: string;
	readonly databaseHost: string;
	readonly databasePort: number;
	readonly databaseUrl: string;
	/**
	 * `authentication.jwt.secret` with placeholders resolved; signs tokens for
	 * `mintToken`. Reading it throws when the config has none or its
	 * placeholder is unset in this process.
	 */
	readonly jwtSecret: string;
	/**
	 * `authentication.service.secret`, for `mintServiceToken`/`serviceAuth`.
	 * Throws on read like `jwtSecret`.
	 */
	readonly serviceSecret: string;
	/**
	 * `security.statsToken` with placeholders resolved, for scraping `/stats`
	 * and `/metrics`. Throws on read like `jwtSecret`.
	 */
	readonly statsToken: string;
	/** The config's `server.tls`, resolved; an app listener can reuse it. */
	readonly tls: TlsFiles | undefined;
	/** Whether the runtime is quiet; an app can follow it for its own logs. */
	readonly quiet: boolean;
	/**
	 * The config ZyncBase started with: the file plus the dev overrides, with
	 * absolute paths and other placeholders unresolved. External runtimes
	 * return the file as read.
	 */
	readonly config: Readonly<Record<string, unknown>>;
	readonly external: boolean;
	/** Resolves when the spawned server exits. Never resolves for external URLs. */
	readonly exited: Promise<number>;
	/**
	 * Runs `callback` during `stop()`, before the database stops. Callbacks run
	 * newest first, so register resources in the order you create them.
	 */
	onStop(callback: () => void | Promise<void>): void;
	/**
	 * Runs the `onStop` callbacks, then stops the database. Every call returns
	 * the same shutdown, so a second call waits for the first.
	 */
	stop(): Promise<void>;
	/**
	 * On SIGINT or SIGTERM, stop every running runtime that called this, then
	 * exit with 0, or 1 if any stop failed. `stop()` drops the runtime, so
	 * runtimes started and stopped in one process never leave a handler behind.
	 */
	stopOnSignals(): void;
}

type JsonObject = Record<string, unknown>;
/** Reads a variable; `undefined` when it is unset. */
type Lookup = (name: string) => string | undefined;
type ConfigFile = Awaited<ReturnType<typeof readConfigFile>>;
type RuntimeSettings = ReturnType<typeof resolveRuntimeSettings>;
type ServerLog = ReturnType<typeof readLog>;

/** `authentication.<section>.secret` fields that get generated values. */
const SECRET_SECTIONS = ["jwt", "ticket", "service", "google"];
const PLACEHOLDERS = /\$\{([^}]*)\}/g;
const HAS_PLACEHOLDER = /\$\{[^}]*\}/;
/** Server log lines a failed quiet start reports. */
const LOG_TAIL_LINES = 20;
/** How long a failed quiet start waits for the rest of the server's log. */
const LOG_DRAIN_MS = 1_000;

function env(name: string): string | undefined {
	const value = process.env[name]?.trim();
	return value && value.length > 0 ? value : undefined;
}

function sleep(ms: number): Promise<void> {
	return new Promise((resolveSleep) => setTimeout(resolveSleep, ms));
}

/** `options.env === false` reads nothing, so tests ignore the developer's shell. */
function noEnv(): undefined {
	return undefined;
}

function isObject(value: unknown): value is JsonObject {
	return typeof value === "object" && value !== null && !Array.isArray(value);
}

function unique(values: string[]): string[] {
	return [...new Set(values)];
}

function portValue(
	value: unknown,
	fallback: number,
	name: string,
	min = 1,
): number {
	const port = typeof value === "string" ? Number(value) : (value ?? fallback);
	if (
		typeof port !== "number" ||
		!Number.isSafeInteger(port) ||
		port < min ||
		port > 65535
	) {
		throw new Error(`${name} must be a port between ${min} and 65535`);
	}
	return port;
}

function parseOrigins(value: string | undefined): string[] {
	if (!value) return [];
	return value
		.split(",")
		.map((entry) => entry.trim())
		.filter((entry) => entry.length > 0);
}

function validateOrigins(origins: string[]): string[] {
	for (const origin of origins) {
		const url = new URL(origin);
		if (url.protocol !== "http:" && url.protocol !== "https:") {
			throw new Error(`ORIGINS entry must be http(s): ${origin}`);
		}
	}
	return [...origins];
}

function readOrigins(
	value: string | undefined,
	port: number,
	scheme: string,
): string[] {
	const origins = parseOrigins(value);
	if (origins.length === 0) return [`${scheme}://localhost:${port}`];
	return validateOrigins(origins);
}

function connectHost(host: string): string {
	if (host === "0.0.0.0") return "127.0.0.1";
	if (host === "::" || host === "[::]") return "::1";
	return host;
}

function urlHost(host: string): string {
	if (host.startsWith("[")) return host;
	return host.includes(":") ? `[${host}]` : host;
}

function tlsHost(origins: string[], fallback: string): string {
	const origin = origins[0];
	if (!origin) return fallback;
	return new URL(origin).hostname;
}

function isWildcard(host: string): boolean {
	return host === "0.0.0.0" || host === "::" || host === "[::]";
}

function isLoopback(host: string): boolean {
	return (
		host === "localhost" ||
		host === "::1" ||
		host === "[::1]" ||
		host.startsWith("127.")
	);
}

/** Addresses another device can use to reach a listener bound to `host`. */
function lanHosts(host: string): string[] {
	if (isLoopback(host)) return [];
	if (!isWildcard(host)) return [host];
	// shortcut: IPv4 only; add global IPv6 addresses if LAN testing needs them.
	return Object.values(networkInterfaces())
		.flatMap((addresses) => addresses ?? [])
		.filter((address) => address.family === "IPv4" && !address.internal)
		.map((address) => address.address);
}

/**
 * `serverBin`, then `ZYNCBASE_SERVER_BIN` or `ZYNCBASE_BINARY`, then a repo
 * build, then the release binary. The variables are read even with
 * `env: false`, which skips the shell's runtime settings, not the binary.
 */
async function serverBinary(serverBin: string | undefined): Promise<string> {
	const configured =
		serverBin ?? env("ZYNCBASE_SERVER_BIN") ?? env("ZYNCBASE_BINARY");
	if (configured) return configured;
	const repoBinary = resolve("zig-out/bin/zyncbase");
	if (existsSync(repoBinary)) return repoBinary;
	return releaseBinary();
}

/** `test: true` fills in a throwaway runtime; options the caller sets win. */
function withTestDefaults(
	options: ZyncBaseRuntimeOptions,
): ZyncBaseRuntimeOptions {
	if (options?.test !== true) return options;
	if (options.databaseUrl !== undefined) {
		throw new Error("test: true starts its own server; remove databaseUrl");
	}
	const overrides = { ...options.overrides };
	overrides.databasePort ??= 0;
	if (overrides.dataDir === undefined) overrides.ephemeral ??= true;
	return {
		...options,
		overrides,
		env: options.env ?? false,
		quiet: options.quiet ?? true,
	};
}

async function readConfigFile(path: unknown) {
	if (typeof path !== "string" || path.length === 0) {
		throw new Error("config must be the path to zyncbase-config.json");
	}
	const configPath = resolve(path);
	let config: unknown;
	try {
		config = JSON.parse(await readFile(configPath, "utf8"));
	} catch (error) {
		throw new Error(
			`Cannot read config ${configPath}: ${(error as Error).message}`,
		);
	}
	if (!isObject(config)) {
		throw new Error(`Config ${configPath} must be a JSON object`);
	}
	return { configPath, configDir: dirname(configPath), config };
}

/** Mirrors the server: `${NAME}` takes the variable's value, or stays as written when unset. */
function substitute(value: string, lookup: Lookup): string {
	return value.replace(
		PLACEHOLDERS,
		(match, name: string) => lookup(name) ?? match,
	);
}

function configString(value: unknown, lookup: Lookup): string | undefined {
	return typeof value === "string" ? substitute(value, lookup) : undefined;
}

function authSection(config: JsonObject, name: string): JsonObject {
	const auth: JsonObject = isObject(config.authentication)
		? config.authentication
		: {};
	const section = auth[name];
	return isObject(section) ? section : {};
}

function securitySection(config: JsonObject): JsonObject {
	return isObject(config.security) ? config.security : {};
}

/**
 * Reads a secret when it is used, so an app that does not need it never fails.
 * A secret that still holds a placeholder is unknown to this process.
 */
function configFieldSecret(
	file: ConfigFile,
	fieldPath: string,
	raw: unknown,
	lookup: Lookup,
): () => string {
	const value = configString(raw, lookup);
	if (value !== undefined && !HAS_PLACEHOLDER.test(value)) return () => value;
	const problem =
		value === undefined
			? "is not set"
			: `is "${raw}", and that variable is unset in this process`;
	return () => {
		throw new Error(`${file.configPath}: ${fieldPath} ${problem}`);
	};
}

function configSecret(
	file: ConfigFile,
	name: string,
	lookup: Lookup,
): () => string {
	return configFieldSecret(
		file,
		`authentication.${name}.secret`,
		authSection(file.config, name).secret,
		lookup,
	);
}

/** Unset `${ZYNCBASE_*}` placeholders in secret fields get a random value. */
function generateSecrets(
	config: JsonObject,
	serverEnv: NodeJS.ProcessEnv,
): Record<string, string> {
	const generated: Record<string, string> = {};
	const generateFrom = (field: unknown) => {
		if (typeof field !== "string") return;
		for (const [, variable] of field.matchAll(PLACEHOLDERS)) {
			if (variable.startsWith("ZYNCBASE_") && !serverEnv[variable]) {
				generated[variable] ??= randomBytes(32).toString("hex");
			}
		}
	};
	for (const name of SECRET_SECTIONS) {
		generateFrom(authSection(config, name).secret);
	}
	generateFrom(securitySection(config).statsToken);
	return generated;
}

function configTls(
	server: JsonObject,
	configDir: string,
	lookup: Lookup,
): TlsFiles | undefined {
	const tls: JsonObject = isObject(server.tls) ? server.tls : {};
	const certFile = configString(tls.certFile, lookup);
	const keyFile = configString(tls.keyFile, lookup);
	if (!certFile || !keyFile) return undefined;
	return {
		certFile: resolve(configDir, certFile),
		keyFile: resolve(configDir, keyFile),
	};
}

/**
 * The environment the server substitutes placeholders from. `env: false`
 * drops the shell's `ZYNCBASE_*` values, so generated secrets replace them.
 */
function serverEnvironment(options: ZyncBaseRuntimeOptions): NodeJS.ProcessEnv {
	const serverEnv = { ...process.env };
	if (options.env === false) {
		for (const name of Object.keys(serverEnv)) {
			if (name.startsWith("ZYNCBASE_")) delete serverEnv[name];
		}
	}
	return serverEnv;
}

/** Undefined for an ephemeral runtime: its directory is created at start. */
function dataDirSetting(
	overrides: ZyncBaseDevOverrides,
	read: Lookup,
	file: ConfigFile,
	lookup: Lookup,
): { dataDir: string | undefined; dataDirOverridden: boolean } {
	if (overrides.ephemeral)
		return { dataDir: undefined, dataDirOverridden: true };
	const override = overrides.dataDir ?? read("ZYNCBASE_DATA_DIR");
	if (override !== undefined) {
		return { dataDir: resolve(override), dataDirOverridden: true };
	}
	const configured = configString(file.config.dataDir, lookup) ?? "./data";
	return {
		dataDir: resolve(file.configDir, configured),
		dataDirOverridden: false,
	};
}

function appSettings(
	options: ZyncBaseRuntimeOptions,
	overrides: ZyncBaseDevOverrides,
	read: Lookup,
	tls: TlsFiles | undefined,
) {
	const port = portValue(options.port ?? read("PORT"), 8080, "PORT");
	const hostOverride = overrides.host ?? read("HOST");
	const host = hostOverride ?? "127.0.0.1";
	const scheme = tls ? "https" : "http";
	const lanOrigins = lanHosts(host).map(
		(name) => `${scheme}://${urlHost(name)}:${port}`,
	);
	const origins = options.origins
		? validateOrigins(options.origins)
		: readOrigins(read("ORIGINS"), port, scheme);
	return {
		port,
		host,
		hostOverride,
		lanOrigins,
		origins: unique([...origins, ...lanOrigins]),
	};
}

function resolveRuntimeSettings(
	options: ZyncBaseRuntimeOptions,
	file: ConfigFile,
) {
	const read: Lookup = options.env === false ? noEnv : env;
	const overrides = options.overrides ?? {};
	if (overrides.ephemeral && overrides.dataDir !== undefined) {
		throw new Error("Pass either ephemeral or dataDir, not both");
	}
	const externalUrl = options.databaseUrl ?? read("ZYNCBASE_URL");
	if (overrides.ephemeral && externalUrl) {
		throw new Error(
			"ephemeral needs a spawned server, but databaseUrl or ZYNCBASE_URL points at an external one; pass env: false to ignore the shell",
		);
	}
	const serverEnv = serverEnvironment(options);
	const generated = externalUrl ? {} : generateSecrets(file.config, serverEnv);
	Object.assign(serverEnv, generated);
	const lookup: Lookup = (name) => serverEnv[name];
	const server: JsonObject = isObject(file.config.server)
		? file.config.server
		: {};
	const tls = configTls(server, file.configDir, lookup);
	const app = appSettings(options, overrides, read, tls);
	const portOverride = overrides.databasePort ?? read("ZYNCBASE_PORT");
	// 0 lets the server pick a free port and report it.
	const databasePort =
		portOverride === undefined
			? portValue(server.port, 3000, "server.port", 0)
			: portValue(portOverride, 3000, "databasePort", 0);
	return {
		...app,
		...dataDirSetting(overrides, read, file, lookup),
		name: basename(file.configDir),
		reset: overrides.reset === true,
		tls,
		databasePort,
		portOverridden: portOverride !== undefined,
		databaseHost:
			app.hostOverride ?? configString(server.host, lookup) ?? "0.0.0.0",
		jwtSecret: configSecret(file, "jwt", lookup),
		serviceSecret: configSecret(file, "service", lookup),
		statsToken: configFieldSecret(
			file,
			"security.statsToken",
			securitySection(file.config).statsToken,
			lookup,
		),
		externalUrl,
		quiet: options.quiet ?? read("ZYNCBASE_QUIET") === "1",
		serverBin: options.serverBin,
		lookup,
		serverEnv,
		generated,
	};
}

/** Copies `config[key]` so the overrides leave the parsed file untouched. */
function section(config: JsonObject, key: string): JsonObject {
	const value = config[key] ?? {};
	if (!isObject(value)) {
		throw new Error(`"${key}" in the config must be an object`);
	}
	const copy = { ...value };
	config[key] = copy;
	return copy;
}

function dataDirNote(
	settings: RuntimeSettings,
	ephemeral: boolean,
): string | undefined {
	if (ephemeral) return `dataDir: ${settings.dataDir} (ephemeral)`;
	if (settings.reset) return `dataDir: ${settings.dataDir} (reset)`;
	if (settings.dataDirOverridden) return `dataDir: ${settings.dataDir}`;
	return undefined;
}

/**
 * The server resolves relative paths against its config file's directory,
 * and the written copy lives elsewhere, so every path, defaults included, is
 * made absolute against the original file. Placeholders in paths resolve here.
 */
function pinPaths(
	config: JsonObject,
	settings: RuntimeSettings,
	file: ConfigFile,
): void {
	const pin = (value: unknown) =>
		typeof value === "string" && value.length > 0
			? resolve(file.configDir, substitute(value, settings.lookup))
			: value;
	config.dataDir = settings.dataDir;
	const defaultSchema = join(file.configDir, "schema.json");
	// Without schema.json the server falls back to its implicit schema.
	if (config.schema == null && existsSync(defaultSchema)) {
		config.schema = defaultSchema;
	} else {
		config.schema = pin(config.schema);
	}
	config.authorization = pin(config.authorization);
	const migrations = section(config, "migrations");
	if (migrations.dir != null) migrations.dir = pin(migrations.dir);
	else if (isObject(config.schema)) {
		migrations.dir = join(file.configDir, "migrations");
	}
	if (settings.tls) section(config, "server").tls = settings.tls;
}

/**
 * The dev overrides, and nothing else: data dir, database port and host,
 * `allowLocalhost`, app origins. Placeholders outside paths stay for the
 * server to resolve.
 */
function applyOverrides(
	source: JsonObject,
	settings: RuntimeSettings,
	file: ConfigFile,
	ephemeral: boolean,
): { config: JsonObject; notes: string[] } {
	const config = { ...source };
	// Before `section` below: it copies `server`, which pinning also writes.
	pinPaths(config, settings, file);
	const server = section(config, "server");
	const security = section(config, "security");
	const notes = [dataDirNote(settings, ephemeral)];
	if (settings.portOverridden) {
		server.port = settings.databasePort;
		notes.push(`server.port: ${settings.databasePort}`);
	}
	if (settings.hostOverride !== undefined) {
		server.host = settings.hostOverride;
		notes.push(`server.host: ${settings.hostOverride}`);
	}
	security.allowLocalhost = true;
	notes.push("security.allowLocalhost: true");
	// The app's pages open the WebSocket, so the server must allow every origin the app serves.
	const allowed = security.allowedOrigins ?? [];
	if (Array.isArray(allowed)) {
		const added = settings.origins.filter(
			(origin) => !allowed.includes(origin),
		);
		if (added.length > 0) {
			security.allowedOrigins = [...allowed, ...added];
			notes.push(`security.allowedOrigins: + ${added.join(", ")}`);
		}
	}
	// An assigned port is read from the server's info-level `Listening on` line.
	if (settings.databasePort === 0) {
		const logging = section(config, "logging");
		const level = configString(logging.level, settings.lookup);
		if (level === "warn" || level === "error") {
			logging.level = "info";
			notes.push("logging.level: info (to read the assigned port)");
		}
	}
	const generated = Object.keys(settings.generated);
	if (generated.length > 0) notes.push(`generated: ${generated.join(", ")}`);
	return { config, notes: notes.filter((note) => note !== undefined) };
}

async function waitForPort(
	host: string,
	port: number,
	child: ChildProcess,
	getSpawnError: () => Error | undefined,
	timeoutMs: number,
): Promise<void> {
	const deadline = Date.now() + timeoutMs;
	while (Date.now() < deadline) {
		const spawnError = getSpawnError();
		if (spawnError) throw spawnError;
		if (child.exitCode !== null) {
			throw new Error(`ZyncBase exited with code ${child.exitCode}`);
		}
		const open = await new Promise<boolean>((resolveOpen) => {
			const socket = connect({ host, port });
			socket.setTimeout(250);
			socket.once("connect", () => {
				socket.destroy();
				resolveOpen(true);
			});
			socket.once("error", () => resolveOpen(false));
			socket.once("timeout", () => {
				socket.destroy();
				resolveOpen(false);
			});
		});
		if (open) return;
		await sleep(100);
	}
	throw new Error(`ZyncBase did not accept connections on ${host}:${port}`);
}

function databaseUrlFor(
	settings: RuntimeSettings,
	waitHost: string,
	port: number,
): string {
	return settings.tls
		? `wss://${urlHost(tlsHost(settings.origins, waitHost))}:${port}/ws`
		: `ws://${urlHost(waitHost)}:${port}/ws`;
}

/** Runs every step even when one fails, then reports the failures. */
async function runEach(steps: Array<() => unknown>): Promise<void> {
	const errors: unknown[] = [];
	for (const step of steps) {
		try {
			await step();
		} catch (error) {
			errors.push(error);
		}
	}
	if (errors.length === 1) throw errors[0];
	if (errors.length > 1) {
		throw new AggregateError(errors, "ZyncBase runtime stop failed");
	}
}

// The `stop` of every running runtime that called stopOnSignals. One listener
// pair serves them all, so a signal stops each of them before the exit.
const signalStops = new Set<() => Promise<void>>();
let signalShutdown: Promise<void> | undefined;

function onRuntimeSignal(): void {
	signalShutdown ??= Promise.allSettled(
		[...signalStops].map((stop) => stop()),
	).then((results) => {
		let failed = false;
		for (const result of results) {
			if (result.status === "fulfilled") continue;
			failed = true;
			console.error(result.reason);
		}
		process.exit(failed ? 1 : 0);
	});
}

function watchSignals(stop: () => Promise<void>): void {
	if (signalStops.size === 0 && !signalShutdown) {
		// `on`, not `once`: a repeated signal must keep waiting instead of
		// falling back to the default handler and orphaning the database.
		process.on("SIGINT", onRuntimeSignal);
		process.on("SIGTERM", onRuntimeSignal);
	}
	signalStops.add(stop);
}

function unwatchSignals(stop: () => Promise<void>): void {
	if (!signalStops.delete(stop) || signalStops.size > 0) return;
	// A signal shutdown keeps the listeners until it exits, for the same reason.
	if (signalShutdown) return;
	process.off("SIGINT", onRuntimeSignal);
	process.off("SIGTERM", onRuntimeSignal);
}

/**
 * Adds the shared shutdown to a runtime: `onStop` callbacks run newest first,
 * then the database stops. Every `stop()` call waits for the same shutdown.
 */
function withLifecycle<T extends object>(
	runtime: T,
	stopDatabase: () => Promise<void>,
): T & Pick<ZyncBaseRuntime, "onStop" | "stop" | "stopOnSignals"> {
	const callbacks: Array<() => void | Promise<void>> = [];
	let stopping: Promise<void> | undefined;
	const stop = () => {
		if (stopping) return stopping;
		const steps = [...callbacks].reverse().concat(stopDatabase);
		// Assign the shared promise before a callback can call stop() again.
		stopping = Promise.resolve()
			.then(() => runEach(steps))
			.finally(() => unwatchSignals(stop));
		return stopping;
	};
	// Assigned onto the runtime, not spread: spreading would call the secret getters.
	return Object.assign(runtime, {
		onStop(callback: () => void | Promise<void>) {
			callbacks.push(callback);
		},
		stop,
		stopOnSignals() {
			// A stopping runtime would leave a listener behind for nothing.
			if (!stopping) watchSignals(stop);
		},
	});
}

function runtimeFields<F extends object>(settings: RuntimeSettings, fields: F) {
	return Object.assign(
		{
			host: settings.host,
			port: settings.port,
			origins: settings.origins,
			get jwtSecret() {
				return settings.jwtSecret();
			},
			get serviceSecret() {
				return settings.serviceSecret();
			},
			get statsToken() {
				return settings.statsToken();
			},
			tls: settings.tls,
			quiet: settings.quiet,
		},
		fields,
	);
}

function externalRuntime(
	settings: RuntimeSettings,
	file: ConfigFile,
	externalUrl: string,
): ZyncBaseRuntime {
	const parsed = new URL(externalUrl);
	const databasePort =
		parsed.port.length > 0
			? Number(parsed.port)
			: parsed.protocol === "wss:"
				? 443
				: 80;
	return withLifecycle(
		runtimeFields(settings, {
			// Only an ephemeral runtime leaves it unset, and that rejects an external server.
			dataDir: settings.dataDir as string,
			databaseHost: parsed.hostname,
			databasePort,
			databaseUrl: externalUrl,
			config: file.config,
			external: true,
			exited: new Promise<number>(() => {}),
		}),
		async () => {},
	);
}

/**
 * Reads the server's piped log for its whole life, so the pipe never fills:
 * forwards it unless quiet, keeps the last lines for a failed start, and
 * resolves `port` from the `Listening on` line a port-0 server logs.
 */
function readLog(stderr: Readable, quiet: boolean) {
	const lines = createInterface({ input: stderr });
	const recent: string[] = [];
	const closed = new Promise<void>((resolveClosed) =>
		lines.once("close", resolveClosed),
	);
	const port = new Promise<number>((resolvePort, reject) => {
		lines.on("line", (line) => {
			if (!quiet) process.stderr.write(`${line}\n`);
			recent.push(line);
			if (recent.length > LOG_TAIL_LINES) recent.shift();
			const match = /Listening on \S+:(\d+)/.exec(line);
			if (match) resolvePort(Number(match[1]));
		});
		void closed.then(() =>
			reject(new Error("ZyncBase exited before it reported its port")),
		);
	});
	// A fixed-port server never awaits `port`; its rejection is not an error.
	port.catch(() => {});
	return { port, recent, closed };
}

/** Quiet drops the server's log, so a failed start carries its last lines. */
async function startupError(
	error: unknown,
	log: ServerLog | undefined,
	quiet: boolean,
	spawnError: Error | undefined,
): Promise<unknown> {
	// A binary that never started has no log, and its pipe may never close.
	if (!quiet || !log || spawnError) return error;
	// A descendant can hold stderr open after the server exits; report what arrived.
	let timer: ReturnType<typeof setTimeout> | undefined;
	await Promise.race([
		log.closed,
		new Promise((resolveDeadline) => {
			timer = setTimeout(resolveDeadline, LOG_DRAIN_MS);
		}),
	]);
	clearTimeout(timer);
	if (log.recent.length === 0) return error;
	return new Error(
		`${(error as Error).message}. Server log:\n${log.recent.join("\n")}`,
		{ cause: error },
	);
}

async function waitForBoundPort(
	port: Promise<number>,
	exited: Promise<number>,
	getSpawnError: () => Error | undefined,
	timeoutMs: number,
): Promise<number> {
	let timer: ReturnType<typeof setTimeout> | undefined;
	try {
		return await Promise.race([
			port,
			// Not the pipe: a failed spawn or a descendant can keep it open.
			exited.then((code): never => {
				throw (
					getSpawnError() ??
					new Error(
						`ZyncBase exited with code ${code} before it reported its port`,
					)
				);
			}),
			new Promise<never>((_, reject) => {
				timer = setTimeout(
					() => reject(new Error("ZyncBase did not report its port")),
					timeoutMs,
				);
			}),
		]);
	} catch (error) {
		throw getSpawnError() ?? error;
	} finally {
		clearTimeout(timer);
	}
}

function createStop(
	child: ChildProcess,
	exited: Promise<number>,
	runtimeDir: string,
): () => Promise<void> {
	return async () => {
		if (child.exitCode === null) child.kill("SIGINT");
		let killTimer: ReturnType<typeof setTimeout> | undefined;
		const stopped = await Promise.race([
			exited.then(() => true),
			new Promise<boolean>((resolveStop) => {
				killTimer = setTimeout(() => resolveStop(false), 5_000);
			}),
		]);
		clearTimeout(killTimer);
		if (!stopped && child.exitCode === null) child.kill("SIGKILL");
		await exited.catch(() => {});
		await rm(runtimeDir, { recursive: true, force: true }).catch(() => {});
	};
}

function tempDirName(name: string, kind: string): string {
	return join(
		tmpdir(),
		`zyncbase-${name.replace(/[^a-z0-9-]+/gi, "-")}-${kind}`,
	);
}

async function spawnServer(
	serverBin: string,
	settings: RuntimeSettings,
	config: JsonObject,
): Promise<{ child: ChildProcess; runtimeDir: string }> {
	const runtimeDir = await mkdtemp(tempDirName(settings.name, ""));
	const configPath = join(runtimeDir, "config.json");
	await writeFile(configPath, JSON.stringify(config), { mode: 0o600 });
	const output = settings.quiet ? "ignore" : "inherit";
	try {
		const child = spawn(serverBin, ["--config", configPath], {
			env: settings.serverEnv,
			// The log goes to stderr; the banner goes to stdout. Always pipe the
			// log so a failed start can carry its tail; readLog echoes it unless quiet.
			stdio: [output, output, "pipe"],
			detached: process.platform !== "win32",
		});
		return { child, runtimeDir };
	} catch (error) {
		await rm(runtimeDir, { recursive: true, force: true }).catch(() => {});
		throw error;
	}
}

/** Creates the data directory; an ephemeral runtime gets a new temporary one. */
async function prepareDataDir(
	settings: RuntimeSettings,
): Promise<{ dataDir: string; ephemeral: boolean }> {
	if (settings.dataDir === undefined) {
		const dataDir = await mkdtemp(tempDirName(settings.name, "data-"));
		return { dataDir, ephemeral: true };
	}
	if (settings.reset) {
		await rm(settings.dataDir, { recursive: true, force: true });
	}
	await mkdir(settings.dataDir, { recursive: true });
	return { dataDir: settings.dataDir, ephemeral: false };
}

async function spawnedRuntime(
	settings: RuntimeSettings,
	file: ConfigFile,
): Promise<ZyncBaseRuntime> {
	// Before the data dir: a failed download leaves nothing to clean up.
	const serverBin = await serverBinary(settings.serverBin);
	const { dataDir, ephemeral } = await prepareDataDir(settings);
	settings.dataDir = dataDir;
	const removeEphemeral = async () => {
		if (ephemeral) await rm(dataDir, { recursive: true, force: true });
	};
	const assignedPort = settings.databasePort === 0;
	let config: JsonObject;
	let child: ChildProcess;
	let runtimeDir: string;
	try {
		let notes: string[];
		({ config, notes } = applyOverrides(
			file.config,
			settings,
			file,
			ephemeral,
		));
		if (!settings.quiet) {
			console.error(
				`zyncbase dev: ${file.configPath} with dev overrides:\n${notes.map((note) => `  ${note}`).join("\n")}`,
			);
		}
		// The log is piped to read an assigned port and to keep a failed start's tail.
		({ child, runtimeDir } = await spawnServer(serverBin, settings, config));
	} catch (error) {
		await removeEphemeral();
		throw error;
	}

	let spawnError: Error | undefined;
	child.once("error", (error) => {
		spawnError = error;
	});
	const log = child.stderr ? readLog(child.stderr, settings.quiet) : undefined;
	const exited = new Promise<number>((resolveExit) => {
		child.once("exit", (code) => resolveExit(code ?? 1));
		child.once("error", () => resolveExit(1));
	});
	const stopProcess = createStop(child, exited, runtimeDir);
	const stopDatabase = async () => {
		await stopProcess();
		await removeEphemeral();
	};
	const waitHost = connectHost(settings.databaseHost);
	try {
		// An assigned port always pipes the log, so `log` is set.
		if (assignedPort && log) {
			settings.databasePort = await waitForBoundPort(
				log.port,
				exited,
				() => spawnError,
				30_000,
			);
			section(config, "server").port = settings.databasePort;
		}
		await waitForPort(
			waitHost,
			settings.databasePort,
			child,
			() => spawnError,
			30_000,
		);
	} catch (error) {
		await stopDatabase().catch(() => {});
		const failed = await startupError(error, log, settings.quiet, spawnError);
		if (log === undefined || log.recent.length === 0) throw failed;
		// Keep the tail on the error itself: hint detection must not depend on
		// whether quiet mode appended it to the message.
		const carried =
			failed instanceof Error ? failed : new Error(String(failed));
		(carried as ServerLogError).serverLog = [...log.recent];
		throw carried;
	}

	return withLifecycle(
		runtimeFields(settings, {
			dataDir,
			databaseHost: settings.databaseHost,
			databasePort: settings.databasePort,
			databaseUrl: databaseUrlFor(settings, waitHost, settings.databasePort),
			config,
			external: false,
			exited,
		}),
		stopDatabase,
	);
}

/** Also returns what `zyncbase dev` passes to its commands. */
async function startRuntime(input: ZyncBaseRuntimeOptions) {
	const options = withTestDefaults(input);
	const file = await readConfigFile(options?.config);
	const settings = resolveRuntimeSettings(options, file);
	const runtime = settings.externalUrl
		? externalRuntime(settings, file, settings.externalUrl)
		: await spawnedRuntime(settings, file);
	return {
		runtime,
		generated: settings.generated,
		lanOrigins: settings.lanOrigins,
	};
}

/**
 * Starts a local ZyncBase from a config file for development and tests.
 * Production runs the server binary or container with the same file.
 */
export async function startZyncBase(
	options: ZyncBaseRuntimeOptions,
): Promise<ZyncBaseRuntime> {
	return (await startRuntime(options)).runtime;
}

const DEV_USAGE = `Usage:
  zyncbase dev --config <file> [options]

Options:
  --config <file>     zyncbase-config.json to run (required)
  --reset             remove the config's data directory first
  --ephemeral         use a temporary data directory, deleted on exit
  --db-port <port>    override server.port (0 picks a free port)
  --host <host>       bind address for ZyncBase and the app; 0.0.0.0 adds LAN origins
  --run <command>     run a shell command once ZyncBase is ready; repeatable
  --watch             restart ZyncBase when its config, schema, authorization, migrations, or TLS files change
`;

const DEV_VALUE_FLAGS = new Set(["--config", "--db-port", "--host", "--run"]);

interface DevFlags {
	run: string[];
	reset?: true;
	ephemeral?: true;
	watch?: true;
	config?: string;
	"db-port"?: string;
	host?: string;
}

function parseDevArgs(args: string[]): DevFlags {
	const flags: DevFlags = { run: [] };
	for (let index = 0; index < args.length; index++) {
		const arg = args[index];
		if (arg === "--reset" || arg === "--ephemeral" || arg === "--watch") {
			if (arg === "--reset") flags.reset = true;
			else if (arg === "--ephemeral") flags.ephemeral = true;
			else flags.watch = true;
			continue;
		}
		if (!DEV_VALUE_FLAGS.has(arg)) {
			throw new Error(`Unexpected argument: ${arg}\n\n${DEV_USAGE}`);
		}
		const value = args[++index];
		if (value === undefined) throw new Error(`Missing value for ${arg}`);
		if (arg === "--run") flags.run.push(value);
		else flags[arg.slice(2) as "config" | "db-port" | "host"] = value;
	}
	return flags;
}

/** Command groups found gone; their id may be reused, so they are not signalled again. */
const goneGroups = new WeakSet<ChildProcess>();

function killProcess(child: ChildProcess, signal: NodeJS.Signals): void {
	if (!child.pid) return;
	// Signalled even after the shell exits: what it started can outlive it.
	if (process.platform !== "win32" && !goneGroups.has(child)) {
		try {
			process.kill(-child.pid, signal);
			return;
		} catch {
			// ESRCH: the group is empty. EPERM: the id now belongs to someone else.
			goneGroups.add(child);
		}
	}
	if (child.exitCode !== null || child.signalCode !== null) return;
	child.kill(signal);
}

function commandEnv(
	runtime: ZyncBaseRuntime,
	generated: Record<string, string>,
): NodeJS.ProcessEnv {
	return {
		...process.env,
		...generated,
		PORT: String(runtime.port),
		HOST: runtime.host,
		ORIGINS: runtime.origins.join(","),
		ZYNCBASE_PORT: String(runtime.databasePort),
		ZYNCBASE_DATA_DIR: runtime.dataDir,
		ZYNCBASE_URL: runtime.databaseUrl,
	};
}

function startCommand(command: string, commandEnvironment: NodeJS.ProcessEnv) {
	// Own process group, so a stop reaches the shell and everything it started.
	const child = spawn(command, {
		shell: true,
		stdio: "inherit",
		env: commandEnvironment,
		detached: process.platform !== "win32",
	});
	const exited = new Promise<number | null>((resolveExit) => {
		child.once("exit", (code) => resolveExit(code));
		child.once("error", (error) => {
			console.error(
				`zyncbase dev: failed to start ${command}: ${error.message}`,
			);
			resolveExit(1);
		});
	});
	return { child, exited, command };
}

/**
 * Runs `work` with SIGINT and SIGTERM handled by `onSignal`. The handlers stay
 * until `work` finishes, so a repeated signal never falls back to the default
 * handler and skips ZyncBase's shutdown and cleanup.
 */
async function withSignals<T>(
	onSignal: (signal: NodeJS.Signals) => void,
	work: () => Promise<T>,
): Promise<T> {
	const onSigint = () => onSignal("SIGINT");
	const onSigterm = () => onSignal("SIGTERM");
	process.on("SIGINT", onSigint);
	process.on("SIGTERM", onSigterm);
	try {
		return await work();
	} finally {
		process.off("SIGINT", onSigint);
		process.off("SIGTERM", onSigterm);
	}
}

/** Resolves with the exit code once ZyncBase stops after a signal or a crash. */
async function waitForSignal(runtime: ZyncBaseRuntime): Promise<number> {
	console.log("Press Ctrl+C to stop.");
	const signalled = Promise.withResolvers<null>();
	return withSignals(
		() => signalled.resolve(null),
		async () => {
			const crashCode = await Promise.race([signalled.promise, runtime.exited]);
			if (crashCode !== null) {
				console.error(`ZyncBase exited with code ${crashCode}`);
			}
			await runtime.stop();
			return crashCode === null ? 0 : 1;
		},
	);
}

/** How long a --run command may take to exit after SIGINT before SIGKILL. */
const COMMAND_STOP_GRACE_MS = 5_000;

/** Best-effort process tree for a command that ignored SIGINT. */
function reportStuckCommand({ child, command }: CommandHandle): void {
	const lines = [
		`zyncbase dev: command did not stop after SIGINT; killing pid ${child.pid}: ${command}`,
	];
	try {
		const tree = spawnSync("ps", ["-axo", "pid,ppid,pgid,command"], {
			encoding: "utf8",
		});
		const group = String(child.pid);
		for (const line of (tree.stdout ?? "").split("\n")) {
			const columns = line.trim().split(/\s+/);
			if (columns[2] === group) lines.push(`  ${line.trim()}`);
		}
	} catch {
		// ps is unavailable on some platforms; the pid and command still help.
	}
	process.stderr.write(`${lines.join("\n")}\n`);
}

/**
 * Awaits `stopped` for at most the grace after `stopStarted`, then reports and
 * SIGKILLs commands that are still alive. `stopped` is awaited again so no
 * child is abandoned.
 */
async function stopCommands(
	commands: CommandHandle[],
	stopped: Promise<unknown>,
	stopStarted: Promise<unknown> = Promise.resolve(),
): Promise<void> {
	await stopStarted;
	let timer: ReturnType<typeof setTimeout> | undefined;
	const expired = await Promise.race([
		stopped.then(() => false),
		new Promise<boolean>((resolveExpired) => {
			timer = setTimeout(() => resolveExpired(true), COMMAND_STOP_GRACE_MS);
		}),
	]);
	clearTimeout(timer);
	if (!expired) return;
	for (const handle of commands) {
		if (handle.child.exitCode !== null || handle.child.signalCode !== null) {
			continue;
		}
		reportStuckCommand(handle);
		killProcess(handle.child, "SIGKILL");
	}
	await stopped;
}

/**
 * The first command to exit stops the others and sets the exit code. After a
 * signal, a command that fails its shutdown sets it; after a ZyncBase crash it
 * is 1. A second signal kills commands that ignore the first.
 */
async function runCommands(
	commands: string[],
	commandEnvironment: NodeJS.ProcessEnv,
	runtime: ZyncBaseRuntime,
): Promise<number> {
	// Why the commands are stopping.
	let reason: "command" | "signal" | "database" | undefined;
	let code = 0;
	const children = commands.map((command) =>
		startCommand(command, commandEnvironment),
	);
	// Resolves when the first stop signal is sent, so the grace starts then.
	const stopRequested = Promise.withResolvers<void>();
	const stopAll = (why: typeof reason, signal: NodeJS.Signals) => {
		reason = why;
		for (const { child } of children) killProcess(child, signal);
		stopRequested.resolve();
	};
	const onSignal = (signal: NodeJS.Signals) => {
		if (reason === undefined) stopAll("signal", signal);
		else for (const { child } of children) killProcess(child, "SIGKILL");
	};
	return withSignals(onSignal, async () => {
		void runtime.exited.then((exitCode) => {
			if (reason !== undefined) return;
			console.error(`ZyncBase exited with code ${exitCode}`);
			code = 1;
			stopAll("database", "SIGINT");
		});
		await stopCommands(
			children,
			Promise.all(
				children.map(({ exited }) =>
					exited.then((exitCode) => {
						if (reason === undefined) {
							code = exitCode ?? 1;
							stopAll("command", "SIGINT");
						} else if (reason === "signal" && code === 0 && exitCode) {
							code = exitCode;
						}
					}),
				),
			),
			stopRequested.promise,
		);
		await runtime.stop();
		return code;
	});
}

// ─── Watching for config changes ─────────────────────────────────────────────

/** Files and directories whose changes alter what the server does. */
export interface WatchTargets {
	files: string[];
	dirs: string[];
}

/**
 * Derives the watch set from the config the server runs with: the config file
 * itself, schema and authorization files, the migrations directory, and TLS
 * files. The data directory is deliberately excluded: server writes would
 * restart it forever.
 */
export function watchTargets(
	configPath: string,
	config: Readonly<Record<string, unknown>>,
): WatchTargets {
	const files = new Set<string>([resolve(configPath)]);
	const dirs = new Set<string>();
	const addFile = (value: unknown): void => {
		if (typeof value === "string" && value.length > 0) {
			files.add(resolve(value));
		}
	};
	addFile(config.schema);
	addFile(config.authorization);
	const migrations = isObject(config.migrations) ? config.migrations : {};
	if (typeof migrations.dir === "string" && migrations.dir.length > 0) {
		dirs.add(resolve(migrations.dir));
	} else if (typeof config.schema === "string") {
		dirs.add(join(dirname(resolve(config.schema)), "migrations"));
	}
	const server = isObject(config.server) ? config.server : {};
	const tls = isObject(server.tls) ? server.tls : {};
	addFile(tls.certFile);
	addFile(tls.keyFile);
	return { files: [...files], dirs: [...dirs] };
}

interface WatchedInputs {
	close(): void;
}

/** Watches files by directory + basename, so rename-saves are seen. */
function watchInputs(
	targets: WatchTargets,
	onChange: () => void,
): WatchedInputs {
	const watchers: FSWatcher[] = [];
	const keys = new Set<string>();
	const watchDir = (
		dir: string,
		filter?: string,
		onEvent?: () => void,
		recursive = false,
	): void => {
		const key = `${dir}\u0000${filter ?? ""}\u0000${recursive}`;
		if (keys.has(key)) return;
		try {
			const watcher = fsWatch(dir, { recursive }, (_event, filename) => {
				if (filter !== undefined && filename !== null && filename !== filter) {
					return;
				}
				onEvent?.();
				onChange();
			});
			watcher.on("error", () => {});
			watchers.push(watcher);
			keys.add(key);
		} catch (error) {
			// Recursive watching is platform-dependent; the top level still works.
			if (recursive) {
				watchDir(dir, filter, onEvent, false);
				return;
			}
			console.error(
				`zyncbase dev: cannot watch ${dir}: ${(error as Error).message}`,
			);
		}
	};

	for (const file of targets.files) watchDir(dirname(file), basename(file));
	for (const dir of targets.dirs) {
		if (existsSync(dir)) {
			watchDir(dir, undefined, undefined, true);
			continue;
		}
		// The directory may be created later; switch to its contents then.
		const parent = dirname(dir);
		const name = basename(dir);
		watchDir(parent, name, () => {
			if (existsSync(dir)) watchDir(dir, undefined, undefined, true);
		});
	}
	return {
		close: () => {
			for (const watcher of watchers) watcher.close();
		},
	};
}

interface Signal {
	promise(): Promise<void>;
	trigger(): void;
	reset(): void;
}

/** A re-armable one-shot signal for the watch loop. */
function createSignal(): Signal {
	let pending = Promise.withResolvers<void>();
	return {
		promise: () => pending.promise,
		trigger: () => pending.resolve(),
		reset: () => {
			pending = Promise.withResolvers();
		},
	};
}

/** Startup failures that mean the stored schema no longer matches. */
const MIGRATION_ERROR =
	/MigrationRequired|MajorVersionBumpRequired|SchemaDriftDetected|SchemaVersionDowngrade|AppliedMigrationModified|MigrationOutOfOrder|MigrationBaseMismatch/i;

/** A startup error carrying the server's recent log lines. */
interface ServerLogError extends Error {
	serverLog?: string[];
}

export interface MigrationHintOptions {
	dataDir?: string;
	ephemeral?: boolean;
}

/** POSIX shell quoting for copy-paste commands. */
function shellArg(value: string): string {
	if (/^[A-Za-z0-9_./:@-]+$/.test(value)) return value;
	return `'${value.replaceAll("'", `'\\''`)}'`;
}

/** Reset/migrate guidance for a schema-shaped startup failure. */
export function migrationHint(
	error: unknown,
	configPath: string,
	options: MigrationHintOptions = {},
): string | undefined {
	const message = error instanceof Error ? error.message : String(error);
	const logTail = (error as ServerLogError | undefined)?.serverLog ?? [];
	const schemaFailure =
		MIGRATION_ERROR.test(message) ||
		logTail.some((line) => MIGRATION_ERROR.test(line));
	if (!schemaFailure) return undefined;

	const config = shellArg(configPath);
	const migrate = [
		"zyncbase migrate new <name>",
		`--config ${config}`,
		...(options.dataDir === undefined
			? []
			: [`--data-dir ${shellArg(options.dataDir)}`]),
	].join(" ");
	const playground =
		options.ephemeral === true
			? `zyncbase dev --ephemeral --config ${config}`
			: `zyncbase dev --reset --config ${config}`;
	const outcome =
		options.ephemeral === true
			? "starts a fresh temporary data directory"
			: "wipes the config's data directory";
	return [
		"The schema changed since this database was written.",
		`  Playground: ${playground}  (${outcome})`,
		`  Keep data:  ${migrate}, then save again.`,
	].join("\n");
}

function printMigrationHint(
	error: unknown,
	configPath: string,
	options: MigrationHintOptions = {},
): void {
	const hint = migrationHint(error, configPath, options);
	if (hint !== undefined) console.error(hint);
}

/** One running database plus the environment derived from it. */
type DevSession = Awaited<ReturnType<typeof startRuntime>>;
type CommandHandle = ReturnType<typeof startCommand>;

type WatchOutcome =
	| { kind: "signal" }
	| { kind: "restart" }
	| { kind: "database"; exitCode: number }
	| { kind: "command"; exitCode: number | null };

/** Whichever happens first: a command or database exit, a restart, a signal. */
function nextWatchOutcome(
	session: DevSession | null,
	commands: CommandHandle[],
	restart: Signal,
	interrupted: Signal,
): Promise<WatchOutcome> {
	return Promise.race([
		Promise.race(
			commands.map(({ exited }) =>
				exited.then((exitCode) => ({ kind: "command" as const, exitCode })),
			),
		),
		session === null
			? new Promise<never>(() => {})
			: session.runtime.exited.then((exitCode) => ({
					kind: "database" as const,
					exitCode,
				})),
		restart.promise().then(() => ({ kind: "restart" as const })),
		interrupted.promise().then(() => ({ kind: "signal" as const })),
	]);
}

/** Replaces `--run` commands after the database URL changed. */
async function restartCommands(
	commands: CommandHandle[],
	flags: DevFlags,
	session: DevSession,
): Promise<CommandHandle[]> {
	for (const { child } of commands) killProcess(child, "SIGINT");
	await Promise.all(commands.map(({ exited }) => exited));
	return flags.run.map((command) =>
		startCommand(command, commandEnv(session.runtime, session.generated)),
	);
}

/** Stops the current database, starts a fresh one, and keeps commands in sync. */
async function handleRestart(
	session: DevSession | null,
	commands: CommandHandle[],
	flags: DevFlags,
	open: () => Promise<DevSession>,
	report: (session: DevSession) => void,
	lastUrl: string | undefined,
	onStartError: (error: unknown) => void,
): Promise<{ session: DevSession | null; commands: CommandHandle[] }> {
	await session?.runtime.stop();
	let next: DevSession;
	try {
		next = await open();
		report(next);
	} catch (error) {
		onStartError(error);
		console.error(
			`ZyncBase failed to restart: ${error instanceof Error ? error.message : String(error)}`,
		);
		return { session: null, commands };
	}
	return {
		session: next,
		commands:
			next.runtime.databaseUrl === lastUrl
				? commands
				: await restartCommands(commands, flags, next),
	};
}

/** Stops commands and the database; a post-signal command failure sets the code. */
async function stopWatch(
	commands: CommandHandle[],
	session: DevSession | null,
	reason: "command" | "signal" | "database" | undefined,
	code: number,
): Promise<number> {
	for (const { child } of commands) killProcess(child, "SIGINT");
	const exits = Promise.all(commands.map(({ exited }) => exited));
	await stopCommands(commands, exits);
	if (reason === "signal" && code === 0) {
		for (const exitCode of await exits) if (exitCode) code = exitCode;
	}
	await session?.runtime.stop();
	return code;
}

/**
 * Keeps one ZyncBase running while its config inputs change, restarting it on
 * save. `--run` commands stay up across restarts unless the database URL
 * changes; the database port is pinned so that is rare.
 */
async function runWatched(
	flags: DevFlags,
	options: { serverBin?: string },
): Promise<number> {
	const configPath = flags.config as string;
	const ephemeralDir =
		flags.ephemeral === true
			? await mkdtemp(join(tmpdir(), "zyncbase-watch-"))
			: undefined;
	let dataDir: string | undefined = ephemeralDir;
	let databasePort: number | undefined =
		flags["db-port"] === undefined ? undefined : Number(flags["db-port"]);
	let first = true;

	const open = async (): Promise<DevSession> => {
		const session = await startRuntime({
			config: configPath,
			overrides: {
				reset: first && flags.reset === true,
				dataDir,
				databasePort,
				host: flags.host,
			},
			serverBin: options.serverBin,
		});
		first = false;
		if (session.runtime.external) {
			throw new Error(
				"--watch needs a server this command starts; unset ZYNCBASE_URL",
			);
		}
		// Stable across restarts: --run children hold the URL, and the
		// ephemeral data directory must survive.
		databasePort = session.runtime.databasePort;
		dataDir = session.runtime.dataDir;
		// Reuse generated secrets or tokens minted before the restart are invalid.
		Object.assign(process.env, session.generated);
		return session;
	};

	const report = (session: DevSession): void => {
		console.log(`ZyncBase: ${session.runtime.databaseUrl}`);
		console.log(`Data: ${session.runtime.dataDir}`);
		for (const origin of session.lanOrigins) console.log(`LAN: ${origin}`);
	};

	let session: DevSession | null;
	try {
		session = await open();
	} catch (error) {
		printMigrationHint(error, configPath, {
			dataDir: ephemeralDir,
			ephemeral: flags.ephemeral === true,
		});
		if (ephemeralDir !== undefined) {
			await rm(ephemeralDir, { recursive: true, force: true });
		}
		throw error;
	}
	report(session);
	let lastUrl = session.runtime.databaseUrl;

	const startCommands = (active: DevSession) =>
		flags.run.map((command) =>
			startCommand(command, commandEnv(active.runtime, active.generated)),
		);
	const restart = createSignal();
	const interrupted = createSignal();
	let timer: ReturnType<typeof setTimeout> | undefined;
	const scheduleRestart = () => {
		if (timer) clearTimeout(timer);
		timer = setTimeout(() => restart.trigger(), 150);
	};
	// Arm watchers before commands so a change during startup is never missed.
	let watcher = watchInputs(
		watchTargets(configPath, session.runtime.config),
		scheduleRestart,
	);
	let commands = startCommands(session);

	const onStartError = (error: unknown): void => {
		printMigrationHint(error, configPath, {
			dataDir,
			ephemeral: ephemeralDir !== undefined,
		});
	};
	const applyRestart = async (): Promise<void> => {
		const restarted = await handleRestart(
			session,
			commands,
			flags,
			open,
			report,
			lastUrl,
			onStartError,
		);
		session = restarted.session;
		commands = restarted.commands;
		if (session === null) return;
		lastUrl = session.runtime.databaseUrl;
		// Paths may have changed in the config: watch the new set.
		watcher.close();
		watcher = watchInputs(
			watchTargets(configPath, session.runtime.config),
			scheduleRestart,
		);
	};

	let reason: "command" | "signal" | "database" | undefined;
	const onSignal = (received: NodeJS.Signals) => {
		if (reason === undefined) {
			reason = "signal";
			interrupted.trigger();
			for (const { child } of commands) killProcess(child, received);
		} else {
			for (const { child } of commands) killProcess(child, "SIGKILL");
		}
	};

	try {
		return await withSignals(onSignal, async () => {
			let code = 0;
			for (;;) {
				const outcome = await nextWatchOutcome(
					session,
					commands,
					restart,
					interrupted,
				);
				if (outcome.kind === "signal") break;
				if (outcome.kind === "restart") {
					restart.reset();
					await applyRestart();
					continue;
				}
				if (outcome.kind === "database") {
					reason = "database";
					console.error(`ZyncBase exited with code ${outcome.exitCode}`);
					code = 1;
					break;
				}
				reason = "command";
				code = outcome.exitCode ?? 1;
				break;
			}

			return await stopWatch(commands, session, reason, code);
		});
	} finally {
		if (timer) clearTimeout(timer);
		watcher.close();
		if (ephemeralDir !== undefined) {
			await rm(ephemeralDir, { recursive: true, force: true });
		}
	}
}

/** CLI entry for `zyncbase dev`; `serverBin` skips the binary lookup. */
export async function runDevCli(
	args: string[],
	options: { serverBin?: string } = {},
): Promise<void> {
	if (args[0] === "--help" || args[0] === "-h") {
		console.log(DEV_USAGE);
		return;
	}
	const flags = parseDevArgs(args);
	if (!flags.config) throw new Error(`--config is required\n\n${DEV_USAGE}`);
	if (flags.watch) {
		process.exitCode = await runWatched(flags, options);
		return;
	}
	const dbPort = flags["db-port"];
	const { runtime, generated, lanOrigins } = await startRuntime({
		config: flags.config,
		overrides: {
			reset: flags.reset === true,
			ephemeral: flags.ephemeral === true,
			// Validated with the other port sources.
			databasePort: dbPort === undefined ? undefined : Number(dbPort),
			host: flags.host,
		},
		serverBin: options.serverBin,
	});
	console.log(`ZyncBase: ${runtime.databaseUrl}`);
	console.log(`Data: ${runtime.dataDir}`);
	for (const origin of lanOrigins) console.log(`LAN: ${origin}`);
	process.exitCode =
		flags.run.length === 0
			? await waitForSignal(runtime)
			: await runCommands(flags.run, commandEnv(runtime, generated), runtime);
}
