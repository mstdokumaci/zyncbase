import type { JsonValue } from "@zyncbase/client";
import { ZyncBaseClient } from "./client";

const WAIT_MS = 10_000;
const NAMESPACE = "store-handles";

async function waitFor(label: string, check: () => boolean): Promise<void> {
	const deadline = Date.now() + WAIT_MS;
	while (Date.now() < deadline) {
		if (check()) return;
		await Bun.sleep(20);
	}
	throw new Error(`Timed out waiting for ${label}`);
}

function check(condition: boolean, message: string): void {
	if (!condition) throw new Error(message);
}

function titlesOf(rows: JsonValue[]): string[] {
	return rows.map((row) => String((row as { title?: unknown }).title ?? ""));
}

function titleOf(value: unknown): string | undefined {
	const title = (value as { title?: unknown } | null)?.title;
	return typeof title === "string" ? title : undefined;
}

/**
 * Store handles against a real server: `subscribe`/`listen` return their
 * handle synchronously, the initial snapshot lands before `ready` resolves,
 * a peer's write streams in live, and a detached handle goes quiet at once.
 */
export async function run(port: number): Promise<void> {
	const writer = new ZyncBaseClient(`ws://127.0.0.1:${port}`);
	const reader = new ZyncBaseClient(`ws://127.0.0.1:${port}`);

	try {
		await Promise.all([writer.connect(), reader.connect()]);
		await Promise.all([
			writer.setNamespace(NAMESPACE),
			reader.setNamespace(NAMESPACE),
		]);
		await writer.store.set(["tasks", "h1"], { title: "first" });

		// subscribe: the handle exists before any round trip.
		const deliveries: string[][] = [];
		const sub = reader.store.subscribe("tasks", {}, (rows) =>
			deliveries.push(titlesOf(rows)),
		);
		check(
			!sub.disposed && sub.error === null && sub.getSnapshot().length === 0,
			"A fresh subscription handle starts live and empty",
		);
		await sub.ready;
		check(
			JSON.stringify(deliveries) === JSON.stringify([["first"]]),
			`The initial snapshot must arrive before ready, got ${JSON.stringify(deliveries)}`,
		);

		await writer.store.set(["tasks", "h2"], { title: "second" });
		await waitFor("the peer write on the subscription", () =>
			(deliveries.at(-1) ?? []).includes("second"),
		);

		sub.unsubscribe();
		check(sub.disposed, "unsubscribe() disposes the handle");
		const quietAt = deliveries.length;

		// listen: an absent document delivers null before ready resolves.
		const values: unknown[] = [];
		const probe = reader.store.listen(["tasks", "h3"], (value) =>
			values.push(value),
		);
		await probe.ready;
		check(
			values.length === 1 && values[0] === null,
			`An absent document must deliver null before ready, got ${JSON.stringify(values)}`,
		);

		// The probe mirrors the path; once it sees the write, the detached
		// subscription has had its chance to fire and must not have.
		await writer.store.set(["tasks", "h3"], { title: "third" });
		await waitFor("the listen to mirror the peer write", () =>
			values.some((value) => titleOf(value) === "third"),
		);
		check(
			titleOf(probe.getSnapshot()) === "third",
			"getSnapshot() mirrors the last delivered value",
		);
		await Bun.sleep(100);
		check(
			deliveries.length === quietAt,
			`A detached subscription must go quiet, got ${JSON.stringify(deliveries.slice(quietAt))}`,
		);
		probe.unlisten();

		console.log("E2E synchronous store handles passed.");
	} finally {
		reader.close();
		writer.close();
	}
}
