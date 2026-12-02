import { describe, expect, test } from "bun:test";
import { decode, encode } from "@msgpack/msgpack";
import {
	fromBase64,
	probeStoreFrame,
	rebaseDocId,
	rebaseNamespace,
} from "./protocol";

function encodeBase64(value: unknown): string {
	return Buffer.from(encode(value)).toString("base64");
}

function storeSet(id: Uint8Array, value: string) {
	return [0x11, 6, [1, id], [3, value], null];
}

describe("rebaseNamespace", () => {
	test("changes only the namespace", () => {
		const template = encodeBase64([0x10, 1, "public"]);
		const decoded = decode(fromBase64(rebaseNamespace(template, "public-s2")));
		expect(decoded).toEqual([0x10, 1, "public-s2"]);
	});
});

describe("rebaseDocId", () => {
	const id = new Uint8Array(16).fill(0x80);

	test("shard 0 keeps the captured frame", () => {
		const template = encodeBase64(storeSet(id, "item-0"));
		expect(rebaseDocId(template, 0)).toBe(template);
	});

	test("patches only the last id byte", () => {
		const template = encodeBase64(storeSet(id, "item-0"));
		const decoded = decode(fromBase64(rebaseDocId(template, 3))) as [
			number,
			number,
			[number, Uint8Array],
		];
		const rebased = decoded[2][1];
		expect(rebased).toBeInstanceOf(Uint8Array);
		expect([...rebased.slice(0, -1)]).toEqual([...id.slice(0, -1)]);
		expect(rebased.at(-1)).toBe(0x80 ^ 3);
	});

	test("create and update for one doc share the id", () => {
		const create = rebaseDocId(encodeBase64(storeSet(id, "item-0")), 2);
		const update = rebaseDocId(encodeBase64(storeSet(id, "updated-item-0")), 2);
		const createId = (
			decode(fromBase64(create)) as [number, number, [number, Uint8Array]]
		)[2][1];
		const updateId = (
			decode(fromBase64(update)) as [number, number, [number, Uint8Array]]
		)[2][1];
		expect(updateId).toEqual(createId);
	});
});

describe("probeStoreFrame", () => {
	test("replaces the string field without touching the document id", () => {
		const id = new Uint8Array(16).fill(0x80);
		const template = encodeBase64(storeSet(id, "item-0"));
		const decoded = decode(
			fromBase64(probeStoreFrame(template, "probe-1")),
		) as [number, number, [number, Uint8Array], unknown[]];
		expect(decoded[2][1]).toEqual(id);
		expect(decoded[3]).toContain("probe-1");
		expect(decoded[3]).not.toContain("item-0");
	});
});
