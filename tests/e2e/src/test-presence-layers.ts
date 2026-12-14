import { createClient } from "@zyncbase/client";
import { nextPresence } from "@zyncbase/testing";
import { createTestJwt } from "./harness";

/** A client that never subscribes to presence still publishes its merged layers. */
export async function run(port: number, jwtSecret: string): Promise<void> {
	// Distinct users: anonymous clients in one process share a subject.
	const url = `ws://127.0.0.1:${port}`;
	const writer = createClient({
		url,
		auth: { token: createTestJwt(jwtSecret, "layers-writer") },
	});
	const reader = createClient({
		url,
		auth: { token: createTestJwt(jwtSecret, "layers-reader") },
	});

	try {
		await Promise.all([writer.connect(), reader.connect()]);
		writer.presence.layer({ status: "active", name: "Layered" });
		writer.presence.layer({ status: "idle" });

		const users = await nextPresence(
			reader,
			(current) => current.some((user) => user.data.name === "Layered"),
			{ timeoutMs: 5_000 },
		);
		const entry = users.find((user) => user.data.name === "Layered");
		if (
			JSON.stringify(entry?.data) !==
			JSON.stringify({ status: "idle", name: "Layered" })
		) {
			throw new Error(
				`The later layer must win per key, got ${JSON.stringify(entry?.data)}`,
			);
		}
		console.log("E2E presence layers passed.");
	} finally {
		reader.disconnect();
		writer.disconnect();
	}
}
