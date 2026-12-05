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
	realpathSync,
	rmSync,
	writeFileSync,
} from "node:fs";
import { networkInterfaces, tmpdir } from "node:os";
import { join, relative } from "node:path";
import { fileURLToPath } from "node:url";
import { runDevCli, startZyncBase } from "../lib/dev.js";

// Each test spawns a fake server and commands; process startup can be slow.
setDefaultTimeout(30_000);

const fixture = (name) =>
	fileURLToPath(new URL(`./fixtures/${name}`, import.meta.url));
const root = mkdtempSync(join(tmpdir(), "zyncbase-dev-test-"));
const serverBin = join(root, "fake-zyncbase");
writeFileSync(
	serverBin,
	`#!/bin/sh\nexec "${process.execPath}" "${fixture("fake-server.js")}" "$@"\n`,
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

/** What the fake server saw: its cwd, the config it read, its environment. */
function serverRecord(dir) {
	return JSON.parse(readFileSync(join(dir, "fake-server.json"), "utf8"));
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
	for (const name of ["PORT", "ZYNCBASE_JWT_SECRET", "ZYNCBASE_QUIET"]) {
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
		expect(isolated.jwtSecret).toBeUndefined();
	});
});

describe("config file", () => {
	test("relative paths resolve against its directory, where the server runs", async () => {
		const { dir, path } = writeConfig({
			...secrets,
			schema: "./schema.json",
			dataDir: "./data",
			server: { tls: { certFile: "./cert.pem", keyFile: "./key.pem" } },
		});
		const runtime = await startZyncBase({
			...spawned,
			config: relative(process.cwd(), path),
			overrides: { databasePort: 0 },
		});
		try {
			expect(runtime.dataDir).toBe(join(dir, "data"));
			expect(existsSync(runtime.dataDir)).toBe(true);
			expect(runtime.tls).toEqual({
				certFile: join(dir, "cert.pem"),
				keyFile: join(dir, "key.pem"),
			});
			expect(runtime.databaseUrl).toStartWith("wss://localhost:");
			const record = serverRecord(dir);
			expect(realpathSync(record.cwd)).toBe(realpathSync(dir));
			expect(record.config.schema).toBe("./schema.json");
			expect(record.config.dataDir).toBe("./data");
			expect(record.config.server.tls.certFile).toBe("./cert.pem");
		} finally {
			await runtime.stop();
		}
	});

	test("placeholders reach the server unresolved, with generated secrets", async () => {
		const { dir, path } = writeConfig({
			authentication: {
				jwt: { secret: "${ZYNCBASE_JWT_SECRET}", issuer: "${ZYNCBASE_ISSUER}" },
				ticket: { secret: "${ZYNCBASE_TICKET_SECRET}" },
				service: { secret: "${ZYNCBASE_SERVICE_SECRET}" },
			},
		});
		const runtime = await startZyncBase({
			...spawned,
			config: path,
			overrides: { databasePort: 0 },
		});
		try {
			const { config, env } = serverRecord(dir);
			expect(config.authentication.jwt.secret).toBe("${ZYNCBASE_JWT_SECRET}");
			expect(runtime.jwtSecret).toHaveLength(64);
			expect(env.ZYNCBASE_JWT_SECRET).toBe(runtime.jwtSecret);
			expect(env.ZYNCBASE_SERVICE_SECRET).toBe(runtime.serviceSecret);
			expect(runtime.serviceSecret).not.toBe(runtime.jwtSecret);
			expect(env.ZYNCBASE_TICKET_SECRET).toHaveLength(64);
			// Only secret fields get generated values.
			expect(env.ZYNCBASE_ISSUER).toBeUndefined();
		} finally {
			await runtime.stop();
		}
	});

	test("a secret set in the environment is used, not generated", async () => {
		process.env.ZYNCBASE_JWT_SECRET = "s".repeat(40);
		const { dir, path } = writeConfig(secrets);
		const runtime = await startZyncBase({
			...spawned,
			env: true,
			config: path,
			overrides: { databasePort: 0 },
		});
		try {
			expect(runtime.jwtSecret).toBe("s".repeat(40));
			expect(serverRecord(dir).env.ZYNCBASE_JWT_SECRET).toBe("s".repeat(40));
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
		});
		const printed = spyOn(console, "error").mockImplementation(() => {});
		let output;
		let runtime;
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
			const { config } = serverRecord(dir);
			expect(runtime.dataDir).not.toBe(join(dir, "data"));
			expect(config.dataDir).toBe(runtime.dataDir);
			expect(config.server.port).toBe(0);
			expect(runtime.databasePort).toBeGreaterThan(0);
			expect(runtime.databasePort).not.toBe(4321);
			expect(config.security).toEqual({
				allowLocalhost: true,
				allowedOrigins: ["https://app.example.com", "http://localhost:8080"],
			});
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
			expect(serverRecord(dir).config.dataDir).toBeUndefined();
		} finally {
			await runtime.stop();
		}
	});

	test("app origins reach the server, once each", async () => {
		const { dir, path } = writeConfig({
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
			expect(serverRecord(dir).config.security.allowedOrigins).toEqual([
				"https://app.example.com",
				"https://tunnel.example.dev",
			]);
		} finally {
			await runtime.stop();
		}
	});

	test("a data dir override resolves against the working directory", async () => {
		const { dir, path } = writeConfig({ ...secrets, dataDir: "./data" });
		const custom = join(root, `custom-data-${apps}`);
		const runtime = await startZyncBase({
			...spawned,
			config: path,
			overrides: { dataDir: relative(process.cwd(), custom), databasePort: 0 },
		});
		try {
			expect(runtime.dataDir).toBe(custom);
			expect(serverRecord(dir).config.dataDir).toBe(custom);
		} finally {
			await runtime.stop();
		}
	});
});

describe("LAN origins", () => {
	test("a wildcard host adds every LAN address to both origin lists", async () => {
		const lan = Object.values(networkInterfaces())
			.flat()
			.filter((address) => address?.family === "IPv4" && !address.internal)
			.map((address) => `http://${address.address}:8080`);
		const { dir, path } = writeConfig({
			...secrets,
			security: { allowedOrigins: ["https://app.example.com"] },
		});
		const runtime = await startZyncBase({
			...spawned,
			config: path,
			overrides: { host: "0.0.0.0", databasePort: 0 },
		});
		try {
			const { config } = serverRecord(dir);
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
		[process.execPath, fixture("record-env.js"), ...args]
			.map((arg) => JSON.stringify(arg))
			.join(" ");

	test("every command starts after ZyncBase with its environment", async () => {
		const { dir, path } = writeConfig(secrets);
		const first = join(dir, "first.json");
		const second = join(dir, "second.json");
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
		const server = serverRecord(dir).env;
		for (const file of [first, second]) {
			const env = JSON.parse(readFileSync(file, "utf8"));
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

	test("rejects the old -- form", async () => {
		await expect(
			runDevCli(["--config", "x.json", "--", "bun"]),
		).rejects.toThrow("Unexpected argument: --");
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
});
