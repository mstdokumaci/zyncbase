import type { PresenceEntry } from "@zyncbase/client";
import { ZyncBaseClient } from "./client";
import { createTestJwt } from "./harness";

const WAIT_MS = 5_000;

function check(condition: boolean, message: string): void {
	if (!condition) throw new Error(message);
}

/**
 * `syncStatus` and declarative presence layers against a real server: the
 * status reaches `connected + synced` without repeats, and a client that
 * never subscribes to presence still publishes its merged layers.
 */
export async function run(port: number, jwtSecret: string): Promise<void> {
	// Distinct users: anonymous clients in one process share a subject.
	const url = `ws://127.0.0.1:${port}`;
	const writer = new ZyncBaseClient({
		url,
		auth: { token: createTestJwt(jwtSecret, "layers-writer") },
	});
	const reader = new ZyncBaseClient({
		url,
		auth: { token: createTestJwt(jwtSecret, "layers-reader") },
	});

	try {
		const statuses: string[] = [];
		writer.on("syncStatus", ({ status, synced }) =>
			statuses.push(synced ? `${status}+synced` : status),
		);
		await Promise.all([writer.connect(), reader.connect()]);
		check(
			statuses.at(-1) === "connected+synced",
			`syncStatus must reach connected+synced, got ${JSON.stringify(statuses)}`,
		);
		check(
			statuses.every((status, i) => status !== statuses[i - 1]),
			`syncStatus must not repeat a value, got ${JSON.stringify(statuses)}`,
		);

		// Layer-only writer: no presence.subscribe() on this client.
		writer.presence.layer({ status: "active", name: "Layered" });
		writer.presence.layer({ status: "idle" });

		const seen = await new Promise<PresenceEntry[]>((resolve, reject) => {
			const timer = setTimeout(
				() => reject(new Error("Timed out waiting for the layered entry")),
				WAIT_MS,
			);
			void reader.presence.subscribe((users) => {
				if (!users.some((user) => user.data.name === "Layered")) return;
				clearTimeout(timer);
				resolve(users);
			});
		});
		const entry = seen.find((user) => user.data.name === "Layered");
		check(
			JSON.stringify(entry?.data) ===
				JSON.stringify({ status: "idle", name: "Layered" }),
			`The later layer must win per key, got ${JSON.stringify(entry?.data)}`,
		);
		check(
			reader.presence.getAll().some((user) => user.userId === entry?.userId),
			"getAll() must include the layered entry",
		);

		console.log("E2E syncStatus and presence layers passed.");
	} finally {
		reader.close();
		writer.close();
	}
}
