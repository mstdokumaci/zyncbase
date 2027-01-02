import { createClient } from "@zyncbase/client";
import { subscribeRows } from "@zyncbase/testing";

import { SANITIZER_RUN } from "./harness";

const BATCH_PROPAGATION_TIMEOUT_MS = SANITIZER_RUN ? 20_000 : 5000;

function hasTask(
	rows: readonly Record<string, unknown>[],
	id: string,
	title: string,
	tags: string[],
): boolean {
	const task = rows.find((row) => row.id === id);
	return (
		task?.title === title && JSON.stringify(task.tags) === JSON.stringify(tags)
	);
}

export async function run(port: number = 3000) {
	const client = createClient({ url: `ws://localhost:${port}` });

	try {
		await client.connect();

		const tasks = await subscribeRows(
			client,
			"tasks",
			{},
			{ timeoutMs: BATCH_PROPAGATION_TIMEOUT_MS },
		);

		const batchIdPrefix = `batch-${Date.now().toString(36)}`;
		const batch1Id = `${batchIdPrefix}-1`;
		const batch2Id = `${batchIdPrefix}-2`;

		console.log("Running batch operations...");

		// Not optimistic: the rows asserted below must come from the server.
		await client.store.batch(
			[
				{
					op: "set",
					path: ["tasks", batch1Id],
					value: { title: "Batch Task 1", tags: ["batch"] },
				},
				{
					op: "set",
					path: ["tasks", batch2Id],
					value: { title: "Batch Task 2", tags: ["batch"] },
				},
			],
			{ optimistic: false },
		);

		await tasks.next(
			(rows) =>
				hasTask(rows, batch1Id, "Batch Task 1", ["batch"]) &&
				hasTask(rows, batch2Id, "Batch Task 2", ["batch"]),
		);

		console.log("Batch operations successful.");

		await client.store.batch(
			[
				{
					op: "remove",
					path: ["tasks", batch1Id],
				},
				{
					op: "set",
					path: ["tasks", batch2Id],
					value: { title: "Batch Task 2 Updated", tags: ["updated"] },
				},
			],
			{ optimistic: false },
		);

		await tasks.next(
			(rows) =>
				!rows.some((row) => row.id === batch1Id) &&
				hasTask(rows, batch2Id, "Batch Task 2 Updated", ["updated"]),
		);

		console.log("Batch remove/update successful.");
	} catch (err) {
		console.error("Test failed:", err);
		throw err;
	} finally {
		client.disconnect();
	}
}
