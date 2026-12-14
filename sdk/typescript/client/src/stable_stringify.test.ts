import { describe, expect, test } from "bun:test";
import { stableStringify } from "./stable_stringify.js";

describe("stableStringify", () => {
	test("sorts object keys at every depth", () => {
		expect(stableStringify({ b: 1, a: { d: [2], c: null } })).toBe(
			stableStringify({ a: { c: null, d: [2] }, b: 1 }),
		);
	});

	test("skips undefined object entries but keeps undefined and null scalars apart", () => {
		expect(stableStringify({ a: 1, b: undefined })).toBe(
			stableStringify({ a: 1 }),
		);
		expect(stableStringify(undefined)).toBe("undefined");
		expect(stableStringify(null)).toBe("null");
		expect(stableStringify([undefined])).not.toBe(stableStringify([null]));
	});

	test("encodes Uint8Array by content without colliding with strings", () => {
		const bytes = stableStringify(new Uint8Array([0, 15, 255]));
		expect(bytes).toBe("u8:000fff");
		expect(stableStringify(new Uint8Array([0, 15, 255]))).toBe(bytes);
		expect(stableStringify(new Uint8Array([1]))).not.toBe(bytes);
		expect(stableStringify("u8:000fff")).not.toBe(bytes);
	});
});
