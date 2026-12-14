import { createClient } from "@zyncbase/client";
import { createTestJwt } from "./harness";

/**
 * A refresh that changes the projected session claims answers `ok`, then closes
 * with SESSION_CLAIMS_CHANGED. The SDK reconnects with the token it was given
 * (not the one in the original options) and re-authorizes.
 */
export async function run(port: number, jwtSecret: string): Promise<void> {
	const url = `ws://127.0.0.1:${port}`;
	const subject = "auth-refresh-e2e";
	const client = createClient({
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
		// Reader access is valid for the player token; the admin-only write is not.
		const before = await client.store.get(["tasks", "before-refresh"]);
		if (before !== null) {
			throw new Error(
				`Expected an empty document, got ${JSON.stringify(before)}`,
			);
		}
		const denied = await client.store
			.set(["tasks", "player-denied"], { title: "player" })
			.then(
				() => null,
				(err: { code?: string }) => err.code,
			);
		if (denied !== "PERMISSION_DENIED") {
			throw new Error(
				`Expected the player token to be denied the admin write, got ${denied}`,
			);
		}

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

		// Only the admin claim may write. A stale player token would be denied
		// here even if the reconnect itself succeeded.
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
		client.disconnect();
	}
}
