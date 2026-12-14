import { expect } from "bun:test";
import { createClient } from "@zyncbase/client";

export const STATS_TOKEN = "e2e-stats-token-0123456789abcdef";

type Stats = {
	uptime_seconds: number;
	connections: { active: number; total: number };
	messages: { received_total: number; sent_total: number };
	errors: {
		sent_total: number;
		rate_limit_rejections_total: number;
		write_rejections_total: number;
		read_rejections_total: number;
		subscription_rejections_total: number;
	};
	queues: { write_pending: number; read_pending: number };
	subscriptions: { active: number };
	storage: {
		last_checkpoint_time: number;
		wal_size_bytes: number;
		checkpoint_count: number;
		failed_checkpoint_count: number;
		last_checkpoint_duration_ms: number;
	};
};

const authHeaders = { authorization: `Bearer ${STATS_TOKEN}` };

async function readStats(port: number): Promise<Stats> {
	const res = await fetch(`http://127.0.0.1:${port}/stats`, {
		headers: authHeaders,
	});
	expect(res.status).toBe(200);
	return (await res.json()) as Stats;
}

async function readMetrics(port: number): Promise<string> {
	const res = await fetch(`http://127.0.0.1:${port}/metrics`, {
		headers: authHeaders,
	});
	expect(res.status).toBe(200);
	expect(res.headers.get("content-type")).toContain("text/plain");
	expect(res.headers.get("cache-control")).toBe("no-store");
	return await res.text();
}

function metricValue(body: string, name: string): number {
	const line = body.split("\n").find((entry) => entry.startsWith(`${name} `));
	if (!line) throw new Error(`metric ${name} not found in:\n${body}`);
	return Number(line.slice(name.length + 1));
}

/** Both diagnostics endpoints are disabled (404) when no token is configured. */
export async function runDisabled(port: number): Promise<void> {
	const base = `http://127.0.0.1:${port}`;
	expect((await fetch(`${base}/stats`)).status).toBe(404);
	expect((await fetch(`${base}/metrics`)).status).toBe(404);
	expect((await fetch(`${base}/stats`, { headers: authHeaders })).status).toBe(
		404,
	);
	// Liveness stays public.
	const healthRes = await fetch(`${base}/health`);
	expect(healthRes.status).toBe(200);
	expect(await healthRes.json()).toEqual({ status: "ok" });
}

export async function run(port: number): Promise<void> {
	const base = `http://127.0.0.1:${port}`;

	// 1. /health stays public.
	const healthRes = await fetch(`${base}/health`);
	expect(healthRes.status).toBe(200);
	expect(healthRes.headers.get("content-type")).toContain("application/json");
	expect(await healthRes.json()).toEqual({ status: "ok" });

	// 2. Both diagnostics endpoints reject missing or broken credentials.
	for (const path of ["/stats", "/metrics"]) {
		const url = `${base}${path}`;
		const missing = await fetch(url);
		expect(missing.status).toBe(401);
		expect(missing.headers.get("www-authenticate")).toBe("Bearer");
		expect(
			(await fetch(url, { headers: { authorization: "Bearer broken" } }))
				.status,
		).toBe(401);
		expect(
			(await fetch(url, { headers: { authorization: "Basic dXNlcjpwYXNz" } }))
				.status,
		).toBe(401);
	}

	// 3. /stats before connecting clients.
	const statsRes1 = await fetch(`${base}/stats`, { headers: authHeaders });
	expect(statsRes1.status).toBe(200);
	expect(statsRes1.headers.get("content-type")).toContain("application/json");
	expect(statsRes1.headers.get("cache-control")).toBe("no-store");
	const stats1 = (await statsRes1.json()) as Stats;

	expect(typeof stats1.uptime_seconds).toBe("number");
	expect(stats1.uptime_seconds).toBeGreaterThanOrEqual(0);
	expect(typeof stats1.connections.active).toBe("number");
	expect(typeof stats1.connections.total).toBe("number");
	expect(typeof stats1.messages.received_total).toBe("number");
	expect(typeof stats1.messages.sent_total).toBe("number");
	expect(typeof stats1.errors.sent_total).toBe("number");
	expect(typeof stats1.errors.rate_limit_rejections_total).toBe("number");
	expect(stats1.errors.write_rejections_total).toBe(0);
	expect(stats1.errors.read_rejections_total).toBe(0);
	expect(stats1.errors.subscription_rejections_total).toBe(0);
	expect(typeof stats1.queues.write_pending).toBe("number");
	expect(typeof stats1.queues.read_pending).toBe("number");
	expect(typeof stats1.subscriptions.active).toBe("number");
	expect(typeof stats1.storage.last_checkpoint_time).toBe("number");
	expect(typeof stats1.storage.wal_size_bytes).toBe("number");
	expect(typeof stats1.storage.checkpoint_count).toBe("number");
	expect(typeof stats1.storage.failed_checkpoint_count).toBe("number");
	expect(typeof stats1.storage.last_checkpoint_duration_ms).toBe("number");

	// 4. /metrics has the Prometheus text shape.
	const metrics1 = await readMetrics(port);
	for (const line of metrics1.split("\n")) {
		if (line.length === 0 || line.startsWith("#")) continue;
		expect(line).toMatch(/^[a-z_]+ -?\d+(\.\d+)?$/);
	}
	expect(metrics1).toContain("# TYPE zyncbase_connections_active gauge");
	expect(metrics1).toContain("# TYPE zyncbase_messages_sent_total counter");
	expect(metricValue(metrics1, "zyncbase_connections_active")).toBe(0);

	const initialTotal = stats1.connections.total;
	const initialSent = stats1.messages.sent_total;
	const initialOpened = metricValue(
		metrics1,
		"zyncbase_connections_opened_total",
	);
	const initialMetricsSent = metricValue(
		metrics1,
		"zyncbase_messages_sent_total",
	);

	// 5. Connect a client and verify both reports reflect activity.
	const client = createClient({ url: `ws://127.0.0.1:${port}` });
	await client.connect();

	// Wait briefly for server state to update
	await new Promise((r) => setTimeout(r, 100));

	const stats2 = await readStats(port);
	expect(stats2.connections.total).toBeGreaterThanOrEqual(initialTotal + 1);
	expect(stats2.connections.active).toBeGreaterThanOrEqual(1);
	expect(stats2.messages.sent_total).toBeGreaterThan(initialSent);

	const metrics2 = await readMetrics(port);
	expect(
		metricValue(metrics2, "zyncbase_connections_opened_total"),
	).toBeGreaterThanOrEqual(initialOpened + 1);
	expect(
		metricValue(metrics2, "zyncbase_connections_active"),
	).toBeGreaterThanOrEqual(1);
	expect(metricValue(metrics2, "zyncbase_messages_sent_total")).toBeGreaterThan(
		initialMetricsSent,
	);

	client.disconnect();

	// Poll until the close callback is processed instead of assuming a delay.
	const deadline = Date.now() + 2_000;
	let stats3 = await readStats(port);
	while (stats3.connections.active !== 0 && Date.now() < deadline) {
		await new Promise((r) => setTimeout(r, 25));
		stats3 = await readStats(port);
	}
	expect(stats3.connections.active).toBe(0);
}
