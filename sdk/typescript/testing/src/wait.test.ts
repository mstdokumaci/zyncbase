import { expect, test } from "bun:test";
import { eventually } from "../src/index.js";

// The server-backed waiters run in tests/e2e/src/testing-e2e.test.ts.
test("eventually resolves and times out", async () => {
	let count = 0;
	await expect(
		eventually("count to 3", () => (++count >= 3 ? count : 0)),
	).resolves.toBe(3);
	await expect(eventually("never", () => false, 100)).rejects.toThrow(
		"Timed out: never",
	);
});

test("eventually times out a check that never settles", async () => {
	await expect(
		eventually("hung", () => new Promise<boolean>(() => {}), 100),
	).rejects.toThrow("Timed out: hung");
});
