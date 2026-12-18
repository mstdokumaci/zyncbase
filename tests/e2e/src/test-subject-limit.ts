import { expect } from "bun:test";

import { createClient, type ZyncBaseClient } from "@zyncbase/client";

import { createTestJwt } from "./harness";

function makeClient(
	port: number,
	jwtSecret: string,
	subject: string,
	options: { reconnect?: boolean } = {},
): ZyncBaseClient {
	return createClient({
		url: `ws://127.0.0.1:${port}`,
		auth: { token: createTestJwt(jwtSecret, subject) },
		storeNamespace: "public",
		reconnect: options.reconnect,
		liveness: { enabled: false },
	});
}

export async function run(port: number, jwtSecret: string): Promise<void> {
	const heldA = makeClient(port, jwtSecret, "subject-limit-a");
	const secondA = makeClient(port, jwtSecret, "subject-limit-a", {
		// With reconnect enabled, connect() stays pending across retries
		// instead of rejecting; disable it so the rejection is observable.
		reconnect: false,
	});
	const subjectB = makeClient(port, jwtSecret, "subject-limit-b");
	const clients = [heldA, secondA, subjectB];

	try {
		await heldA.connect();

		const rejected = await secondA.connect().then(
			() => null,
			(err: { code?: string; retryable?: boolean }) => err,
		);
		expect(rejected).toMatchObject({
			code: "MAX_CONNECTIONS",
			retryable: true,
		});
		secondA.disconnect();

		await subjectB.connect();
		await heldA.store.set("tasks.subject-limit-1", {
			title: "still writes",
		});

		heldA.disconnect();
		await heldA.connect();
		await heldA.store.set("tasks.subject-limit-2", {
			title: "reconnected",
		});
	} finally {
		for (const client of clients) {
			client.disconnect();
		}
	}
}
