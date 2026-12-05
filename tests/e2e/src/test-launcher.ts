import { expect } from "bun:test";
import { existsSync } from "node:fs";
import { mintToken } from "@zyncbase/backend";
import { createClient, type ZyncBaseClient } from "@zyncbase/client";
import { startZyncBase } from "zyncbase/dev";
import { type E2ETestContext, writeServerConfig } from "./harness";

type TasksSchema = { tasks: { title?: string } };

/**
 * `databasePort: 0` gets a port from the OS that every event loop shares, and
 * an ephemeral runtime removes its data when it stops. The JWT secret is a
 * placeholder the launcher fills with a generated value.
 */
export async function run(
	ctx: E2ETestContext,
	serverBin: string,
): Promise<void> {
	const config = writeServerConfig(ctx, {
		schemaPath: ctx.schemaPath("schema-sync.json"),
		dataDir: ctx.dataPath("launcher"),
		// biome-ignore lint/suspicious/noTemplateCurlyInString: a config placeholder the launcher generates.
		jwtSecret: "${ZYNCBASE_JWT_SECRET}",
	});
	const runtime = await startZyncBase({
		config,
		serverBin,
		overrides: { databasePort: 0, ephemeral: true },
		env: false,
		quiet: true,
	});
	const clients: ZyncBaseClient<TasksSchema>[] = [];
	try {
		expect(runtime.databasePort).toBeGreaterThan(0);
		expect(runtime.databaseUrl).toContain(`:${runtime.databasePort}/`);
		expect(existsSync(runtime.dataDir)).toBe(true);

		// Enough connections to land on more than one event loop.
		for (let i = 0; i < 8; i++) {
			clients.push(
				createClient<TasksSchema>({
					url: runtime.databaseUrl,
					auth: {
						token: mintToken({ secret: runtime.jwtSecret, sub: `user-${i}` }),
					},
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
	}
	expect(await runtime.exited).toBe(0);
	expect(existsSync(runtime.dataDir)).toBe(false);
	console.log("E2E launcher passed.");
}
