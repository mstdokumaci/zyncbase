import { describe, expect, test } from "bun:test";
import type { ZyncBaseClient } from "@zyncbase/client";
import { registerActionHandlers } from "./worker";

describe("registerActionHandlers", () => {
	test("registers the handler map with one call", async () => {
		const calls: [string[], unknown][] = [];
		const client = {
			actions: {
				async handleAll(handlers: Record<string, unknown>, options: unknown) {
					calls.push([Object.keys(handlers), options]);
				},
			},
		} as unknown as ZyncBaseClient;
		await registerActionHandlers(
			client,
			{
				checkout: async () => ({ ok: true }),
				player_move: async () => {},
			},
			{ pattern: "room:*" },
		);
		expect(calls).toEqual([
			[["checkout", "player_move"], { pattern: "room:*" }],
		]);
	});

	test("propagates a registration failure", async () => {
		const client = {
			actions: {
				async handleAll() {
					throw new Error("denied");
				},
			},
		} as unknown as ZyncBaseClient;
		await expect(
			registerActionHandlers(client, { checkout: async () => ({}) }),
		).rejects.toThrow("denied");
	});
});
