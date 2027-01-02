import {
	createClient,
	type JsonValue,
	type ZyncBaseClient,
} from "@zyncbase/client";

function balanceOf(value: JsonValue | null | undefined): number {
	if (value === null || typeof value !== "object" || Array.isArray(value)) {
		throw new Error(`Expected an account record, got ${JSON.stringify(value)}`);
	}
	const balance = (value as Record<string, JsonValue>).balance;
	if (typeof balance !== "number") {
		throw new Error(`Expected numeric balance, got ${JSON.stringify(balance)}`);
	}
	return balance;
}

function errorCode(err: unknown): string | undefined {
	return (err as { code?: string }).code;
}

async function expectCode(
	label: string,
	expected: string,
	fn: () => Promise<unknown>,
): Promise<void> {
	let code: string | undefined;
	try {
		await fn();
	} catch (err) {
		code = errorCode(err);
	}
	if (code !== expected) {
		throw new Error(`${label}: expected ${expected}, got ${code}`);
	}
}

async function readBalance(
	client: ZyncBaseClient,
	id: string,
): Promise<number> {
	return balanceOf(await client.store.get(["accounts", id]));
}

async function testConcurrentIncrements(client: ZyncBaseClient): Promise<void> {
	await client.store.set(["accounts", "acct-1"], { balance: 50 });
	await Promise.all(
		Array.from({ length: 50 }, () =>
			client.store.increment(["accounts", "acct-1", "balance"], -1),
		),
	);
	const balance = await readBalance(client, "acct-1");
	if (balance !== 0) {
		throw new Error(`Expected balance 0, got ${balance}`);
	}
}

async function testConditionalIncrements(
	client: ZyncBaseClient,
): Promise<void> {
	await client.store.set(["accounts", "acct-2"], { balance: 5 });
	const results = await Promise.allSettled(
		Array.from({ length: 10 }, () =>
			client.store.increment(["accounts", "acct-2", "balance"], -1, {
				if: { balance: { gte: 1 } },
			}),
		),
	);
	const succeeded = results.filter((r) => r.status === "fulfilled").length;
	const failed = results.filter((r) => r.status === "rejected");
	if (succeeded !== 5 || failed.length !== 5) {
		throw new Error(
			`Expected 5 successes and 5 failures, got ${succeeded} and ${failed.length}`,
		);
	}
	for (const failure of failed) {
		if (errorCode(failure.reason) !== "PRECONDITION_FAILED") {
			throw new Error(
				`Expected PRECONDITION_FAILED, got ${errorCode(failure.reason)}`,
			);
		}
	}
	const balance = await readBalance(client, "acct-2");
	if (balance !== 0) {
		throw new Error(`Expected conditional balance 0, got ${balance}`);
	}
}

async function testConditionalSet(client: ZyncBaseClient): Promise<void> {
	await client.store.set(["accounts", "acct-3"], { balance: 10 });
	await client.store.set(["accounts", "acct-3", "balance"], 7, {
		if: { balance: { eq: 10 } },
	});
	if ((await readBalance(client, "acct-3")) !== 7) {
		throw new Error("Conditional set did not apply");
	}
	await expectCode("conditional set mismatch", "PRECONDITION_FAILED", () =>
		client.store.set(["accounts", "acct-3", "balance"], 3, {
			if: { balance: { eq: 10 } },
		}),
	);
	if ((await readBalance(client, "acct-3")) !== 7) {
		throw new Error("Failed conditional set changed the row");
	}
}

async function testMissingRows(client: ZyncBaseClient): Promise<void> {
	await expectCode(
		"conditional set on missing row",
		"PRECONDITION_FAILED",
		() =>
			client.store.set(
				["accounts", "acct-missing"],
				{ balance: 1 },
				{
					if: { balance: { eq: 0 } },
				},
			),
	);
	if ((await client.store.get(["accounts", "acct-missing"])) !== null) {
		throw new Error("Conditional set unexpectedly created a missing document");
	}
	await expectCode(
		"conditional remove on missing row",
		"PRECONDITION_FAILED",
		() =>
			client.store.remove(["accounts", "acct-missing"], {
				if: { balance: { eq: 0 } },
			}),
	);
}

async function testBatchTransfer(client: ZyncBaseClient): Promise<void> {
	await client.store.set(["accounts", "acct-4"], { balance: 100 });
	await client.store.set(["accounts", "acct-5"], { balance: 0 });
	await client.store.batch([
		{
			op: "increment",
			path: ["accounts", "acct-4", "balance"],
			by: -40,
			if: { balance: { gte: 40 } },
		},
		{ op: "increment", path: ["accounts", "acct-5", "balance"], by: 40 },
	]);
	if ((await readBalance(client, "acct-4")) !== 60) {
		throw new Error("Expected source balance 60 after transfer");
	}
	if ((await readBalance(client, "acct-5")) !== 40) {
		throw new Error("Expected destination balance 40 after transfer");
	}

	// The destination credit executes first, then the source decrement fails
	// its condition. The balance assertions prove the executed credit rolled back.
	await expectCode("failed transfer", "PRECONDITION_FAILED", () =>
		client.store.batch([
			{ op: "increment", path: ["accounts", "acct-5", "balance"], by: 1 },
			{
				op: "increment",
				path: ["accounts", "acct-4", "balance"],
				by: -1000,
				if: { balance: { gte: 1000 } },
			},
		]),
	);
	if ((await readBalance(client, "acct-4")) !== 60) {
		throw new Error("Failed batch changed source balance");
	}
	if ((await readBalance(client, "acct-5")) !== 40) {
		throw new Error("Failed batch changed destination balance");
	}
}

function assertPreconditionFailures(
	label: string,
	results: PromiseSettledResult<unknown>[],
): number {
	const failed = results.filter((r) => r.status === "rejected");
	for (const result of failed) {
		if (
			result.status === "rejected" &&
			errorCode(result.reason) !== "PRECONDITION_FAILED"
		) {
			throw new Error(
				`${label}: unexpected rejection: ${String(result.reason)}`,
			);
		}
	}
	return results.length - failed.length;
}

async function openClients(
	port: number,
	count: number,
): Promise<ZyncBaseClient[]> {
	const clients: ZyncBaseClient[] = [];
	for (let i = 0; i < count; i += 1) {
		const client = createClient({ url: `ws://127.0.0.1:${port}` });
		await client.connect();
		await client.setStoreNamespace("public");
		clients.push(client);
	}
	return clients;
}

async function testMultiConnectionCAS(port: number): Promise<void> {
	const clients = await openClients(port, 8);
	try {
		await clients[0].store.set(
			["accounts", "acct-mc"],
			{ balance: 40 },
			{ optimistic: false },
		);
		const results = await Promise.allSettled(
			clients.flatMap((client) =>
				Array.from({ length: 15 }, () =>
					client.store.increment(["accounts", "acct-mc", "balance"], -1, {
						if: { balance: { gte: 1 } },
					}),
				),
			),
		);
		const succeeded = assertPreconditionFailures(
			"multi-connection CAS",
			results,
		);
		if (succeeded !== 40) {
			throw new Error(
				`Expected 40 CAS successes across 8 clients, got ${succeeded}`,
			);
		}
		if ((await readBalance(clients[0], "acct-mc")) !== 0) {
			throw new Error(
				"Multi-connection CAS did not preserve balance invariant",
			);
		}
	} finally {
		for (const client of clients) client.disconnect();
	}
}

async function testMultiConnectionBatchTransfers(port: number): Promise<void> {
	const clients = await openClients(port, 4);
	try {
		await clients[0].store.batch(
			[
				{ op: "set", path: ["accounts", "mc-a"], value: { balance: 50 } },
				{ op: "set", path: ["accounts", "mc-b"], value: { balance: 50 } },
			],
			{ optimistic: false },
		);
		const results = await Promise.allSettled(
			clients.flatMap((client, idx) =>
				Array.from({ length: 20 }, (_, attempt) => {
					const from = (idx + attempt) % 2 === 0 ? "mc-a" : "mc-b";
					const to = from === "mc-a" ? "mc-b" : "mc-a";
					return client.store.batch(
						[
							{
								op: "increment",
								path: ["accounts", from, "balance"],
								by: -5,
								if: { balance: { gte: 5 } },
							},
							{ op: "increment", path: ["accounts", to, "balance"], by: 5 },
						],
						{ optimistic: false },
					);
				}),
			),
		);
		assertPreconditionFailures("multi-connection batch", results);
		const sum =
			(await readBalance(clients[0], "mc-a")) +
			(await readBalance(clients[0], "mc-b"));
		if (sum !== 100) {
			throw new Error(`Concurrent batches lost money: total balance ${sum}`);
		}
	} finally {
		for (const client of clients) client.disconnect();
	}
}

export async function run(port: number = 3000) {
	const client = createClient({ url: `ws://127.0.0.1:${port}` });
	try {
		console.log("Connecting conditional-write client...");
		await client.connect();
		await client.setStoreNamespace("public");

		await testConcurrentIncrements(client);
		await testConditionalIncrements(client);
		await testConditionalSet(client);
		await testMissingRows(client);
		await testBatchTransfer(client);
		await testMultiConnectionCAS(port);
		await testMultiConnectionBatchTransfers(port);

		console.log("Conditional write and increment tests passed!");
	} finally {
		client.disconnect();
	}
}
