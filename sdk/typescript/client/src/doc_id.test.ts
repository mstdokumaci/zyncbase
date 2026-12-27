import { describe, expect, test } from "bun:test";
import { compareDocIds, packDocId, unpackDocId } from "./doc_id.js";
import { ErrorCodes, ZyncBaseError } from "./errors.js";
import { generateUUIDv7 } from "./uuid.js";

function compareBytes(a: Uint8Array, b: Uint8Array): number {
	for (let i = 0; i < Math.min(a.length, b.length); i += 1) {
		if (a[i] !== b[i]) return a[i] - b[i];
	}
	return a.length - b.length;
}

describe("doc_id", () => {
	test("round-trips canonical UUIDv7 strings", () => {
		const id = generateUUIDv7();
		expect(unpackDocId(packDocId(id))).toBe(id);
	});

	test("handles UUID cache collisions without aliasing mutable buffers", () => {
		const first = "019c1e50-7d11-7000-8000-000000000001";
		const second = "019c1e50-7d11-7000-8000-000000001001";
		const packed = packDocId(first);
		expect(unpackDocId(packed)).toBe(first);
		packed.set(packDocId(second));
		expect(unpackDocId(packed)).toBe(second);
		expect(unpackDocId(packDocId(first))).toBe(first);

		const firstPacked = packDocId(first);
		const secondPacked = packDocId(second);
		const scratch = new Uint8Array(16);
		for (let i = 0; i < 20; i += 1) {
			scratch.set(firstPacked);
			expect(unpackDocId(scratch)).toBe(first);
			scratch.set(secondPacked);
			expect(unpackDocId(scratch)).toBe(second);
		}
	});

	test("round-trips short IDs", () => {
		expect(unpackDocId(packDocId("a"))).toBe("a");
		expect(unpackDocId(packDocId("abc_09-z"))).toBe("abc_09-z");
		expect(unpackDocId(packDocId("zzzzzzzzzzzzzzzzzzzzzzzz"))).toBe(
			"zzzzzzzzzzzzzzzzzzzzzzzz",
		);
	});

	test("handles short ID cache collisions without aliasing mutable buffers", () => {
		const first = "cache_t";
		const second = "cache_1e";
		const packed = packDocId(first);
		expect(unpackDocId(packed)).toBe(first);
		packed.set(packDocId(second));
		expect(unpackDocId(packed)).toBe(second);
		expect(unpackDocId(packDocId(first))).toBe(first);
	});

	test("preserves lexicographic order among short IDs", () => {
		const ordered = ["-", "0", "9", "_", "a", "aa", "ab", "b", "zz"];
		for (let i = 0; i < ordered.length - 1; i += 1) {
			const left = packDocId(ordered[i]);
			const right = packDocId(ordered[i + 1]);
			expect(compareBytes(left, right)).toBeLessThan(0);
		}
	});

	test("string comparison matches packed order across ID families", () => {
		const ids = [
			"-",
			"a",
			"aa",
			"z",
			"019c1e50-7d11-7000-8000-000000000000",
			"019c1e50-7d11-7fff-bfff-ffffffffffff",
		];
		for (const left of ids) {
			for (const right of ids) {
				expect(Math.sign(compareDocIds(left, right))).toBe(
					Math.sign(compareBytes(packDocId(left), packDocId(right))),
				);
			}
		}
	});

	test("comparison gives invalid IDs a deterministic non-throwing fallback", () => {
		const short = "valid-short";
		const uuid = "019c1e50-7d11-7000-8000-000000000000";
		const malformedUuid = "019c1e50-7d11-6000-8000-000000000000";
		expect(compareDocIds(short, uuid)).toBeLessThan(0);
		expect(compareDocIds(uuid, malformedUuid)).toBeLessThan(0);
		expect(compareDocIds(malformedUuid, uuid)).toBeGreaterThan(0);
		expect(compareDocIds(uuid, "INVALID-A")).toBeLessThan(0);
		expect(compareDocIds("INVALID-A", "INVALID-B")).toBeLessThan(0);
	});

	test("fast UUIDv7 packing matches the BigInt reference byte for byte", () => {
		const referencePack = (uuid: string): Uint8Array => {
			const bytes = new Uint8Array(16);
			const hex = uuid.replaceAll("-", "");
			for (let i = 0; i < 16; i += 1) {
				bytes[i] = Number.parseInt(hex.slice(i * 2, i * 2 + 2), 16);
			}
			let payload = 0n;
			for (let i = 0; i < 6; i += 1)
				payload = (payload << 8n) | BigInt(bytes[i]);
			payload = (payload << 4n) | BigInt(bytes[6] & 0x0f);
			payload = (payload << 8n) | BigInt(bytes[7]);
			payload = (payload << 6n) | BigInt(bytes[8] & 0x3f);
			for (let i = 9; i < 16; i += 1)
				payload = (payload << 8n) | BigInt(bytes[i]);
			let packed = (1n << 127n) | payload;
			const out = new Uint8Array(16);
			for (let i = 15; i >= 0; i -= 1) {
				out[i] = Number(packed & 0xffn);
				packed >>= 8n;
			}
			return out;
		};
		const hex = "0123456789abcdef";
		for (let i = 0; i < 200; i += 1) {
			const chars = Array.from(
				{ length: 32 },
				(_, j) => hex[(i * 7 + j * 13 + (j >> 2)) & 15],
			).join("");
			const uuid = `${chars.slice(0, 8)}-${chars.slice(8, 12)}-7${chars.slice(13, 16)}-${"89ab"[i % 4]}${chars.slice(17, 20)}-${chars.slice(20, 32)}`;
			expect(packDocId(uuid)).toEqual(referencePack(uuid));
		}
		const invalid = [
			"018F0000-0000-7000-8000-000000000001",
			"018f0000-0000-6000-8000-000000000001",
			"018f0000-0000-7000-c000-000000000001",
			"018f0000-0000-7000-8000-00000000000g",
			"018f0000_0000-7000-8000-000000000001",
		];
		for (const uuid of invalid) {
			expect(() => packDocId(uuid)).toThrow(ZyncBaseError);
		}
	});

	test("rejects invalid short IDs immediately", () => {
		const invalid = [
			"",
			"A",
			"has.dot",
			"contains/slash",
			"waytoolongwaytoolongwaytoolong",
		];
		for (const id of invalid) {
			expect(() => packDocId(id, ErrorCodes.INVALID_PATH)).toThrow(
				ZyncBaseError,
			);
			try {
				packDocId(id, ErrorCodes.INVALID_PATH);
			} catch (error) {
				expect((error as ZyncBaseError).code).toBe(ErrorCodes.INVALID_PATH);
			}
		}
	});
});
