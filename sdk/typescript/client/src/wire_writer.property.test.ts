import { describe, expect, test } from "bun:test";
import { encode } from "@msgpack/msgpack";
import fc from "fast-check";
import { writeMsgpack } from "./wire_writer.js";

const leafArb = fc.oneof(
	fc.constant(null),
	fc.boolean(),
	fc.integer({ min: Number.MIN_SAFE_INTEGER, max: Number.MAX_SAFE_INTEGER }),
	fc.double({ noNaN: true, noDefaultInfinity: true }),
	fc.fullUnicodeString({ maxLength: 80 }),
	fc.uint8Array({ maxLength: 40 }),
);

const genericValueArb = fc.oneof(
	leafArb,
	fc.array(leafArb, { maxLength: 8 }),
	fc.dictionary(fc.fullUnicodeString({ minLength: 0, maxLength: 8 }), leafArb, {
		maxKeys: 6,
	}),
	fc.array(fc.array(leafArb, { maxLength: 4 }), { maxLength: 4 }),
);

describe("writeMsgpack", () => {
	test("matches @msgpack.encode byte-for-byte for generic values", () => {
		fc.assert(
			fc.property(genericValueArb, (value) => {
				expect(writeMsgpack(value)).toEqual(encode(value));
			}),
			{ numRuns: 200 },
		);
	});
});
