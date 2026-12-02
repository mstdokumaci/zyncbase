import type { ConnectionStatus, ListenHandle } from "@zyncbase/client";
import { ZyncBaseClient } from "./client";

/** Mock Task for testing */
interface MockTask {
	id: string;
	title?: string;
	status?: "todo" | "doing" | "done" | null;
	tags?: string[] | null;
	must_be_complete?: { before: number | null; after: number | null } | null;
}

/**
 * Wait for a store.listen callback to satisfy a predicate within a timeout.
 * Resolves with the value when the predicate returns truthy, rejects on timeout.
 */
async function waitForListen<T>(
	client: ZyncBaseClient,
	namespace: string,
	path: string[],
	predicate: (val: MockTask) => T | null | undefined | false,
	timeoutMs = 2000,
): Promise<T> {
	await client.setNamespace(namespace);
	let handle: ListenHandle | undefined;
	let timer: ReturnType<typeof setTimeout> | undefined;
	let resolveWaiting!: (value: T) => void;
	const waiting = new Promise<T>((resolve, reject) => {
		resolveWaiting = resolve;
		timer = setTimeout(() => {
			reject(
				new Error(`Timeout waiting for ${path.join(".")} after ${timeoutMs}ms`),
			);
		}, timeoutMs);
	});
	try {
		handle = await client.store.listen(path, (val: unknown) => {
			const result = predicate(val as MockTask);
			if (result) {
				if (timer) clearTimeout(timer);
				resolveWaiting(result as T);
			}
		});
		return await waiting;
	} finally {
		if (timer) clearTimeout(timer);
		if (handle) await handle.unlisten();
	}
}

export async function run(port: number = 3000) {
	const clientA = new ZyncBaseClient(`ws://127.0.0.1:${port}`);
	const clientB = new ZyncBaseClient(`ws://127.0.0.1:${port}`);

	try {
		// Readiness queue: a registration issued before connect() dispatches
		// once the session is ready — no pre-connect error to handle.
		if (clientA.status !== "disconnected")
			throw new Error(
				`Expected disconnected before connect(), got ${clientA.status}`,
			);
		const lifecycle: string[] = [];
		clientA.on("synced", () => lifecycle.push("synced"));
		clientA.on("reconnected", () => lifecycle.push("reconnected"));
		const queued = clientA.store.listen(["tasks", "1"], () => {});

		console.log("Connecting clients...");
		await Promise.all([clientA.connect(), clientB.connect()]);
		console.log("Clients connected.");

		// Narrowing from the disconnected check above must not leak past the
		// awaited connect; widen the read before comparing.
		if ((clientA.status as ConnectionStatus) !== "connected")
			throw new Error(
				`Expected connected after connect(), got ${clientA.status}`,
			);
		if (lifecycle.join(",") !== "synced")
			throw new Error(
				`First connect must emit only "synced", got [${lifecycle.join(", ")}]`,
			);
		const queuedHandle = await queued;
		await queuedHandle.unlisten();
		console.log("Queued listen dispatched after connect; synced fired once.");

		const namespace = "public";

		// 1. Client A sets task 1 with tags
		console.log("Client A setting task 1...");
		await clientA.set(namespace, ["tasks", "1"], {
			title: "A's Task",
			status: "todo",
			tags: ["home", "urgent"],
		});

		// 2. Client B listens for task 1 via store.listen (bi-directional sync: A sets → B fires)
		console.log("Client B waiting for task 1 via store.listen...");
		const task1 = await waitForListen(
			clientB,
			namespace,
			["tasks", "1"],
			(val) =>
				val?.title === "A's Task" &&
				val.status === "todo" &&
				Array.isArray(val.tags) &&
				val.tags.includes("urgent")
					? val
					: null,
		);
		console.log("Client B received task 1:", task1);

		// 3. Client B sets task 2 with tags
		console.log("Client B setting task 2...");
		await clientB.set(namespace, ["tasks", "2"], {
			title: "B's Task",
			status: "doing",
			tags: ["work"],
		});

		// 4. Client A listens for task 2 via store.listen (bi-directional sync: B sets → A fires)
		console.log("Client A waiting for task 2 via store.listen...");
		const task2 = await waitForListen(
			clientA,
			namespace,
			["tasks", "2"],
			(val) =>
				val?.title === "B's Task" &&
				val.status === "doing" &&
				Array.isArray(val.tags) &&
				val.tags.includes("work")
					? val
					: null,
		);
		console.log("Client A received task 2:", task2);

		// 5. Test nested object flatten/unflatten transparency (must_be_complete)
		console.log("Testing nested object (must_be_complete)...");
		const beforeTs = Math.floor(Date.now() / 1000);
		const afterTs = beforeTs + 3600;
		await clientA.set(namespace, ["tasks", "3"], {
			title: "Nested Task",
			must_be_complete: { before: beforeTs, after: afterTs },
		});

		const task3 = await waitForListen(
			clientB,
			namespace,
			["tasks", "3"],
			(val) =>
				val?.must_be_complete?.before === beforeTs &&
				val?.must_be_complete?.after === afterTs
					? val
					: null,
		);
		console.log(
			"Client B received task 3 with nested fields:",
			JSON.stringify(task3),
		);

		// 6. Verify field-level update still works for nested fields
		console.log("Verifying field-level update for nested field...");
		const newAfterTs = afterTs + 60;
		await clientB.set(
			namespace,
			["tasks", "3", "must_be_complete.after"],
			newAfterTs,
		);

		const finalTask3 = await waitForListen(
			clientA,
			namespace,
			["tasks", "3"],
			(val) => (val?.must_be_complete?.after === newAfterTs ? val : null),
		);
		console.log(
			"Client A received field-level update for task 3 with nested fields:",
			JSON.stringify(finalTask3),
		);

		// 7. Verify both clients see the same deterministic state (including nested objects)
		const getSnapshot = (tasks: MockTask[]) =>
			JSON.stringify(
				tasks
					.map((t) => ({
						id: t.id,
						title: t.title,
						tags: t.tags,
						must_be_complete: t.must_be_complete,
					}))
					.sort((a, b) => (a.id as string).localeCompare(b.id as string)),
			);

		const expected = JSON.stringify([
			{
				id: "1",
				title: "A's Task",
				tags: ["home", "urgent"],
				must_be_complete: { before: null, after: null },
			},
			{
				id: "2",
				title: "B's Task",
				tags: ["work"],
				must_be_complete: { before: null, after: null },
			},
			{
				id: "3",
				title: "Nested Task",
				tags: null,
				must_be_complete: { before: beforeTs, after: newAfterTs },
			},
		]);

		const tasksA = (await clientA.get(namespace, [
			"tasks",
		])) as unknown as MockTask[];
		if (getSnapshot(tasksA) !== expected)
			throw new Error(`Client A mismatch. Got: ${getSnapshot(tasksA)}`);

		const tasksB = (await clientB.get(namespace, [
			"tasks",
		])) as unknown as MockTask[];
		if (getSnapshot(tasksB) !== expected)
			throw new Error(`Client B mismatch. Got: ${getSnapshot(tasksB)}`);

		console.log("Collection verification passed (with nested objects).");

		// 8. Test deep path fetch as well
		console.log("Testing deep path fetch for nested field...");
		const deepValue = await clientA.get(namespace, [
			"tasks",
			"3",
			"must_be_complete.after",
		]);
		if (deepValue !== newAfterTs)
			throw new Error(
				`Deep path fetch failed. Expected ${newAfterTs}, got ${deepValue}`,
			);
		console.log("Deep path fetch passed.");

		// 9. Clear an object namespace in one committed write.
		console.log("Testing namespace clear...");
		await clientA.store.set(["tasks", "3", "must_be_complete"], null);
		const clearedTask3 = (await clientA.get(namespace, [
			"tasks",
			"3",
		])) as unknown as MockTask;
		if (
			clearedTask3.must_be_complete?.before !== null ||
			clearedTask3.must_be_complete?.after !== null
		) {
			throw new Error(
				`Namespace clear failed: ${JSON.stringify(clearedTask3.must_be_complete)}`,
			);
		}
		console.log("Namespace clear passed.");

		// 10. A resolved write has already updated the writer's subscriptions.
		console.log("Testing own write visible in subscription on resolve...");
		const ownView = await clientA.store.subscribe("tasks", {}, () => {});
		await clientA.store.set(["tasks", "4"], { title: "Own write" });
		const ownRows = ownView.getSnapshot() as unknown as MockTask[];
		if (ownRows.find((task) => task.id === "4")?.title !== "Own write") {
			throw new Error(
				`Subscription missed the resolved write: ${JSON.stringify(ownRows)}`,
			);
		}
		await ownView.unsubscribe();
		console.log("Own write visible on resolve passed.");

		console.log("E2E Sync test passed successfully!");
	} catch (err) {
		console.error("Test failed:", err);
		throw err;
	} finally {
		clientA.close();
		clientB.close();
	}
}
