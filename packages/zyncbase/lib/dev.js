import { spawn } from "node:child_process";
import { randomBytes } from "node:crypto";
import { existsSync } from "node:fs";
import { mkdir, mkdtemp, readFile, rm, writeFile } from "node:fs/promises";
import { connect } from "node:net";
import { networkInterfaces, tmpdir } from "node:os";
import { basename, dirname, join, resolve } from "node:path";
import { createInterface } from "node:readline";
import { releaseBinary } from "./binary.js";

/** `authentication.<section>.secret` fields that get generated values. */
const SECRET_SECTIONS = ["jwt", "ticket", "service"];
const PLACEHOLDERS = /\$\{([^}]*)\}/g;
const HAS_PLACEHOLDER = /\$\{[^}]*\}/;
/** Server log lines a failed quiet start reports. */
const LOG_TAIL_LINES = 20;
/** How long a failed quiet start waits for the rest of the server's log. */
const LOG_DRAIN_MS = 1_000;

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

function isObject(value) {
	return typeof value === "object" && value !== null && !Array.isArray(value);
}

function unique(values) {
	return [...new Set(values)];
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

function readOrigins(value, port, scheme) {
	const origins = parseOrigins(value);
	if (origins.length === 0) return [`${scheme}://localhost:${port}`];
	return validateOrigins(origins);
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

function isWildcard(host) {
	return host === "0.0.0.0" || host === "::" || host === "[::]";
}

function isLoopback(host) {
	return (
		host === "localhost" ||
		host === "::1" ||
		host === "[::1]" ||
		host.startsWith("127.")
	);
}

/** Addresses another device can use to reach a listener bound to `host`. */
function lanHosts(host) {
	if (isLoopback(host)) return [];
	if (!isWildcard(host)) return [host];
	// shortcut: IPv4 only; add global IPv6 addresses if LAN testing needs them.
	return Object.values(networkInterfaces())
		.flat()
		.filter((address) => address?.family === "IPv4" && !address.internal)
		.map((address) => address.address);
}

/**
 * `serverBin`, then `ZYNCBASE_SERVER_BIN` or `ZYNCBASE_BINARY`, then a repo
 * build, then the release binary. The variables are read even with
 * `env: false`, which skips the shell's runtime settings, not the binary.
 */
async function serverBinary(serverBin) {
	const configured =
		serverBin ?? env("ZYNCBASE_SERVER_BIN") ?? env("ZYNCBASE_BINARY");
	if (configured) return configured;
	const repoBinary = resolve("zig-out/bin/zyncbase");
	if (existsSync(repoBinary)) return repoBinary;
	return releaseBinary();
}

/** `test: true` fills in a throwaway runtime; options the caller sets win. */
function withTestDefaults(options) {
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

async function readConfigFile(path) {
	if (typeof path !== "string" || path.length === 0) {
		throw new Error("config must be the path to zyncbase-config.json");
	}
	const configPath = resolve(path);
	let config;
	try {
		config = JSON.parse(await readFile(configPath, "utf8"));
	} catch (error) {
		throw new Error(`Cannot read config ${configPath}: ${error.message}`);
	}
	if (!isObject(config)) {
		throw new Error(`Config ${configPath} must be a JSON object`);
	}
	return { configPath, configDir: dirname(configPath), config };
}

/** Mirrors the server: `${NAME}` takes the variable's value, or stays as written when unset. */
function substitute(value, lookup) {
	return value.replace(PLACEHOLDERS, (match, name) => lookup(name) ?? match);
}

function configString(value, lookup) {
	return typeof value === "string" ? substitute(value, lookup) : undefined;
}

function authSection(config, name) {
	const auth = isObject(config.authentication) ? config.authentication : {};
	return isObject(auth[name]) ? auth[name] : {};
}

/**
 * Reads a secret when it is used, so an app that mints no tokens needs none.
 * A secret that still holds a placeholder is unknown to this process.
 */
function configSecret(file, name, lookup) {
	const raw = authSection(file.config, name).secret;
	const value = configString(raw, lookup);
	if (value !== undefined && !HAS_PLACEHOLDER.test(value)) return () => value;
	const problem =
		value === undefined
			? "is not set"
			: `is "${raw}", and that variable is unset in this process`;
	return () => {
		throw new Error(
			`${file.configPath}: authentication.${name}.secret ${problem}`,
		);
	};
}

/** Unset `${ZYNCBASE_*}` placeholders in secret fields get a random value. */
function generateSecrets(config, serverEnv) {
	const generated = {};
	for (const name of SECRET_SECTIONS) {
		const secret = authSection(config, name).secret;
		if (typeof secret !== "string") continue;
		for (const [, variable] of secret.matchAll(PLACEHOLDERS)) {
			if (variable.startsWith("ZYNCBASE_") && !serverEnv[variable]) {
				generated[variable] ??= randomBytes(32).toString("hex");
			}
		}
	}
	return generated;
}

function configTls(server, configDir, lookup) {
	const tls = isObject(server.tls) ? server.tls : {};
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
function serverEnvironment(options) {
	const serverEnv = { ...process.env };
	if (options.env === false) {
		for (const name of Object.keys(serverEnv)) {
			if (name.startsWith("ZYNCBASE_")) delete serverEnv[name];
		}
	}
	return serverEnv;
}

/** Undefined for an ephemeral runtime: its directory is created at start. */
function dataDirSetting(overrides, read, file, lookup) {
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

function appSettings(options, overrides, read, tls) {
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

function resolveRuntimeSettings(options, file) {
	const read = options.env === false ? noEnv : env;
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
	const lookup = (name) => serverEnv[name];
	const server = isObject(file.config.server) ? file.config.server : {};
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
		externalUrl,
		quiet: options.quiet ?? read("ZYNCBASE_QUIET") === "1",
		serverBin: options.serverBin,
		lookup,
		serverEnv,
		generated,
	};
}

/** Copies `config[key]` so the overrides leave the parsed file untouched. */
function section(config, key) {
	const value = config[key] ?? {};
	if (!isObject(value)) {
		throw new Error(`"${key}" in the config must be an object`);
	}
	config[key] = { ...value };
	return config[key];
}

function dataDirNote(settings, ephemeral) {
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
function pinPaths(config, settings, file) {
	const pin = (value) =>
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
function applyOverrides(source, settings, file, ephemeral) {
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
	const added = settings.origins.filter((origin) => !allowed.includes(origin));
	if (added.length > 0 && Array.isArray(allowed)) {
		security.allowedOrigins = [...allowed, ...added];
		notes.push(`security.allowedOrigins: + ${added.join(", ")}`);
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
	// Assigned onto the runtime, not spread: spreading would call the secret getters.
	return Object.assign(runtime, {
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
	});
}

function runtimeFields(settings, fields) {
	return Object.assign(
		{
			host: settings.host,
			port: settings.port,
			origins: settings.origins,
			dataDir: settings.dataDir,
			get jwtSecret() {
				return settings.jwtSecret();
			},
			get serviceSecret() {
				return settings.serviceSecret();
			},
			tls: settings.tls,
			quiet: settings.quiet,
		},
		fields,
	);
}

function externalRuntime(settings, file) {
	const parsed = new URL(settings.externalUrl);
	const databasePort =
		parsed.port.length > 0
			? Number(parsed.port)
			: parsed.protocol === "wss:"
				? 443
				: 80;
	return withLifecycle(
		runtimeFields(settings, {
			databaseHost: parsed.hostname,
			databasePort,
			databaseUrl: settings.externalUrl,
			config: file.config,
			external: true,
			exited: new Promise(() => {}),
		}),
		async () => {},
	);
}

/**
 * Reads the server's piped log for its whole life, so the pipe never fills:
 * forwards it unless quiet, keeps the last lines for a failed start, and
 * resolves `port` from the `Listening on` line a port-0 server logs.
 */
function readLog(child, quiet) {
	const lines = createInterface({ input: child.stderr });
	const recent = [];
	const closed = new Promise((resolveClosed) =>
		lines.once("close", resolveClosed),
	);
	const port = new Promise((resolvePort, reject) => {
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
async function startupError(error, log, quiet, spawnError) {
	// A binary that never started has no log, and its pipe may never close.
	if (!quiet || !log || spawnError) return error;
	// A descendant can hold stderr open after the server exits; report what arrived.
	let timer;
	await Promise.race([
		log.closed,
		new Promise((resolveDeadline) => {
			timer = setTimeout(resolveDeadline, LOG_DRAIN_MS);
		}),
	]);
	clearTimeout(timer);
	if (log.recent.length === 0) return error;
	return new Error(`${error.message}. Server log:\n${log.recent.join("\n")}`, {
		cause: error,
	});
}

async function waitForBoundPort(log, exited, getSpawnError, timeoutMs) {
	let timer;
	try {
		return await Promise.race([
			log.port,
			// Not the pipe: a failed spawn or a descendant can keep it open.
			exited.then((code) => {
				throw (
					getSpawnError() ??
					new Error(
						`ZyncBase exited with code ${code} before it reported its port`,
					)
				);
			}),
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

async function spawnServer(settings, config, pipeLog) {
	const runtimeDir = await mkdtemp(tempDirName(settings.name, ""));
	const configPath = join(runtimeDir, "config.json");
	await writeFile(configPath, JSON.stringify(config), { mode: 0o600 });
	const output = settings.quiet ? "ignore" : "inherit";
	try {
		const child = spawn(settings.serverBin, ["--config", configPath], {
			env: settings.serverEnv,
			// The log goes to stderr; the banner goes to stdout.
			stdio: [output, output, pipeLog ? "pipe" : output],
			detached: process.platform !== "win32",
		});
		return { child, runtimeDir };
	} catch (error) {
		await rm(runtimeDir, { recursive: true, force: true }).catch(() => {});
		throw error;
	}
}

async function prepareDataDir(settings) {
	if (settings.dataDir === undefined) {
		settings.dataDir = await mkdtemp(tempDirName(settings.name, "data-"));
		return true;
	}
	if (settings.reset) {
		await rm(settings.dataDir, { recursive: true, force: true });
	}
	await mkdir(settings.dataDir, { recursive: true });
	return false;
}

async function spawnedRuntime(settings, file) {
	// Before the data dir: a failed download leaves nothing to clean up.
	settings.serverBin = await serverBinary(settings.serverBin);
	const ephemeral = await prepareDataDir(settings);
	const removeEphemeral = async () => {
		if (ephemeral) await rm(settings.dataDir, { recursive: true, force: true });
	};
	const assignedPort = settings.databasePort === 0;
	let config;
	let child;
	let runtimeDir;
	try {
		let notes;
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
		// The log is piped to read an assigned port, or kept for a failed quiet start.
		({ child, runtimeDir } = await spawnServer(
			settings,
			config,
			assignedPort || settings.quiet,
		));
	} catch (error) {
		await removeEphemeral();
		throw error;
	}

	let spawnError;
	child.once("error", (error) => {
		spawnError = error;
	});
	const log = child.stderr ? readLog(child, settings.quiet) : undefined;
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
				log,
				exited,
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
		throw await startupError(error, log, settings.quiet, spawnError);
	}

	return withLifecycle(
		runtimeFields(settings, {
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
async function startRuntime(input) {
	const options = withTestDefaults(input);
	const file = await readConfigFile(options?.config);
	const settings = resolveRuntimeSettings(options, file);
	const runtime = settings.externalUrl
		? externalRuntime(settings, file)
		: await spawnedRuntime(settings, file);
	return {
		runtime,
		generated: settings.generated,
		lanOrigins: settings.lanOrigins,
	};
}

export async function startZyncBase(options) {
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
`;

const DEV_VALUE_FLAGS = new Set(["--config", "--db-port", "--host", "--run"]);

function parseDevArgs(args) {
	const flags = { run: [] };
	for (let index = 0; index < args.length; index++) {
		const arg = args[index];
		if (arg === "--reset" || arg === "--ephemeral") {
			flags[arg.slice(2)] = true;
			continue;
		}
		if (!DEV_VALUE_FLAGS.has(arg)) {
			throw new Error(`Unexpected argument: ${arg}\n\n${DEV_USAGE}`);
		}
		const value = args[++index];
		if (value === undefined) throw new Error(`Missing value for ${arg}`);
		if (arg === "--run") flags.run.push(value);
		else flags[arg.slice(2)] = value;
	}
	return flags;
}

/** Command groups found gone; their id may be reused, so they are not signalled again. */
const goneGroups = new WeakSet();

function killProcess(child, signal) {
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

function commandEnv(runtime, generated) {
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

function startCommand(command, commandEnvironment) {
	// Own process group, so a stop reaches the shell and everything it started.
	const child = spawn(command, {
		shell: true,
		stdio: "inherit",
		env: commandEnvironment,
		detached: process.platform !== "win32",
	});
	const exited = new Promise((resolveExit) => {
		child.once("exit", (code) => resolveExit(code));
		child.once("error", (error) => {
			console.error(
				`zyncbase dev: failed to start ${command}: ${error.message}`,
			);
			resolveExit(1);
		});
	});
	return { child, exited };
}

/**
 * Runs `work` with SIGINT and SIGTERM handled by `onSignal`. The handlers stay
 * until `work` finishes, so a repeated signal never falls back to the default
 * handler and skips ZyncBase's shutdown and cleanup.
 */
async function withSignals(onSignal, work) {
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
async function waitForSignal(runtime) {
	console.log("Press Ctrl+C to stop.");
	let onSignal;
	const signalled = new Promise((resolveSignal) => {
		onSignal = () => resolveSignal(null);
	});
	return withSignals(onSignal, async () => {
		const crashCode = await Promise.race([signalled, runtime.exited]);
		if (crashCode !== null) {
			console.error(`ZyncBase exited with code ${crashCode}`);
		}
		await runtime.stop();
		return crashCode === null ? 0 : 1;
	});
}

/**
 * The first command to exit stops the others and sets the exit code. After a
 * signal, a command that fails its shutdown sets it; after a ZyncBase crash it
 * is 1. A second signal kills commands that ignore the first.
 */
async function runCommands(commands, commandEnvironment, runtime) {
	// Why the commands are stopping: "command", "signal", or "database".
	let reason;
	let code = 0;
	const children = commands.map((command) =>
		startCommand(command, commandEnvironment),
	);
	const stopAll = (why, signal) => {
		reason = why;
		for (const { child } of children) killProcess(child, signal);
	};
	const onSignal = (signal) => {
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
		await Promise.all(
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
		);
		await runtime.stop();
		return code;
	});
}

/** CLI entry for `zyncbase dev`; `serverBin` skips the binary lookup. */
export async function runDevCli(args, options = {}) {
	if (args[0] === "--help" || args[0] === "-h") {
		console.log(DEV_USAGE);
		return;
	}
	const flags = parseDevArgs(args);
	if (!flags.config) throw new Error(`--config is required\n\n${DEV_USAGE}`);
	const { runtime, generated, lanOrigins } = await startRuntime({
		config: flags.config,
		overrides: {
			reset: flags.reset === true,
			ephemeral: flags.ephemeral === true,
			databasePort: flags["db-port"],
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
