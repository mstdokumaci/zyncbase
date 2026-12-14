import { createClient, type QueryOptions } from "@zyncbase/client";
import { eventually, subscribeRows } from "@zyncbase/testing";

const IDS = ["sort-z", "sort-a", "sort-c", "sort-d", "sort-e"];
const OPTIONS: QueryOptions = {
	where: { tags: { contains: "sort-proof" } },
	orderBy: [{ priority: "desc" }, { "metrics.rank": "asc" }],
};

function recordIds(rows: readonly unknown[]): string[] {
	return (rows as readonly { id: string }[]).map((row) => row.id);
}

function expectIds(rows: readonly unknown[], expected: string[]): void {
	const actual = recordIds(rows);
	if (JSON.stringify(actual) !== JSON.stringify(expected)) {
		throw new Error(
			`Expected sort order ${expected.join(",")}, got ${actual.join(",")}`,
		);
	}
}

export async function run(port: number = 3000): Promise<void> {
	const client = createClient({ url: `ws://127.0.0.1:${port}` });

	try {
		await client.connect();
		await Promise.all([
			client.store.set(["items", IDS[0]], {
				priority: 2,
				metrics: { rank: 1 },
				tags: ["sort-proof"],
			}),
			client.store.set(["items", IDS[1]], {
				priority: 2,
				metrics: { rank: 1 },
				tags: ["sort-proof"],
			}),
			client.store.set(["items", IDS[2]], {
				priority: 2,
				metrics: { rank: 2 },
				tags: ["sort-proof"],
			}),
			client.store.set(["items", IDS[3]], {
				priority: 1,
				metrics: { rank: 0 },
				tags: ["sort-proof"],
			}),
			client.store.set(["items", IDS[4]], {
				priority: 1,
				tags: ["sort-proof"],
			}),
		]);

		const first = await client.store.query("items", { ...OPTIONS, limit: 2 });
		expectIds(first, [IDS[0], IDS[1]]);
		if (first.nextCursor === null)
			throw new Error("First sort page has no cursor");
		const second = await client.store.query("items", {
			...OPTIONS,
			limit: 2,
			after: first.nextCursor,
		});
		expectIds(second, [IDS[2], IDS[3]]);
		if (second.nextCursor === null)
			throw new Error("Second sort page has no cursor");
		const third = await client.store.query("items", {
			...OPTIONS,
			limit: 2,
			after: second.nextCursor,
		});
		expectIds(third, [IDS[4]]);
		if (third.nextCursor !== null)
			throw new Error("Final sort page unexpectedly has a cursor");

		// subscribeRows exposes no loadMore, so this one stays a raw handle.
		const limited = client.store.subscribe(
			"items",
			{ ...OPTIONS, limit: 2 },
			() => {},
		);
		await limited.ready;
		await eventually(
			"limited sort snapshot",
			() => limited.getSnapshot().length === 2,
		);
		expectIds(limited.getSnapshot(), [IDS[0], IDS[1]]);
		await limited.loadMore();
		await eventually(
			"first sorted loadMore",
			() => limited.getSnapshot().length === 4,
		);
		expectIds(limited.getSnapshot(), [IDS[0], IDS[1], IDS[2], IDS[3]]);
		await limited.loadMore();
		await eventually(
			"second sorted loadMore",
			() => limited.getSnapshot().length === 5,
		);
		expectIds(limited.getSnapshot(), IDS);
		limited.unsubscribe();

		const live = await subscribeRows(client, "items", OPTIONS);
		expectIds(await live.next((rows) => rows.length === 5), IDS);

		await client.store.set(["items", IDS[2]], {
			priority: 3,
			metrics: { rank: 2 },
			tags: ["sort-proof"],
		});
		expectIds(await live.next((rows) => recordIds(rows)[0] === IDS[2]), [
			IDS[2],
			IDS[0],
			IDS[1],
			IDS[3],
			IDS[4],
		]);

		console.log("E2E multi-field sorting and pagination passed.");
	} finally {
		client.disconnect();
	}
}
