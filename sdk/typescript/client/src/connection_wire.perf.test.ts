import { describe, expect, test } from "bun:test";
import { decode } from "@msgpack/msgpack";
import { ConnectionWireCodec, WireMessageType } from "./connection_wire.js";
import { buildBatch, buildSet } from "./store_wire.js";

describe("ConnectionWireCodec encode performance", () => {
	test("small StoreSet encode stays within budget", async () => {
		const codec = new ConnectionWireCodec();
		await codec.applySchemaSync({
			type: "SchemaSync",
			version: "1.0.0",
			tables: ["users"],
			fields: [["id", "name", "score"]],
			fieldFlags: [[0b10, 0, 0]],
		});
		const message = buildSet(
			["users", "0189abcd-ef12-7345-89ab-cdef00000001"],
			{ name: "Ada", score: 42 },
		).message;

		for (let i = 0; i < 5_000; i++) codec.encode(message, i);
		const iterations = 50_000;
		const started = performance.now();
		let last: Uint8Array | undefined;
		for (let i = 0; i < iterations; i++) {
			last = codec.encode(message, i).bytes;
		}
		const elapsedMs = performance.now() - started;

		console.log(
			`StoreSet encode (${iterations} calls) [ms]: ${elapsedMs.toFixed(1)}  ` +
				`(${((elapsedMs / iterations) * 1000).toFixed(2)}µs/call)`,
		);

		expect(last).toBeDefined();
		expect(decode(last as Uint8Array)[0]).toBe(WireMessageType.StoreSet);
		expect(elapsedMs).toBeLessThan(500);
	});

	test("500-op StoreBatch encode stays within budget", async () => {
		const codec = new ConnectionWireCodec();
		await codec.applySchemaSync({
			type: "SchemaSync",
			version: "1.0.0",
			tables: ["users"],
			fields: [["id", "name", "score"]],
			fieldFlags: [[0b10, 0, 0]],
		});
		const message = buildBatch(
			Array.from({ length: 500 }, (_, i) => ({
				op: "set" as const,
				path: [
					"users",
					`0189abcd-ef12-7345-89ab-cdef${String(i).padStart(8, "0")}`,
				],
				value: { name: `User ${i}`, score: i },
			})),
		);

		for (let i = 0; i < 50; i++) codec.encode(message, i);
		const iterations = 1_000;
		const started = performance.now();
		let last: Uint8Array | undefined;
		for (let i = 0; i < iterations; i++) {
			last = codec.encode(message, i).bytes;
		}
		const elapsedMs = performance.now() - started;

		console.log(
			`StoreBatch 500 ops encode (${iterations} calls) [ms]: ${elapsedMs.toFixed(1)}  ` +
				`(${((elapsedMs / iterations) * 1000).toFixed(0)}µs/call)`,
		);

		const decoded = decode(last as Uint8Array) as unknown[];
		expect(decoded[0]).toBe(WireMessageType.StoreBatch);
		expect((decoded[2] as unknown[]).length).toBe(500);
		expect(elapsedMs).toBeLessThan(2_000);
	});

	test("nested presence encode stays within budget", async () => {
		const codec = new ConnectionWireCodec();
		await codec.applySchemaSync({
			type: "SchemaSync",
			version: "1.0.0",
			tables: ["users"],
			fields: [["id"]],
			fieldFlags: [[0b10]],
			presenceUserFields: [
				"cursor__anchor__type__client",
				"cursor__anchor__type__name",
				"cursor__anchor__item__clock",
				"cursor__head__type__client",
				"cursor__head__item__clock",
				"status",
			],
		});
		const data = {
			cursor: {
				anchor: { type: { client: "w1", name: "title" }, item: { clock: 12 } },
				head: { type: { client: "w2" }, item: { clock: 34 } },
			},
			status: "editing",
		};
		const expected = codec.schema.encodePresenceUserValue(data);
		const message = { type: "PresenceSet" as const, data };

		for (let i = 0; i < 5_000; i++) codec.encode(message, i);
		const iterations = 50_000;
		const started = performance.now();
		let last: Uint8Array | undefined;
		for (let i = 0; i < iterations; i++) {
			last = codec.encode(message, i).bytes;
		}
		const elapsedMs = performance.now() - started;

		console.log(
			`PresenceSet nested encode (${iterations} calls) [ms]: ${elapsedMs.toFixed(1)}  ` +
				`(${((elapsedMs / iterations) * 1000).toFixed(2)}µs/call)`,
		);

		const decoded = decode(last as Uint8Array) as unknown[];
		expect(decoded[2]).toEqual(expected);
		expect(elapsedMs).toBeLessThan(600);
	});
});
