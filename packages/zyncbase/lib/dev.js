import { spawn } from "node:child_process";
import { randomBytes } from "node:crypto";
import { existsSync } from "node:fs";
import { mkdir, mkdtemp, rm, writeFile } from "node:fs/promises";
import { connect } from "node:net";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { createInterface } from "node:readline";

function env(name) {
	const value = process.env[name]?.trim();
	return value && value.length > 0 ? value : undefined;
}

function sleep(ms) {
	return new Promise((resolveSleep) => setTimeout(resolveSleep, ms));
}

/** `options.env === false` reads nothing, so tests ignore the developer's shell. */
function noEnv() {
	return undefined;
}

function portValue(value, fallback, name, min = 1) {
	const port = typeof value === "string" ? Number(value) : (value ?? fallback);
	if (!Number.isSafeInteger(port) || port < min || port > 65535) {
		throw new Error(`${name} must be a port between ${min} and 65535`);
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

function readTls(options, read) {
	if (options.tls) {
		return {
			certFile: resolve(options.tls.certFile),
			keyFile: resolve(options.tls.keyFile),
		};
	}
	const certFile = read("TLS_CERT");
	const keyFile = read("TLS_KEY");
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

function defaultServerBin(read) {
	const configured = read("ZYNCBASE_SERVER_BIN") ?? read("ZYNCBASE_BINARY");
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
function secretValue(value, read, name) {
	return value ?? read(name) ?? randomBytes(32).toString("hex");
}

/** Undefined for an ephemeral runtime: its directory is created at start. */
function dataDirValue(options, read, name) {
	if (!options.ephemeral) {
		return resolve(
			options.dataDir ?? read("ZYNCBASE_DATA_DIR") ?? join("data", name),
		);
	}
	if (options.dataDir !== undefined) {
		throw new Error("Pass either ephemeral or dataDir, not both");
	}
	return undefined;
}

function resolveRuntimeSettings(options) {
	const read = options.env === false ? noEnv : env;
	const name = options.name ?? "app";
	const port = portValue(options.port ?? read("PORT"), 8080, "PORT");
	const host = options.host ?? read("HOST") ?? "127.0.0.1";
	const tls = readTls(options, read);
	const origins = options.origins
		? validateOrigins(options.origins)
		: readOrigins(read("ORIGINS"), port, tls ? "https" : "http");
	// 0 lets the server pick a free port and report it.
	const databasePort = portValue(
		options.databasePort ?? read("ZYNCBASE_PORT"),
		3001,
		"ZYNCBASE_PORT",
		0,
	);
	const databaseHost = options.databaseHost ?? read("ZYNCBASE_HOST") ?? host;
	const dataDir = dataDirValue(options, read, name);
	const jwtSecret = secretValue(options.jwtSecret, read, "ZYNCBASE_JWT_SECRET");
	const serviceSecret = secretValue(
		options.serviceSecret,
		read,
		"ZYNCBASE_SERVICE_SECRET",
	);
	const externalUrl = options.databaseUrl ?? read("ZYNCBASE_URL");
	if (options.ephemeral && externalUrl) {
		throw new Error(
			"ephemeral needs a spawned server, but databaseUrl or ZYNCBASE_URL points at an external one; pass env: false to ignore the shell",
		);
	}
	const quiet = options.quiet ?? read("ZYNCBASE_QUIET") === "1";
	const serverBin = options.serverBin ?? defaultServerBin(read);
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
		serverBin,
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
	return config;
}

function databaseUrlFor(settings, waitHost, port) {
	return settings.tls
		? `wss://${urlHost(tlsHost(settings.origins, waitHost))}:${port}/ws`
		: `ws://${urlHost(waitHost)}:${port}/ws`;
}

/** Runs every step even when one fails, then reports the failures. */
async function runEach(steps) {
	const errors = [];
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

/**
 * Adds the shared shutdown to a runtime: `onStop` callbacks run newest first,
 * then the database stops. Every `stop()` call waits for the same shutdown.
 */
function withLifecycle(runtime, stopDatabase) {
	const callbacks = [];
	let stopping;
	let signalsHandled = false;
	const stop = () => {
		if (stopping) return stopping;
		const steps = [...callbacks].reverse().concat(stopDatabase);
		// Assign the shared promise before a callback can call stop() again.
		stopping = Promise.resolve().then(() => runEach(steps));
		return stopping;
	};
	return {
		...runtime,
		onStop(callback) {
			callbacks.push(callback);
		},
		stop,
		stopOnSignals() {
			if (signalsHandled) return;
			signalsHandled = true;
			// One runtime owns signals per process: this handler exits as soon as
			// its own stop() finishes and does not wait for other runtimes.
			// `on`, not `once`: a repeated signal must keep waiting instead of
			// falling back to the default handler and orphaning the database.
			const onSignal = () => {
				void stop().then(
					() => process.exit(0),
					(error) => {
						console.error(error);
						process.exit(1);
					},
				);
			};
			process.on("SIGINT", onSignal);
			process.on("SIGTERM", onSignal);
		},
	};
}

function externalRuntime(settings) {
	const parsed = new URL(settings.externalUrl);
	const databasePort =
		parsed.port.length > 0
			? Number(parsed.port)
			: parsed.protocol === "wss:"
				? 443
				: 80;
	return withLifecycle(
		{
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
		},
		async () => {},
	);
}

/** Reads the port the server logs after binding port 0, forwarding its log. */
function readBoundPort(child, quiet) {
	const lines = createInterface({ input: child.stderr });
	return new Promise((resolvePort, reject) => {
		lines.on("line", (line) => {
			if (!quiet) process.stderr.write(`${line}\n`);
			const match = /Listening on \S+:(\d+)/.exec(line);
			if (match) resolvePort(Number(match[1]));
		});
		lines.once("close", () =>
			reject(new Error("ZyncBase exited before it reported its port")),
		);
	});
}

async function waitForBoundPort(child, quiet, getSpawnError, timeoutMs) {
	let timer;
	try {
		return await Promise.race([
			readBoundPort(child, quiet),
			new Promise((_, reject) => {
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

function tempDirName(name, kind) {
	return join(
		tmpdir(),
		`zyncbase-${name.replace(/[^a-z0-9-]+/gi, "-")}-${kind}`,
	);
}

async function spawnRuntime(serverBin, config, quiet, name, pipeLog) {
	const runtimeDir = await mkdtemp(tempDirName(name, ""));
	const configPath = join(runtimeDir, "config.json");
	await writeFile(configPath, JSON.stringify(config), { mode: 0o600 });
	const output = quiet ? "ignore" : "inherit";
	try {
		const child = spawn(serverBin, ["--config", configPath], {
			cwd: process.cwd(),
			// The log goes to stderr; it is read when the port is assigned.
			stdio: [output, output, pipeLog ? "pipe" : output],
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

	const ephemeral = settings.dataDir === undefined;
	if (ephemeral) {
		settings.dataDir = await mkdtemp(tempDirName(settings.name, "data-"));
	} else {
		if (options.reset)
			await rm(settings.dataDir, { recursive: true, force: true });
		await mkdir(settings.dataDir, { recursive: true });
	}
	const removeEphemeral = async () => {
		if (ephemeral) await rm(settings.dataDir, { recursive: true, force: true });
	};
	const config = buildRuntimeConfig(settings, options);
	const assignedPort = settings.databasePort === 0;
	let child;
	let runtimeDir;
	try {
		({ child, runtimeDir } = await spawnRuntime(
			settings.serverBin,
			config,
			settings.quiet,
			settings.name,
			assignedPort,
		));
	} catch (error) {
		await removeEphemeral();
		throw error;
	}

	let spawnError;
	child.once("error", (error) => {
		spawnError = error;
	});
	const exited = new Promise((resolveExit) => {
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
		if (assignedPort) {
			settings.databasePort = await waitForBoundPort(
				child,
				settings.quiet,
				() => spawnError,
				30_000,
			);
			config.server.port = settings.databasePort;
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
		throw error;
	}

	return withLifecycle(
		{
			host: settings.host,
			port: settings.port,
			origins: settings.origins,
			dataDir: settings.dataDir,
			databaseHost: settings.databaseHost,
			databasePort: settings.databasePort,
			databaseUrl: databaseUrlFor(settings, waitHost, settings.databasePort),
			jwtSecret: settings.jwtSecret,
			serviceSecret: settings.serviceSecret,
			tls: settings.tls,
			config,
			external: false,
			exited,
		},
		stopDatabase,
	);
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
