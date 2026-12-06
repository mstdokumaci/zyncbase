import { afterEach, expect, setDefaultTimeout, test } from "bun:test";
import { existsSync, mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import type { AuthConfig } from "@zyncbase/client";
import {
	createTestRuntime,
	decodeJwt,
	type TestRuntime,
	type TestRuntimeOptions,
} from "../src/index.js";

setDefaultTimeout(60_000);

const config = join(import.meta.dir, "../test/fixtures/zyncbase-config.json");

let runtimes: TestRuntime[] = [];
async function runtime(
	options: Partial<TestRuntimeOptions> = {},
): Promise<TestRuntime> {
	const rt = await createTestRuntime({ config, ...options });
	runtimes.push(rt);
	return rt;
}

afterEach(async () => {
	const current = runtimes;
	runtimes = [];
	await Promise.all(current.map((rt) => rt.stop()));
});

function tokenOf(auth: AuthConfig): string {
	if (!("token" in auth) || auth.token === undefined) {
		throw new Error("expected a token");
	}
	return auth.token;
}

test("starts on a free port with generated secrets", async () => {
	const rt = await runtime();
	expect(rt.databasePort).toBeGreaterThan(0);
	expect(rt.url).toMatch(/^ws:\/\/127\.0\.0\.1:\d+/);
	expect(rt.jwtSecret.length).toBeGreaterThanOrEqual(32);
	expect(rt.serviceSecret.length).toBeGreaterThanOrEqual(32);
});

test("mints user and service tokens", async () => {
	const rt = await runtime();
	const user = decodeJwt(
		tokenOf(rt.userAuth({ sub: "u:alice", claims: { role: "member" } })),
	);
	expect(user.sub).toBe("u:alice");
	expect(user.role).toBe("member");

	const service = rt.serviceAuth({ sub: "service:worker" });
	if (!("tokenProvider" in service) || !service.tokenProvider) {
		throw new Error("expected a token provider");
	}
	const serviceToken = await service.tokenProvider();
	expect(decodeJwt(serviceToken).sub).toBe("service:worker");
});

test("connect is cleaned up on stop", async () => {
	const rt = await runtime();
	const client = await rt.connect({ auth: rt.anonymousAuth() });
	expect(client.status).toBe("connected");
	const dataDir = rt.dataDir;
	await rt.stop();
	expect(client.status).toBe("disconnected");
	expect(existsSync(dataDir)).toBe(false);
});

test("stop is idempotent", async () => {
	const rt = await runtime();
	let firstDone = false;
	const first = rt.stop().then(() => {
		firstDone = true;
	});
	await rt.stop();
	expect(firstDone).toBe(true);
	await first;
});

test("an explicit dataDir is kept", async () => {
	const dir = mkdtempSync(join(tmpdir(), "zyncbase-testing-"));
	try {
		const rt = await runtime({ overrides: { dataDir: dir } });
		await rt.stop();
		expect(existsSync(dir)).toBe(true);
	} finally {
		rmSync(dir, { recursive: true, force: true });
	}
});

test("parallel runtimes are isolated", async () => {
	const [a, b] = await Promise.all([runtime(), runtime()]);
	expect(a.databasePort).not.toBe(b.databasePort);
	expect(a.dataDir).not.toBe(b.dataDir);
});

test("an unreadable config rejects", async () => {
	await expect(
		createTestRuntime({ config: join(import.meta.dir, "missing.json") }),
	).rejects.toThrow(/config/i);
});
