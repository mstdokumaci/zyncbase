import { describe, expect, test } from "bun:test";
import { startZyncBase } from "../lib/dev.js";

describe("startZyncBase", () => {
	test("rejects invalid origins before starting", async () => {
		await expect(
			startZyncBase({
				name: "invalid-origins",
				schema: "unused.json",
				origins: ["not a url"],
			}),
		).rejects.toThrow();
	});
});
