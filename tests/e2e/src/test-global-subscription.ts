import { createClient } from "@zyncbase/client";
import { eventually } from "@zyncbase/testing";

/**
 * A collection declared `namespaced: false` is stored, read and notified under
 * the global namespace, so a subscription in one namespace must see rows
 * written from another namespace — including later updates, not just the
 * initial snapshot.
 */
export async function run(port: number): Promise<void> {
	const url = `ws://127.0.0.1:${port}`;
	const writer = createClient({ url, storeNamespace: "public" });
	const reader = createClient({ url, storeNamespace: "other" });

	try {
		await Promise.all([writer.connect(), reader.connect()]);

		await writer.store.set(["globals", "one"], { title: "from writer" });

		const handle = reader.store.listen(["globals", "one"], () => {});
		const title = () =>
			(handle.getSnapshot() as { title?: string } | null | undefined)?.title;
		try {
			await handle.ready;
			await eventually(
				"the initial global row",
				() => title() === "from writer",
			);

			await writer.store.set(["globals", "one"], { title: "after update" });
			await eventually(
				"the live delta for the global row",
				() => title() === "after update",
			);
		} finally {
			handle.unlisten();
		}

		console.log("E2E global-collection subscription passed.");
	} finally {
		reader.disconnect();
		writer.disconnect();
	}
}
