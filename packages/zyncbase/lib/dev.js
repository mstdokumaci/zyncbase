import { spawn } from "node:child_process";
import { randomBytes } from "node:crypto";
import { existsSync } from "node:fs";
import { mkdir, mkdtemp, rm, writeFile } from "node:fs/promises";
import { connect } from "node:net";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";

function env(name) {
	const value = process.env[name]?.trim();
	return value && value.length > 0 ? value : undefined;
}

function sleep(ms) {
	return new Promise((resolveSleep) => setTimeout(resolveSleep, ms));
}

function portValue(value, fallback, name) {
	const port = typeof value === "string" ? Number(value) : (value ?? fallback);
	if (!Number.isSafeInteger(port) || port < 1 || port > 65535) {
		throw new Error(`${name} must be a port between 1 and 65535`);
	}
	return port;
}

function parseOrigins(value) {
	if (!value) return [];
	return value
		.split(",")
		.map((entry) => entry.trim())
		.filter((entry) => entry.length > 0);
}

function validateOrigins(origins) {
	for (const origin of origins) {
		const url = new URL(origin);
		if (url.protocol !== "http:" && url.protocol !== "https:") {
			throw new Error(`ORIGINS entry must be http(s): ${origin}`);
		}
	}
	return [...origins];
}

function readOrigins(value, port, scheme = "http") {
	const origins = parseOrigins(value);
	if (origins.length === 0) return [`${scheme}://localhost:${port}`];
	return validateOrigins(origins);
}

function readTls(options) {
	if (options.tls) {
		return {
			certFile: resolve(options.tls.certFile),
			keyFile: resolve(options.tls.keyFile),
		};
	}
	const certFile = env("TLS_CERT");
	const keyFile = env("TLS_KEY");
	if (!certFile && !keyFile) return undefined;
	if (!certFile || !keyFile) {
		throw new Error("Set both TLS_CERT and TLS_KEY to enable TLS");
	}
	return { certFile: resolve(certFile), keyFile: resolve(keyFile) };
}

function connectHost(host) {
	if (host === "0.0.0.0") return "127.0.0.1";
	if (host === "::" || host === "[::]") return "::1";
	return host;
}

function urlHost(host) {
	if (host.startsWith("[")) return host;
	return host.includes(":") ? `[${host}]` : host;
}

function tlsHost(origins, fallback) {
	const origin = origins[0];
	if (!origin) return fallback;
	return new URL(origin).hostname;
}

function defaultServerBin() {
	const configured = env("ZYNCBASE_SERVER_BIN") ?? env("ZYNCBASE_BINARY");
	if (configured) return configured;
	const repoBinary = resolve("zig-out/bin/zyncbase");
	if (existsSync(repoBinary)) return repoBinary;
	return "zyncbase";
}

async function waitForPort(host, port, child, getSpawnError, timeoutMs) {
	const deadline = Date.now() + timeoutMs;
	while (Date.now() < deadline) {
		const spawnError = getSpawnError();
		if (spawnError) throw spawnError;
		if (child.exitCode !== null) {
			throw new Error(`ZyncBase exited with code ${child.exitCode}`);
		}
		const open = await new Promise((resolveOpen) => {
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

/**
 * Starts a local ZyncBase process for an app backend. This is a development
 * helper; production runs the server binary or container directly.
 */
function resolveRuntimeSettings(options) {
	const name = options.name ?? "app";
	const port = portValue(options.port ?? env("PORT"), 8080, "PORT");
	const host = options.host ?? env("HOST") ?? "127.0.0.1";
	const tls = readTls(options);
	const origins = options.origins
		? validateOrigins(options.origins)
		: readOrigins(env("ORIGINS"), port, tls ? "https" : "http");
	const databasePort = portValue(
		options.databasePort ?? env("ZYNCBASE_PORT"),
		3001,
		"ZYNCBASE_PORT",
	);
	const databaseHost = options.databaseHost ?? env("ZYNCBASE_HOST") ?? host;
	const dataDir = resolve(
		options.dataDir ?? env("ZYNCBASE_DATA_DIR") ?? join("data", name),
	);
	const jwtSecret =
		options.jwtSecret ??
		env("ZYNCBASE_JWT_SECRET") ??
		randomBytes(32).toString("hex");
	const serviceSecret =
		options.serviceSecret ??
		env("ZYNCBASE_SERVICE_SECRET") ??
		randomBytes(32).toString("hex");
	const externalUrl = options.databaseUrl ?? env("ZYNCBASE_URL");
	const quiet = options.quiet ?? env("ZYNCBASE_QUIET") === "1";
	return {
		name,
		port,
		host,
		tls,
		origins,
		databasePort,
		databaseHost,
		dataDir,
		jwtSecret,
		serviceSecret,
		externalUrl,
		quiet,
	};
}

function buildRuntimeConfig(settings, options) {
	const security = {
		allowedOrigins: settings.origins,
		allowLocalhost: true,
		...options.security,
	};
	const schema =
		typeof options.schema === "string"
			? resolve(options.schema)
			: options.schema;
	const authorization =
		options.authorization === undefined
			? undefined
			: resolve(options.authorization);
	const tlsConfig = settings.tls
		? {
				certFile: resolve(settings.tls.certFile),
				keyFile: resolve(settings.tls.keyFile),
			}
		: undefined;
	const config = {
		server: {
			host: settings.databaseHost,
			port: settings.databasePort,
			idleTimeoutSeconds: options.idleTimeoutSeconds ?? 10,
			...(tlsConfig ? { tls: tlsConfig } : {}),
		},
		dataDir: settings.dataDir,
		schema,
		...(authorization ? { authorization } : {}),
		authentication: {
			jwt: { secret: settings.jwtSecret, algorithm: "HS256" },
			service: { secret: settings.serviceSecret },
			session: { claims: options.claims ?? {} },
		},
		security,
	};
	const serverBin =
		options.serverBin ?? env("ZYNCBASE_SERVER_BIN") ?? defaultServerBin();
	const waitHost = connectHost(settings.databaseHost);
	const databaseUrl = settings.tls
		? `wss://${urlHost(tlsHost(settings.origins, waitHost))}:${settings.databasePort}/ws`
		: `ws://${urlHost(waitHost)}:${settings.databasePort}/ws`;
	return { config, serverBin, waitHost, databaseUrl };
}

function externalRuntime(settings) {
	const parsed = new URL(settings.externalUrl);
	const databasePort =
		parsed.port.length > 0
			? Number(parsed.port)
			: parsed.protocol === "wss:"
				? 443
				: 80;
	return {
		host: settings.host,
		port: settings.port,
		origins: settings.origins,
		dataDir: settings.dataDir,
		databaseHost: parsed.hostname,
		databasePort,
		databaseUrl: settings.externalUrl,
		jwtSecret: settings.jwtSecret,
		serviceSecret: settings.serviceSecret,
		tls: settings.tls,
		config: {},
		external: true,
		exited: new Promise(() => {}),
		stop: async () => {},
	};
}

function createStop(child, exited, runtimeDir) {
	return async () => {
		if (child.exitCode === null) child.kill("SIGINT");
		let killTimer;
		const stopped = await Promise.race([
			exited.then(() => true),
			new Promise((resolveStop) => {
				killTimer = setTimeout(() => resolveStop(false), 5_000);
			}),
		]);
		clearTimeout(killTimer);
		if (!stopped && child.exitCode === null) child.kill("SIGKILL");
		await exited.catch(() => {});
		await rm(runtimeDir, { recursive: true, force: true }).catch(() => {});
	};
}

async function spawnRuntime(serverBin, config, quiet, name) {
	const runtimeDir = await mkdtemp(
		join(tmpdir(), `zyncbase-${name.replace(/[^a-z0-9-]+/gi, "-")}-`),
	);
	const configPath = join(runtimeDir, "config.json");
	await writeFile(configPath, JSON.stringify(config), { mode: 0o600 });
	try {
		const child = spawn(serverBin, ["--config", configPath], {
			cwd: process.cwd(),
			stdio: quiet ? "ignore" : "inherit",
			detached: process.platform !== "win32",
		});
		return { child, runtimeDir };
	} catch (error) {
		await rm(runtimeDir, { recursive: true, force: true }).catch(() => {});
		throw error;
	}
}

export async function startZyncBase(options) {
	const settings = resolveRuntimeSettings(options);
	if (settings.externalUrl) return externalRuntime(settings);

	const { config, serverBin, waitHost, databaseUrl } = buildRuntimeConfig(
		settings,
		options,
	);
	if (options.reset)
		await rm(settings.dataDir, { recursive: true, force: true });
	await mkdir(settings.dataDir, { recursive: true });
	const { child, runtimeDir } = await spawnRuntime(
		serverBin,
		config,
		settings.quiet,
		settings.name,
	);

	let spawnError;
	child.once("error", (error) => {
		spawnError = error;
	});
	const exited = new Promise((resolveExit) => {
		child.once("exit", (code) => resolveExit(code ?? 1));
		child.once("error", () => resolveExit(1));
	});
	const stop = createStop(child, exited, runtimeDir);
	try {
		await waitForPort(
			waitHost,
			settings.databasePort,
			child,
			() => spawnError,
			30_000,
		);
	} catch (error) {
		await stop().catch(() => {});
		throw error;
	}

	return {
		host: settings.host,
		port: settings.port,
		origins: settings.origins,
		dataDir: settings.dataDir,
		databaseHost: settings.databaseHost,
		databasePort: settings.databasePort,
		databaseUrl,
		jwtSecret: settings.jwtSecret,
		serviceSecret: settings.serviceSecret,
		tls: settings.tls,
		config,
		external: false,
		exited,
		stop,
	};
}

const DEV_USAGE = `Usage:
  zyncbase dev --schema <path> [options] -- <command>

Options:
  --authorization <path>   authorization.json
  --name <name>            default data directory name (default: app)
  --data-dir <path>        ZyncBase data directory
  --port <port>            app port injected as PORT (default: 8080)
  --db-port <port>         ZyncBase port (default: 3001)
  --host <host>            bind address for both (default: 127.0.0.1)
  --origins <list>         comma-separated browser origins
  --jwt-secret <secret>    stable JWT signing secret
  --service-secret <secret> stable service token secret
  --claims <json>          session claim mapping
  --security <json>        security overrides
  --reset                  remove the data directory first
`;

function parseDevArgs(args) {
	const flags = {};
	let command = [];
	for (let index = 0; index < args.length; index++) {
		const arg = args[index];
		if (arg === "--") {
			command = args.slice(index + 1);
			break;
		}
		if (!arg.startsWith("--")) {
			throw new Error(`Unexpected argument: ${arg}`);
		}
		const key = arg.slice(2);
		if (key === "reset") {
			flags.reset = true;
			continue;
		}
		const value = args[++index];
		if (value === undefined) throw new Error(`Missing value for --${key}`);
		flags[key] = value;
	}
	return { flags, command };
}

function parseJsonFlag(value, name) {
	if (value === undefined) return undefined;
	try {
		return JSON.parse(value);
	} catch {
		throw new Error(`--${name} must be valid JSON`);
	}
}

function killProcess(child, signal) {
	if (!child.pid) return;
	if (process.platform !== "win32") {
		try {
			process.kill(-child.pid, signal);
			return;
		} catch {}
	}
	child.kill(signal);
}

/** CLI entry for `zyncbase dev`; the launcher passes the resolved binary. */
export async function runDevCli(args, options = {}) {
	if (args[0] === "--help" || args[0] === "-h") {
		console.log(DEV_USAGE);
		return;
	}
	const { flags, command } = parseDevArgs(args);
	if (!flags.schema) throw new Error(`--schema is required\n\n${DEV_USAGE}`);
	const runtime = await startZyncBase({
		name: flags.name ?? "app",
		schema: flags.schema,
		authorization: flags.authorization,
		claims: parseJsonFlag(flags.claims, "claims"),
		security: parseJsonFlag(flags.security, "security"),
		port: flags.port,
		databasePort: flags["db-port"],
		host: flags.host,
		origins: flags.origins ? parseOrigins(flags.origins) : undefined,
		dataDir: flags["data-dir"],
		jwtSecret: flags["jwt-secret"],
		serviceSecret: flags["service-secret"],
		reset: flags.reset === true,
		serverBin: options.serverBin,
	});

	if (command.length === 0) {
		console.log(`ZyncBase: ${runtime.databaseUrl}`);
		console.log(`Data: ${runtime.dataDir}`);
		console.log("Press Ctrl+C to stop.");
		await new Promise((resolveWait) => {
			process.once("SIGINT", resolveWait);
			process.once("SIGTERM", resolveWait);
		});
		await runtime.stop();
		return;
	}

	const child = spawn(command[0], command.slice(1), {
		stdio: "inherit",
		env: {
			...process.env,
			PORT: String(runtime.port),
			HOST: runtime.host,
			ORIGINS: runtime.origins.join(","),
			ZYNCBASE_PORT: String(runtime.databasePort),
			ZYNCBASE_HOST: runtime.databaseHost,
			ZYNCBASE_DATA_DIR: runtime.dataDir,
			ZYNCBASE_JWT_SECRET: runtime.jwtSecret,
			ZYNCBASE_SERVICE_SECRET: runtime.serviceSecret,
			ZYNCBASE_URL: runtime.databaseUrl,
			...(runtime.tls
				? {
						TLS_CERT: runtime.tls.certFile,
						TLS_KEY: runtime.tls.keyFile,
					}
				: {}),
		},
		detached: process.platform !== "win32",
	});

	let shuttingDown = false;
	let runtimeFailure = false;
	const stop = (signal) => {
		if (shuttingDown) return;
		shuttingDown = true;
		if (child.exitCode === null) killProcess(child, signal);
	};
	process.on("SIGINT", () => stop("SIGINT"));
	process.on("SIGTERM", () => stop("SIGTERM"));
	void runtime.exited.then((code) => {
		if (shuttingDown) return;
		runtimeFailure = true;
		if (child.exitCode === null) killProcess(child, "SIGINT");
		if (code !== 0) console.error(`ZyncBase exited with code ${code}`);
	});
	child.on("error", (error) => {
		console.error(
			`zyncbase dev: failed to start ${command[0]}: ${error.message}`,
		);
	});
	const code = await new Promise((resolveExit) => {
		child.once("exit", (exitCode) => resolveExit(exitCode ?? 1));
		child.once("error", () => resolveExit(1));
	});
	shuttingDown = true;
	await runtime.stop();
	process.exitCode = code === 0 && runtimeFailure ? 1 : code;
}
