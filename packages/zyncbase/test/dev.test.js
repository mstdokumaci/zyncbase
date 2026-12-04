import { afterEach, describe, expect, test } from "bun:test";
import { startZyncBase } from "../lib/dev.js";

// An external URL needs no server binary, so the runtime surface is testable here.
const external = { schema: "unused.json", databaseUrl: "ws://127.0.0.1:1/ws" };

describe("startZyncBase", () => {
	afterEach(() => {
		delete process.env.PORT;
		delete process.env.ZYNCBASE_JWT_SECRET;
	});

	test("rejects invalid origins before starting", async () => {
		await expect(
			startZyncBase({
				name: "invalid-origins",
				schema: "unused.json",
				origins: ["not a url"],
			}),
		).rejects.toThrow();
	});

	test("rejects an ephemeral runtime with a data dir", async () => {
		await expect(
			startZyncBase({ ...external, ephemeral: true, dataDir: "data/x" }),
		).rejects.toThrow("either ephemeral or dataDir");
	});

	test("rejects an ephemeral runtime against an external server", async () => {
		await expect(
			startZyncBase({ ...external, ephemeral: true }),
		).rejects.toThrow("ephemeral needs a spawned server");
	});

	test("accepts database port 0 and rejects app port 0", async () => {
		await expect(
			startZyncBase({ ...external, databasePort: -1 }),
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
		expect(isolated.jwtSecret).not.toBe("x".repeat(40));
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
