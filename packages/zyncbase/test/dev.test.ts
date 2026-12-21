// biome-ignore-all lint/suspicious/noTemplateCurlyInString: config placeholders are literal `${NAME}` strings.
import {
	afterAll,
	afterEach,
	describe,
	expect,
	setDefaultTimeout,
	spyOn,
	test,
} from "bun:test";
import {
	chmodSync,
	existsSync,
	mkdirSync,
	mkdtempSync,
	readFileSync,
	rmSync,
	writeFileSync,
} from "node:fs";
import { networkInterfaces, tmpdir } from "node:os";
import { join, relative } from "node:path";
import { fileURLToPath } from "node:url";
import {
	migrationHint,
	runDevCli,
	startZyncBase,
	watchTargets,
	type ZyncBaseRuntime,
} from "../src/dev";

// Each test spawns a fake server and commands; process startup can be slow.
setDefaultTimeout(30_000);

const fixture = (name) =>
	fileURLToPath(new URL(`./fixtures/${name}`, import.meta.url));
const root = mkdtempSync(join(tmpdir(), "zyncbase-dev-test-"));
const serverBin = join(root, "fake-zyncbase");
writeFileSync(
	serverBin,
	`#!/bin/sh\nexec "${process.execPath}" "${fixture("fake-server.ts")}" "$@"\n`,
);
chmodSync(serverBin, 0o755);

let apps = 0;
/** Writes `config` as `zyncbase-config.json` in a new app directory. */
function writeConfig(config) {
	const dir = join(root, `app-${++apps}`);
	mkdirSync(dir);
	const path = join(dir, "zyncbase-config.json");
	writeFileSync(path, JSON.stringify(config));
	return { dir, path };
}

// The fake server records the config and environment it got here.
process.env.FAKE_SERVER_RECORD = join(root, "fake-server.json");
function serverRecord() {
	return JSON.parse(readFileSync(process.env.FAKE_SERVER_RECORD, "utf8"));
}

const secrets = {
	authentication: {
		jwt: { secret: "${ZYNCBASE_JWT_SECRET}" },
		service: { secret: "${ZYNCBASE_SERVICE_SECRET}" },
	},
};
const spawned = { serverBin, env: false, quiet: true };
// An external URL needs no server, so option handling is testable alone.
const external = {
	config: writeConfig(secrets).path,
	databaseUrl: "ws://127.0.0.1:1/ws",
};

afterEach(() => {
	for (const name of [
		"PORT",
		"ZYNCBASE_JWT_SECRET",
		"ZYNCBASE_STATS_TOKEN",
		"ZYNCBASE_QUIET",
		"ZYNCBASE_SERVER_BIN",
		"FAKE_SERVER_FAIL",
		"FAKE_SERVER_HOLD_STDERR",
	]) {
		delete process.env[name];
	}
});

afterAll(() => rmSync(root, { recursive: true, force: true }));

describe("startZyncBase options", () => {
	test("needs a readable config file", async () => {
		await expect(startZyncBase({})).rejects.toThrow("config must be the path");
		await expect(
			startZyncBase({ config: join(root, "missing.json") }),
		).rejects.toThrow("Cannot read config");
	});

	test("rejects invalid origins before starting", async () => {
		await expect(
			startZyncBase({ ...external, origins: ["not a url"] }),
		).rejects.toThrow();
	});

	test("rejects an ephemeral runtime with a data dir", async () => {
		await expect(
			startZyncBase({
				...external,
				overrides: { ephemeral: true, dataDir: "data/x" },
			}),
		).rejects.toThrow("either ephemeral or dataDir");
	});

	test("rejects an ephemeral runtime against an external server", async () => {
		await expect(
			startZyncBase({ ...external, overrides: { ephemeral: true } }),
		).rejects.toThrow("ephemeral needs a spawned server");
	});

	test("accepts database port 0 and rejects app port 0", async () => {
		await expect(
			startZyncBase({ ...external, overrides: { databasePort: -1 } }),
		).rejects.toThrow("between 0 and 65535");
		await expect(startZyncBase({ ...external, port: 0 })).rejects.toThrow(
			"between 1 and 65535",
		);
	});

	test("env: false ignores the shell", async () => {
		process.env.PORT = "9999";
		process.env.ZYNCBASE_JWT_SECRET = "x".repeat(40);
		const inherited = await startZyncBase(external);
		expect(inherited.port).toBe(9999);
		expect(inherited.jwtSecret).toBe("x".repeat(40));
		const isolated = await startZyncBase({ ...external, env: false });
		expect(isolated.port).toBe(8080);
		// An external server's secret is unknown unless the environment has it.
		expect(() => isolated.jwtSecret).toThrow(
			'authentication.jwt.secret is "${ZYNCBASE_JWT_SECRET}"',
		);
	});

	test("a secret the config does not set throws only when read", async () => {
		const runtime = await startZyncBase({
			...external,
			config: writeConfig({}).path,
		});
		expect(runtime.port).toBe(8080);
		expect(() => runtime.serviceSecret).toThrow(
			"authentication.service.secret is not set",
		);
		expect(() => runtime.statsToken).toThrow("security.statsToken is not set");
	});

	test("external statsToken with env: false throws naming the placeholder", async () => {
		process.env.ZYNCBASE_STATS_TOKEN = "s".repeat(40);
		const runtime = await startZyncBase({
			...external,
			env: false,
			config: writeConfig({
				security: { statsToken: "${ZYNCBASE_STATS_TOKEN}" },
			}).path,
		});
		expect(() => runtime.statsToken).toThrow(
			'security.statsToken is "${ZYNCBASE_STATS_TOKEN}"',
		);
	});
});

describe("config file", () => {
	test("relative paths resolve against its directory", async () => {
		const { dir, path } = writeConfig({
			...secrets,
			schema: "./schema.json",
			authorization: "rules/authorization.json",
			dataDir: "./data",
			migrations: { dir: "${TEST_MIGRATIONS_DIR}" },
			server: { tls: { certFile: "./cert.pem", keyFile: "./key.pem" } },
		});
		process.env.TEST_MIGRATIONS_DIR = "db/migrations";
		const runtime = await startZyncBase({
			...spawned,
			config: relative(process.cwd(), path),
			overrides: { databasePort: 0 },
		});
		try {
			expect(runtime.dataDir).toBe(join(dir, "data"));
			expect(existsSync(runtime.dataDir)).toBe(true);
			const tls = {
				certFile: join(dir, "cert.pem"),
				keyFile: join(dir, "key.pem"),
			};
			expect(runtime.tls).toEqual(tls);
			expect(runtime.databaseUrl).toStartWith("wss://localhost:");
			// The written copy lives elsewhere, so its paths are absolute.
			const { config } = serverRecord();
			expect(config.schema).toBe(join(dir, "schema.json"));
			expect(config.authorization).toBe(join(dir, "rules/authorization.json"));
			expect(config.dataDir).toBe(join(dir, "data"));
			expect(config.migrations.dir).toBe(join(dir, "db/migrations"));
			// TLS pinning keeps the port override.
			expect(config.server).toEqual({ port: 0, tls });
		} finally {
			delete process.env.TEST_MIGRATIONS_DIR;
			await runtime.stop();
		}
	});

	test("default paths are pinned where the server would find them", async () => {
		const withFile = writeConfig(secrets);
		writeFileSync(join(withFile.dir, "schema.json"), "{}");
		const inline = writeConfig({ ...secrets, schema: { store: {} } });
		const without = writeConfig(secrets);
		const seen = [];
		for (const { path } of [withFile, inline, without]) {
			const runtime = await startZyncBase({
				...spawned,
				config: path,
				overrides: { databasePort: 0 },
			});
			seen.push(serverRecord().config);
			await runtime.stop();
		}
		expect(seen[0].schema).toBe(join(withFile.dir, "schema.json"));
		expect(seen[0].dataDir).toBe(join(withFile.dir, "data"));
		expect(seen[1].migrations.dir).toBe(join(inline.dir, "migrations"));
		// No schema.json: the server keeps its implicit schema.
		expect(seen[2].schema).toBeUndefined();
	});

	test("placeholders reach the server unresolved, with generated secrets", async () => {
		const { path } = writeConfig({
			authentication: {
				jwt: { secret: "${ZYNCBASE_JWT_SECRET}", issuer: "${ZYNCBASE_ISSUER}" },
				ticket: { secret: "${ZYNCBASE_TICKET_SECRET}" },
				service: { secret: "${ZYNCBASE_SERVICE_SECRET}" },
				google: {
					clientId: "${ZYNCBASE_GOOGLE_CLIENT_ID}",
					secret: "${ZYNCBASE_GOOGLE_SECRET}",
				},
			},
			security: {
				statsToken: "${ZYNCBASE_STATS_TOKEN}",
			},
		});
		const runtime = await startZyncBase({
			...spawned,
			config: path,
			overrides: { databasePort: 0 },
		});
		try {
			const { config, env } = serverRecord();
			expect(config.authentication.jwt.secret).toBe("${ZYNCBASE_JWT_SECRET}");
			expect(config.security.statsToken).toBe("${ZYNCBASE_STATS_TOKEN}");
			expect(runtime.jwtSecret).toHaveLength(64);
			expect(env.ZYNCBASE_JWT_SECRET).toBe(runtime.jwtSecret);
			expect(env.ZYNCBASE_SERVICE_SECRET).toBe(runtime.serviceSecret);
			expect(runtime.serviceSecret).not.toBe(runtime.jwtSecret);
			expect(runtime.statsToken).toHaveLength(64);
			expect(env.ZYNCBASE_STATS_TOKEN).toBe(runtime.statsToken);
			expect(runtime.statsToken).not.toBe(runtime.jwtSecret);
			expect(runtime.statsToken).not.toBe(runtime.serviceSecret);
			expect(env.ZYNCBASE_TICKET_SECRET).toHaveLength(64);
			expect(env.ZYNCBASE_GOOGLE_SECRET).toHaveLength(64);
			expect(env.ZYNCBASE_GOOGLE_SECRET).not.toBe(runtime.jwtSecret);
			expect(env.ZYNCBASE_GOOGLE_SECRET).not.toBe(runtime.serviceSecret);
			// Only secret fields get generated values.
			expect(env.ZYNCBASE_ISSUER).toBeUndefined();
			expect(env.ZYNCBASE_GOOGLE_CLIENT_ID).toBeUndefined();
		} finally {
			await runtime.stop();
		}
	});

	test("a secret set in the environment is used, not generated", async () => {
		process.env.ZYNCBASE_JWT_SECRET = "s".repeat(40);
		process.env.ZYNCBASE_STATS_TOKEN = "t".repeat(40);
		const { path } = writeConfig({
			...secrets,
			security: { statsToken: "${ZYNCBASE_STATS_TOKEN}" },
		});
		const runtime = await startZyncBase({
			...spawned,
			env: true,
			config: path,
			overrides: { databasePort: 0 },
		});
		try {
			expect(runtime.jwtSecret).toBe("s".repeat(40));
			expect(serverRecord().env.ZYNCBASE_JWT_SECRET).toBe("s".repeat(40));
			expect(runtime.statsToken).toBe("t".repeat(40));
			expect(serverRecord().env.ZYNCBASE_STATS_TOKEN).toBe("t".repeat(40));
			expect(runtime.serviceSecret).toHaveLength(64);
		} finally {
			await runtime.stop();
		}
	});
});

describe("dev overrides", () => {
	test("ephemeral data dir, database port and allowLocalhost are applied and printed", async () => {
		const { dir, path } = writeConfig({
			...secrets,
			dataDir: "./data",
			server: { port: 4321 },
			security: {
				allowLocalhost: false,
				allowedOrigins: ["https://app.example.com"],
			},
			logging: { level: "warn", format: "text" },
		});
		const printed = spyOn(console, "error").mockImplementation(() => {});
		let output = "";
		let runtime: ZyncBaseRuntime;
		try {
			runtime = await startZyncBase({
				...spawned,
				quiet: false,
				config: path,
				overrides: { ephemeral: true, databasePort: 0 },
			});
		} finally {
			output = printed.mock.calls.flat().join("\n");
			printed.mockRestore();
		}
		try {
			const { config } = serverRecord();
			expect(runtime.dataDir).not.toBe(join(dir, "data"));
			expect(config.dataDir).toBe(runtime.dataDir);
			expect(config.server.port).toBe(0);
			expect(runtime.databasePort).toBeGreaterThan(0);
			expect(runtime.databasePort).not.toBe(4321);
			expect(config.security).toEqual({
				allowLocalhost: true,
				allowedOrigins: ["https://app.example.com", "http://localhost:8080"],
			});
			// Port 0 needs the info-level `Listening on` line.
			expect(config.logging).toEqual({ level: "info", format: "text" });
			expect(output).toContain("logging.level: info");
			expect(output).toContain(`dataDir: ${runtime.dataDir} (ephemeral)`);
			expect(output).toContain("server.port: 0");
			expect(output).toContain("security.allowLocalhost: true");
			expect(output).toContain(
				"security.allowedOrigins: + http://localhost:8080",
			);
			expect(output).toContain(
				"generated: ZYNCBASE_JWT_SECRET, ZYNCBASE_SERVICE_SECRET",
			);
			expect(output).not.toContain(runtime.jwtSecret);
		} finally {
			await runtime.stop();
		}
		expect(existsSync(runtime.dataDir)).toBe(false);
	});

	test("reset removes the config's data dir first", async () => {
		const { dir, path } = writeConfig(secrets);
		mkdirSync(join(dir, "data"));
		writeFileSync(join(dir, "data", "stale"), "");
		const runtime = await startZyncBase({
			...spawned,
			config: path,
			overrides: { reset: true, databasePort: 0 },
		});
		try {
			expect(runtime.dataDir).toBe(join(dir, "data"));
			expect(existsSync(join(dir, "data", "stale"))).toBe(false);
			expect(serverRecord().config.dataDir).toBe(join(dir, "data"));
		} finally {
			await runtime.stop();
		}
	});

	test("app origins reach the server, once each", async () => {
		const { path } = writeConfig({
			...secrets,
			security: { allowedOrigins: ["https://app.example.com"] },
		});
		const runtime = await startZyncBase({
			...spawned,
			config: path,
			origins: ["https://tunnel.example.dev", "https://app.example.com"],
			overrides: { databasePort: 0 },
		});
		try {
			expect(serverRecord().config.security.allowedOrigins).toEqual([
				"https://app.example.com",
				"https://tunnel.example.dev",
			]);
		} finally {
			await runtime.stop();
		}
	});

	test("a data dir override resolves against the working directory", async () => {
		const { path } = writeConfig({ ...secrets, dataDir: "./data" });
		const custom = join(root, `custom-data-${apps}`);
		const runtime = await startZyncBase({
			...spawned,
			config: path,
			overrides: { dataDir: relative(process.cwd(), custom), databasePort: 0 },
		});
		try {
			expect(runtime.dataDir).toBe(custom);
			expect(serverRecord().config.dataDir).toBe(custom);
		} finally {
			await runtime.stop();
		}
	});
});

describe("test runtime", () => {
	test("test: true is quiet, ephemeral, on port 0, and ignores the shell", async () => {
		process.env.PORT = "9999";
		process.env.ZYNCBASE_STATS_TOKEN = "from-shell";
		// The binary variables still apply when the rest of the shell is ignored.
		process.env.ZYNCBASE_SERVER_BIN = serverBin;
		const { dir, path } = writeConfig({
			...secrets,
			server: { port: 4321 },
			security: { statsToken: "${ZYNCBASE_STATS_TOKEN}" },
		});
		const runtime = await startZyncBase({ config: path, test: true });
		try {
			expect(runtime.quiet).toBe(true);
			expect(runtime.port).toBe(8080);
			expect(serverRecord().config.server.port).toBe(0);
			expect(runtime.statsToken).toHaveLength(64);
			expect(runtime.statsToken).not.toBe("from-shell");
			expect(serverRecord().env.ZYNCBASE_STATS_TOKEN).toBe(runtime.statsToken);
			expect(runtime.databasePort).toBeGreaterThan(0);
			expect(runtime.databasePort).not.toBe(4321);
			expect(runtime.dataDir).not.toBe(join(dir, "data"));
			expect(existsSync(runtime.dataDir)).toBe(true);
		} finally {
			await runtime.stop();
		}
		expect(existsSync(runtime.dataDir)).toBe(false);
	});

	test("options the caller sets win over the test defaults", async () => {
		process.env.PORT = "9999";
		const { path } = writeConfig(secrets);
		const dataDir = join(root, `test-data-${apps}`);
		const runtime = await startZyncBase({
			config: path,
			serverBin,
			test: true,
			env: true,
			overrides: { dataDir },
		});
		try {
			expect(runtime.port).toBe(9999);
			expect(runtime.dataDir).toBe(dataDir);
		} finally {
			await runtime.stop();
		}
		// Not ephemeral: the caller's data dir survives stop().
		expect(existsSync(dataDir)).toBe(true);
	});

	test("test: true rejects an external server", async () => {
		await expect(startZyncBase({ ...external, test: true })).rejects.toThrow(
			"test: true starts its own server",
		);
	});

	test("a quiet server that fails to start reports its log", async () => {
		const message = "authorization.json: missing namespaces";
		process.env.FAKE_SERVER_FAIL = message;
		const { path } = writeConfig(secrets);
		const logged = JSON.stringify({ level: "error", msg: message });
		// Port 0 waits for the port line; a fixed port waits for a connection.
		for (const databasePort of [0, 1]) {
			await expect(
				startZyncBase({
					...spawned,
					config: path,
					overrides: { databasePort },
				}),
			).rejects.toThrow(`Server log:\n${logged}`);
		}
	});

	test("a descendant holding stderr open does not stall a failed start", async () => {
		const message = "authorization.json: missing namespaces";
		process.env.FAKE_SERVER_FAIL = message;
		process.env.FAKE_SERVER_HOLD_STDERR = "5";
		const { path } = writeConfig(secrets);
		const started = Date.now();
		await expect(
			startZyncBase({
				...spawned,
				config: path,
				overrides: { databasePort: 0 },
			}),
		).rejects.toThrow(
			`Server log:\n${JSON.stringify({ level: "error", msg: message })}`,
		);
		expect(Date.now() - started).toBeLessThan(4_000);
	});

	test("a missing binary fails without waiting for a log", async () => {
		const { path } = writeConfig(secrets);
		const started = Date.now();
		await expect(
			startZyncBase({
				...spawned,
				serverBin: join(root, "no-such-zyncbase"),
				config: path,
				overrides: { databasePort: 0 },
			}),
		).rejects.toThrow("ENOENT");
		expect(Date.now() - started).toBeLessThan(5_000);
	});
});

describe("LAN origins", () => {
	test("a wildcard host adds every LAN address to both origin lists", async () => {
		const lan = Object.values(networkInterfaces())
			.flat()
			.filter((address) => address?.family === "IPv4" && !address.internal)
			.map((address) => `http://${address.address}:8080`);
		const { path } = writeConfig({
			...secrets,
			security: { allowedOrigins: ["https://app.example.com"] },
		});
		const runtime = await startZyncBase({
			...spawned,
			config: path,
			overrides: { host: "0.0.0.0", databasePort: 0 },
		});
		try {
			const { config } = serverRecord();
			expect(config.server.host).toBe("0.0.0.0");
			expect(config.security.allowedOrigins).toEqual([
				"https://app.example.com",
				"http://localhost:8080",
				...lan,
			]);
			expect(runtime.host).toBe("0.0.0.0");
			expect(runtime.origins).toEqual(["http://localhost:8080", ...lan]);
		} finally {
			await runtime.stop();
		}
	});

	test("a LAN address adds itself and loopback adds nothing", async () => {
		const lan = await startZyncBase({
			...external,
			env: false,
			overrides: { host: "192.168.1.20" },
		});
		expect(lan.origins).toEqual([
			"http://localhost:8080",
			"http://192.168.1.20:8080",
		]);
		const local = await startZyncBase({
			...external,
			env: false,
			overrides: { host: "127.0.0.1" },
		});
		expect(local.origins).toEqual(["http://localhost:8080"]);
	});
});

describe("zyncbase dev --run", () => {
	/** Runs the CLI quietly and returns its exit code. */
	async function runCli(args) {
		process.env.ZYNCBASE_QUIET = "1";
		const log = spyOn(console, "log").mockImplementation(() => {});
		try {
			await runDevCli(args, { serverBin });
			return process.exitCode;
		} finally {
			log.mockRestore();
			process.exitCode = 0;
		}
	}
	const command = (...args) =>
		[process.execPath, fixture("record-env.ts"), ...args]
			.map((arg) => JSON.stringify(arg))
			.join(" ");

	test("every command starts after ZyncBase with its environment", async () => {
		const { dir, path } = writeConfig(secrets);
		const first = join(dir, "first.json");
		const second = join(dir, "second.json");
		// The first exits 0 once the second runs; the second exits 130 when
		// stopped, which must not replace the first command's code.
		const code = await runCli([
			"--config",
			path,
			"--db-port",
			"0",
			"--run",
			command(first, second),
			"--run",
			command(second),
		]);
		expect(code).toBe(0);
		const server = serverRecord().env;
		for (const file of [first, second]) {
			const { env } = JSON.parse(readFileSync(file, "utf8"));
			expect(env.ZYNCBASE_JWT_SECRET).toBe(server.ZYNCBASE_JWT_SECRET);
			expect(env.ZYNCBASE_SERVICE_SECRET).toBe(server.ZYNCBASE_SERVICE_SECRET);
			expect(env.ZYNCBASE_URL).toMatch(/^ws:\/\/127\.0\.0\.1:\d+\/ws$/);
			expect(env.ZYNCBASE_DATA_DIR).toBe(join(dir, "data"));
		}
	});

	test("the first command to exit sets the code and stops the rest", async () => {
		const { dir, path } = writeConfig(secrets);
		const code = await runCli([
			"--config",
			path,
			"--db-port",
			"0",
			"--run",
			"exit 3",
			"--run",
			command(join(dir, "running.json")),
		]);
		expect(code).toBe(3);
	});

	test("a stop reaches what a command left running after it exited", async () => {
		const { dir, path } = writeConfig(secrets);
		const out = join(dir, "orphan.json");
		const orphan = [process.execPath, fixture("orphan.ts"), out]
			.map((arg) => JSON.stringify(arg))
			.join(" ");
		const code = await runCli([
			"--config",
			path,
			"--db-port",
			"0",
			"--run",
			orphan,
		]);
		expect(code).toBe(0);
		const { pid } = JSON.parse(readFileSync(out, "utf8"));
		const alive = () => {
			try {
				process.kill(pid, 0);
				return true;
			} catch {
				return false;
			}
		};
		try {
			const deadline = Date.now() + 10_000;
			while (alive() && Date.now() < deadline) await Bun.sleep(50);
			expect(alive()).toBe(false);
		} finally {
			if (alive()) process.kill(pid, "SIGKILL");
		}
	});

	test("a command that ignores SIGINT is reported and killed", async () => {
		const { path } = writeConfig(secrets);
		const written: string[] = [];
		const spy = spyOn(process.stderr, "write").mockImplementation(((
			chunk: string | Uint8Array,
		) => {
			written.push(String(chunk));
			return true;
		}) as typeof process.stderr.write);
		const started = Date.now();
		try {
			const code = await runCli([
				"--config",
				path,
				"--db-port",
				"0",
				"--run",
				`trap "" INT; while :; do sleep 1; done`,
				"--run",
				"exit 3",
			]);
			expect(code).toBe(3);
		} finally {
			spy.mockRestore();
		}
		expect(Date.now() - started).toBeLessThan(15_000);
		expect(written.join("")).toContain("did not stop after SIGINT");
	});

	test("rejects the old -- form", async () => {
		await expect(
			runDevCli(["--config", "x.json", "--", "bun"]),
		).rejects.toThrow("Unexpected argument: --");
	});
});

describe("watchTargets", () => {
	test("covers every file the server reads", () => {
		const targets = watchTargets("/app/zyncbase-config.json", {
			schema: "/app/schema.json",
			authorization: "/app/auth.json",
			migrations: { dir: "/app/migrations" },
			server: { tls: { certFile: "/app/cert.pem", keyFile: "/app/key.pem" } },
		});
		expect(targets.files).toEqual([
			"/app/zyncbase-config.json",
			"/app/schema.json",
			"/app/auth.json",
			"/app/cert.pem",
			"/app/key.pem",
		]);
		expect(targets.dirs).toEqual(["/app/migrations"]);
	});

	test("derives the default migrations dir and skips inline schemas", () => {
		expect(
			watchTargets("/app/config.json", { schema: "/app/schema.json" }),
		).toEqual({
			files: ["/app/config.json", "/app/schema.json"],
			dirs: ["/app/migrations"],
		});
		expect(watchTargets("/app/config.json", { schema: { store: {} } })).toEqual(
			{
				files: ["/app/config.json"],
				dirs: [],
			},
		);
	});
});

describe("zyncbase dev --watch", () => {
	/** Runs the CLI quietly and returns its exit code. */
	async function runCli(args) {
		process.env.ZYNCBASE_QUIET = "1";
		const log = spyOn(console, "log").mockImplementation(() => {});
		try {
			await runDevCli(args, { serverBin });
			return process.exitCode;
		} finally {
			log.mockRestore();
			process.exitCode = 0;
		}
	}
	const recordPath = () => process.env.FAKE_SERVER_RECORD as string;
	const record = () => JSON.parse(readFileSync(recordPath(), "utf8"));
	const starts = () => {
		const file = process.env.FAKE_SERVER_STARTS;
		if (file === undefined || !existsSync(file)) return 0;
		return readFileSync(file, "utf8").trim().split("\n").filter(Boolean).length;
	};
	async function waitFor(
		predicate: () => boolean,
		label: string,
	): Promise<void> {
		const deadline = Date.now() + 10_000;
		while (Date.now() < deadline) {
			if (predicate()) return;
			await Bun.sleep(25);
		}
		throw new Error(`Timed out waiting for ${label}`);
	}
	const clearSecrets = () => {
		delete process.env.ZYNCBASE_JWT_SECRET;
		delete process.env.ZYNCBASE_SERVICE_SECRET;
		delete process.env.ZYNCBASE_STATS_TOKEN;
	};

	test("propagates a run command's exit code", async () => {
		const { path } = writeConfig(secrets);
		expect(
			await runCli([
				"--config",
				path,
				"--db-port",
				"0",
				"--watch",
				"--run",
				"exit 4",
			]),
		).toBe(4);
	});

	test("restarts on schema changes, keeping commands, secrets, and data", async () => {
		const { dir, path } = writeConfig({ ...secrets, schema: "./schema.json" });
		const schemaPath = join(dir, "schema.json");
		writeFileSync(schemaPath, "{}");
		process.env.FAKE_SERVER_STARTS = join(dir, "starts.txt");
		const runLog = join(dir, "runs.txt");
		const run = runCli([
			"--config",
			path,
			"--db-port",
			"0",
			"--watch",
			"--ephemeral",
			"--run",
			`echo run >> ${JSON.stringify(runLog)}; sleep 1.6`,
		]);
		try {
			// The run command starts after the watchers are armed.
			await waitFor(() => existsSync(runLog), "the run command");
			const first = record();
			const baseline = starts();

			writeFileSync(
				schemaPath,
				JSON.stringify({ version: "2.0.0", store: {} }),
			);
			await waitFor(() => starts() > baseline, "the restart");

			const second = record();
			expect(second.env.ZYNCBASE_JWT_SECRET).toBe(
				first.env.ZYNCBASE_JWT_SECRET,
			);
			expect(second.config.dataDir).toBe(first.config.dataDir);
			expect(await run).toBe(0);
			// The --run command was not restarted by the database restart.
			expect(readFileSync(runLog, "utf8").trim().split("\n")).toHaveLength(1);
			// The pinned ephemeral directory is removed at the end.
			expect(existsSync(first.config.dataDir)).toBe(false);
		} finally {
			await run.catch(() => {});
			delete process.env.FAKE_SERVER_STARTS;
			clearSecrets();
		}
	});

	test("keeps watching after an invalid config", async () => {
		const { dir, path } = writeConfig({ ...secrets, schema: "./schema.json" });
		const good = JSON.stringify({ ...secrets, schema: "./schema.json" });
		writeFileSync(path, good);
		process.env.FAKE_SERVER_STARTS = join(dir, "starts.txt");
		const runLog = join(dir, "runs.txt");
		const run = runCli([
			"--config",
			path,
			"--db-port",
			"0",
			"--watch",
			"--run",
			`echo run >> ${JSON.stringify(runLog)}; sleep 1.4`,
		]);
		try {
			// The run command starts after the watchers are armed.
			await waitFor(() => existsSync(runLog), "the run command");
			const baseline = starts();

			writeFileSync(path, "{ broken");
			await Bun.sleep(350);
			writeFileSync(path, good);
			await waitFor(() => starts() > baseline, "the restart");

			expect(await run).toBe(0);
			// The failed restart did not make the next one restart the command.
			expect(readFileSync(runLog, "utf8").trim().split("\n")).toHaveLength(1);
		} finally {
			await run.catch(() => {});
			delete process.env.FAKE_SERVER_STARTS;
			clearSecrets();
		}
	});

	test("a migration failure suggests reset or migrate", () => {
		const hint = migrationHint(
			new Error("MigrationRequired"),
			"/app/config.json",
			{ dataDir: "/app/data" },
		);
		expect(hint).toContain("--reset");
		expect(hint).toContain("wipes the config's data directory");
		expect(hint).toContain(
			"migrate new <name> --config /app/config.json --data-dir /app/data",
		);
	});

	test("quotes paths with spaces", () => {
		const hint = migrationHint(
			new Error("MigrationRequired"),
			"/app/my config.json",
			{ dataDir: "/tmp/my data" },
		);
		expect(hint).toContain("--config '/app/my config.json'");
		expect(hint).toContain("--data-dir '/tmp/my data'");
	});

	test("a nullish error is not a migration hint", () => {
		expect(migrationHint(null, "/app/config.json")).toBeUndefined();
		expect(migrationHint(undefined, "/app/config.json")).toBeUndefined();
	});

	test("an ephemeral session suggests --ephemeral instead of --reset", () => {
		const hint = migrationHint(
			new Error("MigrationRequired"),
			"/app/config.json",
			{ dataDir: "/tmp/data", ephemeral: true },
		);
		expect(hint).toContain(
			"zyncbase dev --ephemeral --config /app/config.json",
		);
		expect(hint).not.toContain("--reset");
	});

	test("detects migration identifiers in the captured log tail", () => {
		const error = Object.assign(new Error("ZyncBase exited with code 1"), {
			serverLog: ['{"level":"error","msg":"MigrationRequired"}'],
		});
		expect(migrationHint(error, "/app/config.json")).toContain("--reset");
	});

	test("an unrelated startup failure prints no migration hint", () => {
		expect(
			migrationHint(
				new Error("authorization.json: missing namespaces"),
				"/app/config.json",
			),
		).toBeUndefined();
	});
});

describe("runtime lifecycle", () => {
	test("stop runs onStop callbacks newest first, once", async () => {
		const runtime = await startZyncBase(external);
		const order = [];
		runtime.onStop(() => order.push("server"));
		runtime.onStop(async () => {
			await Bun.sleep(10);
			order.push("workers");
		});
		const first = runtime.stop();
		const second = runtime.stop();
		expect(second).toBe(first);
		await second;
		expect(order).toEqual(["workers", "server"]);
		await runtime.stop();
		expect(order).toEqual(["workers", "server"]);
	});

	test("a callback that calls stop() joins the same shutdown", async () => {
		const runtime = await startZyncBase(external);
		let calls = 0;
		runtime.onStop(() => {
			calls++;
			if (calls === 1) runtime.stop().catch(() => {});
		});
		await runtime.stop();
		expect(calls).toBe(1);
	});

	test("a failing callback does not skip the others", async () => {
		const runtime = await startZyncBase(external);
		const ran = [];
		runtime.onStop(() => ran.push("first"));
		runtime.onStop(() => {
			throw new Error("boom");
		});
		await expect(runtime.stop()).rejects.toThrow("boom");
		expect(ran).toEqual(["first"]);
	});

	test("stopped runtimes leave no signal listener behind", async () => {
		const before = process.listenerCount("SIGTERM");
		const [a, b] = await Promise.all([
			startZyncBase(external),
			startZyncBase(external),
		]);
		a.stopOnSignals();
		b.stopOnSignals();
		expect(process.listenerCount("SIGTERM")).toBe(before + 1);
		await a.stop();
		expect(process.listenerCount("SIGTERM")).toBe(before + 1);
		await b.stop();
		expect(process.listenerCount("SIGTERM")).toBe(before);
		b.stopOnSignals();
		expect(process.listenerCount("SIGTERM")).toBe(before);
	});

	/** Runs fixtures/signals.ts, sends SIGTERM once it is ready, and collects its output. */
	async function signalRuntimes(mode = "") {
		const child = Bun.spawn(
			[process.execPath, fixture("signals.ts"), external.config, mode],
			{ stdout: "pipe", stderr: "ignore" },
		);
		const reader = child.stdout.getReader();
		const decoder = new TextDecoder();
		let output = "";
		let signalled = false;
		for (;;) {
			const { done, value } = await reader.read();
			if (done) break;
			output += decoder.decode(value, { stream: true });
			if (!signalled && output.includes("ready\n")) {
				signalled = true;
				child.kill("SIGTERM");
			}
		}
		return {
			code: await child.exited,
			lines: output.split("\n").filter(Boolean),
		};
	}

	test("a signal stops every running runtime before exiting", async () => {
		const { code, lines } = await signalRuntimes();
		expect(code).toBe(0);
		expect(lines).toEqual(["stopped 0", "ready", "stopped 1", "stopped 2"]);
	});

	test("a signal exits 1 when any runtime fails to stop", async () => {
		const { code, lines } = await signalRuntimes("fail");
		expect(code).toBe(1);
		expect(lines).toContain("stopped 1");
		expect(lines).toContain("stopped 2");
	});
});
