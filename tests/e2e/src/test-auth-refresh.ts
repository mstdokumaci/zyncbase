import { ZyncBaseClient } from "./client";
import { createTestJwt } from "./harness";

/**
 * A refresh that changes the projected session claims answers `ok`, then closes
 * with SESSION_CLAIMS_CHANGED. The SDK reconnects with the token it was given
 * (not the one in the original options) and re-authorizes.
 */
export async function run(port: number, jwtSecret: string): Promise<void> {
	const url = `ws://127.0.0.1:${port}`;
	const subject = "auth-refresh-e2e";
	const client = new ZyncBaseClient({
		url,
		auth: { token: createTestJwt(jwtSecret, subject, { role: "player" }) },
	});

	const disconnects: Array<{ code?: string; retryable?: boolean }> = [];
	client.on("disconnected", (detail) => disconnects.push(detail));
	const reconnected = new Promise<void>((resolve) => {
		client.on("reconnected", () => resolve());
	});
	const claimsChanged = new Promise<{ code?: string; retryable?: boolean }>(
		(resolve, reject) => {
			const timer = setTimeout(
				() => reject(new Error("timed out waiting for SESSION_CLAIMS_CHANGED")),
				5_000,
			);
			client.on("disconnected", (detail) => {
				if (detail.code === "SESSION_CLAIMS_CHANGED") {
					clearTimeout(timer);
					resolve(detail);
				}
			});
		},
	);

	try {
		await client.connect();
		await client.store.set(["tasks", "before-refresh"], { title: "player" });

		await client.authRefresh(
			createTestJwt(jwtSecret, subject, { role: "admin" }),
		);

		const changed = await claimsChanged;
		if (changed.retryable !== true) {
			throw new Error(
				`Expected a retryable claims-change close, got ${JSON.stringify(changed)}`,
			);
		}
		await reconnected;

		// The reconnect must have used the admin token: a stale token would
		// change claims again and loop. A write proves the session is usable.
		await client.store.set(["tasks", "after-refresh"], { title: "admin" });
		const task = (await client.store.get(["tasks", "after-refresh"])) as {
			title?: unknown;
		} | null;
		if (task?.title !== "admin") {
			throw new Error(
				`Expected the post-refresh task, got ${JSON.stringify(task)}`,
			);
		}

		await Bun.sleep(300);
		if (disconnects.length !== 1) {
			throw new Error(
				`Expected exactly one claims-change disconnect, got ${JSON.stringify(disconnects)}`,
			);
		}
		console.log("E2E claims-change refresh passed.");
	} finally {
		client.close();
	}
}
