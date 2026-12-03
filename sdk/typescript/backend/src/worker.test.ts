import { describe, expect, test } from "bun:test";
import type { ZyncBaseClient } from "@zyncbase/client";
import { registerActionHandlers } from "./worker";

describe("registerActionHandlers", () => {
	test("registers each handler by name", async () => {
		const names: string[] = [];
		const client = {
			actions: {
				async handle(name: string) {
					names.push(name);
				},
			},
		} as unknown as ZyncBaseClient;
		await registerActionHandlers(client, {
			checkout: async () => ({ ok: true }),
			player_move: async () => {},
		});
		expect(names).toEqual(["checkout", "player_move"]);
	});

	test("propagates a registration failure", async () => {
		const client = {
			actions: {
				async handle(name: string) {
					throw new Error(`no ${name}`);
				},
			},
		} as unknown as ZyncBaseClient;
		await expect(
			registerActionHandlers(client, { checkout: async () => ({}) }),
		).rejects.toThrow("no checkout");
	});
});
