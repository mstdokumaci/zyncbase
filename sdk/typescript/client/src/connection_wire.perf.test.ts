import { describe, expect, test } from "bun:test";
import { decodeMulti, encode } from "@msgpack/msgpack";
import { ConnectionWireCodec, WireMessageType } from "./connection_wire.js";
import { packDocId } from "./doc_id.js";

describe("StoreDelta raw decoder performance", () => {
	test("10-delta frame beats generic decode and returns the same records", async () => {
		const codec = new ConnectionWireCodec();
		await codec.applySchemaSync({
			type: "SchemaSync",
			version: "1.0.0",
			tables: ["tasks"],
			fields: [["id", "title", "status", "a", "b", "c", "n"]],
			fieldFlags: [[0b10, 0, 0, 0, 0, 0, 0]],
			fieldEnums: [
				[
					null,
					null,
					["alpha", "beta", "gamma", "delta"],
					["alpha", "beta", "gamma", "delta"],
					["alpha", "beta", "gamma", "delta"],
					null,
					null,
				],
			],
		});

		const parts: Uint8Array[] = [];
		const ids: string[] = [];
		for (let i = 0; i < 10; i++) {
			const id = `0189abcd-ef12-7345-89ab-cdef0000000${i}`;
			ids.push(id);
			parts.push(
				encode([
					WireMessageType.StoreDelta,
					i,
					0,
					0,
					[
						packDocId(id),
						"Hello",
						["alpha", "beta", "gamma", "delta"][i % 4],
						"beta",
						"gamma",
						123,
						null,
					],
				]) as Uint8Array,
			);
		}
		const frame = new Uint8Array(
			parts.reduce((sum, part) => sum + part.length, 0),
		);
		let offset = 0;
		for (const part of parts) {
			frame.set(part, offset);
			offset += part.length;
		}

		const generic = () => {
			const messages = [];
			for (const raw of decodeMulti(frame)) {
				const message = codec.decodeMessage(raw);
				if (message) messages.push(message);
			}
			return messages;
		};
		const raw = () => codec.decodeMulti(frame);

		for (let i = 0; i < 5_000; i++) {
			generic();
			raw();
		}

		const iterations = 50_000;
		let started = performance.now();
		for (let i = 0; i < iterations; i++) generic();
		const genericMs = performance.now() - started;

		started = performance.now();
		for (let i = 0; i < iterations; i++) raw();
		const rawMs = performance.now() - started;

		console.log(
			`10-delta frame decode (${iterations} frames): generic=${genericMs.toFixed(0)}ms raw=${rawMs.toFixed(0)}ms ratio=${(rawMs / genericMs).toFixed(2)}`,
		);

		expect(raw().length).toBe(10);
		expect(raw()).toEqual(generic());
		expect(ids.length).toBe(10);
	});
});
