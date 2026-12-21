// biome-ignore-all lint/suspicious/noTemplateCurlyInString: config placeholders are literal `${NAME}` strings.
// @zyncbase/testing against the real server. Its pure helpers are unit-tested
// in sdk/typescript/testing, so `bun test sdk` never needs a binary.
import {
	afterAll,
	afterEach,
	beforeAll,
	expect,
	setDefaultTimeout,
	test,
} from "bun:test";
import { existsSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import type { AuthConfig } from "@zyncbase/client";
import {
	createTestRuntime,
	decodeJwt,
	dropSockets,
	nextPresence,
	once,
	recordWebSockets,
	subscribeRows,
	type TestRuntime,
	type TestRuntimeOptions,
} from "@zyncbase/testing";
import { buildServerIfNeeded, SERVER_BIN } from "./harness";

setDefaultTimeout(60_000);

const config = join(import.meta.dir, "../testing-config.json");

// Shared by the waiter tests; the runtime tests start their own.
let shared: TestRuntime;
beforeAll(
	async () => {
		buildServerIfNeeded();
		shared = await createTestRuntime({ config, serverBin: SERVER_BIN });
	},
	{ timeout: 300_000 },
);
afterAll(() => shared?.stop());

let runtimes: TestRuntime[] = [];
async function runtime(
	options: Partial<TestRuntimeOptions> = {},
): Promise<TestRuntime> {
	const rt = await createTestRuntime({
		config,
		serverBin: SERVER_BIN,
		...options,
	});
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

test("auto-generates security.statsToken placeholder and serves /metrics", async () => {
	const dir = mkdtempSync(join(tmpdir(), "zyncbase-stats-token-"));
	const configPath = join(dir, "zyncbase-config.json");
	writeFileSync(
		configPath,
		JSON.stringify({
			authentication: {
				jwt: { secret: "${ZYNCBASE_JWT_SECRET}" },
				service: { secret: "${ZYNCBASE_SERVICE_SECRET}" },
			},
			security: {
				statsToken: "${ZYNCBASE_STATS_TOKEN}",
			},
		}),
	);
	const saved = process.env.ZYNCBASE_STATS_TOKEN;
	process.env.ZYNCBASE_STATS_TOKEN = "from-shell";
	try {
		const rt = await runtime({ config: configPath });
		expect(rt.statsToken).toHaveLength(64);
		expect(rt.statsToken).not.toBe("from-shell");

		const unauth = await fetch(`http://127.0.0.1:${rt.databasePort}/metrics`);
		expect(unauth.status).toBe(401);

		const ok = await fetch(`http://127.0.0.1:${rt.databasePort}/metrics`, {
			headers: { Authorization: `Bearer ${rt.statsToken}` },
		});
		expect(ok.status).toBe(200);
		expect(await ok.text()).toContain("zyncbase_uptime_seconds");
	} finally {
		if (saved === undefined) delete process.env.ZYNCBASE_STATS_TOKEN;
		else process.env.ZYNCBASE_STATS_TOKEN = saved;
		rmSync(dir, { recursive: true, force: true });
	}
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
	if (serviceToken === null) throw new Error("expected a service token");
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

test("connect rejects once stop has disconnected the clients", async () => {
	const rt = await runtime();
	let late: Promise<unknown> | undefined;
	// Callbacks run newest first, so this one runs before the client cleanup.
	rt.onStop(() => {
		late = rt.connect({ auth: rt.anonymousAuth() }).then(
			(client) => client.status,
			(error: Error) => error.message,
		);
	});
	await rt.stop();
	// Created during shutdown, so stop() ended it before resolving.
	expect(await late).not.toBe("connected");
	await expect(rt.connect({ auth: rt.anonymousAuth() })).rejects.toThrow(
		"connect() after stop()",
	);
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
		createTestRuntime({
			config: join(import.meta.dir, "missing.json"),
			serverBin: SERVER_BIN,
		}),
	).rejects.toThrow(/config/i);
});

test("subscribeRows resolves on matching rows and times out", async () => {
	const writer = await shared.connect({ auth: shared.anonymousAuth() });
	const reader = await shared.connect({ auth: shared.anonymousAuth() });
	const owner = crypto.randomUUID();
	const rows = await subscribeRows(reader, "tasks", {
		where: { owner: { eq: owner } },
	});
	expect(rows.rows).toEqual([]);

	await writer.store.create("tasks", { status: "active", owner });
	const matched = await rows.next((current) => current.length === 1);
	expect(matched[0]).toMatchObject({ status: "active", owner });

	await expect(
		rows.next((current) => current.length === 2, { timeoutMs: 100 }),
	).rejects.toThrow(/Timed out after 100ms waiting for rows in "tasks"/);
	rows.unsubscribe();
});

test("subscribeRows resolves immediately and rejects waiters on unsubscribe", async () => {
	const reader = await shared.connect({ auth: shared.anonymousAuth() });
	const rows = await subscribeRows(reader, "tasks", {});
	await expect(rows.next(() => true)).resolves.toBeDefined();

	const pending = rows.next(() => false);
	rows.unsubscribe();
	await expect(pending).rejects.toThrow("unsubscribed");
});

test("nextPresence waits for another user", async () => {
	const alice = await shared.connect({
		auth: shared.userAuth({ sub: "u:alice" }),
	});
	const bob = await shared.connect({ auth: shared.userAuth({ sub: "u:bob" }) });
	await alice.presence.set({ status: "online" });

	const users = await nextPresence(
		bob,
		(current) => current.some((entry) => entry.data.status === "online"),
		{ timeoutMs: 5_000 },
	);
	expect(users.some((entry) => entry.data.status === "online")).toBe(true);
});

test("nextPresence waits for the server, not the empty local cache", async () => {
	const carol = await shared.connect({
		auth: shared.userAuth({ sub: "u:carol" }),
	});
	const dave = await shared.connect({
		auth: shared.userAuth({ sub: "u:dave" }),
	});
	await carol.presence.set({ status: "here" });
	// Dave has no presence subscription yet, so his local cache is empty.
	const users = await nextPresence(dave);
	expect(users.some((entry) => entry.data.status === "here")).toBe(true);
});

test("nextPresence rejects when the predicate throws", async () => {
	const erin = await shared.connect({
		auth: shared.userAuth({ sub: "u:erin" }),
	});
	await expect(
		nextPresence(
			erin,
			() => {
				throw new Error("bad predicate");
			},
			{ timeoutMs: 5_000 },
		),
	).rejects.toThrow("bad predicate");
});

test("dropSockets disconnects and the client reconnects", async () => {
	const recorder = recordWebSockets();
	try {
		const client = await shared.connect({
			auth: shared.anonymousAuth(),
			reconnectDelay: 50,
		});
		const disconnected = once(client, "disconnected", { timeoutMs: 5_000 });
		const synced = once(client, "synced");
		dropSockets(recorder);
		const [detail] = await disconnected;
		expect(detail.code).toBeTruthy();
		await synced;
	} finally {
		recorder.restore();
	}
});
