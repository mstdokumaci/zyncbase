import { createClient, type ZyncBaseClient } from "@zyncbase/client";

export async function run(port: number = 3000) {
	const client = createClient({ url: `ws://127.0.0.1:${port}` });

	try {
		console.log("Connecting client...");
		await client.connect();
		console.log("Client connected.");

		await testResponseTooLarge(client);

		console.log("All query response limit tests passed!");
	} catch (err) {
		console.error("Test failed:", err);
		throw err;
	} finally {
		client.disconnect();
	}
}

async function testResponseTooLarge(client: ZyncBaseClient) {
	console.log("Testing RESPONSE_TOO_LARGE...");
	await client.setStoreNamespace("public");

	const title = "x".repeat(120);
	for (let i = 0; i < 12; i++) {
		await client.store.set(["tasks", `task-${i}`], { title });
	}

	let tooLargeError: { code?: string } | undefined;
	try {
		await client.store.query("tasks");
	} catch (err: unknown) {
		tooLargeError = err as { code?: string };
	}
	if (tooLargeError === undefined) {
		throw new Error("Expected unbounded query to exceed the response limit");
	}
	if (tooLargeError.code !== "RESPONSE_TOO_LARGE") {
		throw new Error(
			`Expected RESPONSE_TOO_LARGE but got ${tooLargeError.code}`,
		);
	}
	console.log("RESPONSE_TOO_LARGE verified.");

	const rows = await client.store.query("tasks", { limit: 1 });
	if (rows.length !== 1) {
		throw new Error(`Expected 1 row under the limit but got ${rows.length}`);
	}
	console.log("Under-limit query succeeded after the rejection.");

	const all = await client.store.queryAll("tasks", { pageSize: 12 });
	if (all.length !== 12) {
		throw new Error(`queryAll expected 12 rows but got ${all.length}`);
	}
	console.log("queryAll recovered from RESPONSE_TOO_LARGE by halving.");

	const one = await client.store.queryOne("tasks", { where: { title } });
	if (one === null) throw new Error("queryOne expected a matching row");
	const none = await client.store.queryOne("tasks", {
		where: { title: "missing" },
	});
	if (none !== null)
		throw new Error("queryOne expected null when nothing matches");
	console.log("queryOne match and empty result verified.");

	let exhausted = false;
	try {
		await client.store.queryAll("tasks", { pageSize: 12, maxRows: 6 });
	} catch (err: unknown) {
		exhausted = (err as { code?: string }).code === "RESOURCE_EXHAUSTED";
	}
	if (!exhausted) {
		throw new Error("queryAll expected RESOURCE_EXHAUSTED at maxRows");
	}
	console.log("queryAll maxRows guard verified.");
}
