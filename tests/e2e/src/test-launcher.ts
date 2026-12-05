import { expect } from "bun:test";
import { existsSync } from "node:fs";
import { mkdtemp, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { mintToken } from "@zyncbase/backend";
import { createClient, type ZyncBaseClient } from "@zyncbase/client";
import { startZyncBase } from "zyncbase/dev";

type TasksSchema = { tasks: { title?: string } };

/**
 * `databasePort: 0` gets a port from the OS that every event loop shares, and
 * an ephemeral runtime removes its data when it stops. The JWT secret is a
 * placeholder the launcher fills with a generated value.
 */
export async function run(
	schemaPath: string,
	serverBin: string,
): Promise<void> {
	const configDir = await mkdtemp(join(tmpdir(), "zyncbase-e2e-launcher-"));
	const config = join(configDir, "zyncbase-config.json");
	await writeFile(
		config,
		JSON.stringify({
			server: { host: "127.0.0.1" },
			schema: resolve(schemaPath),
			// biome-ignore lint/suspicious/noTemplateCurlyInString: a config placeholder, resolved by the server.
			authentication: { jwt: { secret: "${ZYNCBASE_JWT_SECRET}" } },
		}),
	);
	const runtime = await startZyncBase({
		config,
		serverBin,
		overrides: { databasePort: 0, ephemeral: true },
		env: false,
		quiet: true,
	});
	const clients: ZyncBaseClient<TasksSchema>[] = [];
	try {
		const secret = runtime.jwtSecret;
		if (!secret) throw new Error("the launcher did not generate a JWT secret");
		expect(runtime.databasePort).toBeGreaterThan(0);
		expect(runtime.databaseUrl).toContain(`:${runtime.databasePort}/`);
		expect(existsSync(runtime.dataDir)).toBe(true);

		// Enough connections to land on more than one event loop.
		for (let i = 0; i < 8; i++) {
			clients.push(
				createClient<TasksSchema>({
					url: runtime.databaseUrl,
					auth: { token: mintToken({ secret, sub: `user-${i}` }) },
					reconnect: false,
				}),
			);
		}
		await Promise.all(clients.map((client) => client.connect()));
		await clients[0]?.store.set(["tasks", "launcher"], { title: "port 0" });
		const task = await clients[7]?.store.get(["tasks", "launcher"]);
		expect(task).toMatchObject({ title: "port 0" });
	} finally {
		for (const client of clients) client.disconnect();
		await runtime.stop();
		await rm(configDir, { recursive: true, force: true });
	}
	expect(await runtime.exited).toBe(0);
	expect(existsSync(runtime.dataDir)).toBe(false);
	console.log("E2E launcher passed.");
}
