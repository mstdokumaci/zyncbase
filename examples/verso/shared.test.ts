import { describe, expect, test } from "bun:test";
import {
	assignColors,
	COLORS,
	relativeTime,
	type UserRow,
	userOf,
} from "./shared";

function user(id: string, name: string): UserRow {
	return {
		id,
		owner_id: id,
		created_at: 1,
		updated_at: 1,
		name,
	};
}

describe("presence colors", () => {
	test("sorted ids are dealt distinct palette colors in order", () => {
		const dealt = assignColors(["u2", "u1"]);
		expect(dealt.get("u1")).toBe(COLORS[0]);
		expect(dealt.get("u2")).toBe(COLORS[1]);
	});

	test("a leaver's color is freed for whoever remains", () => {
		expect(assignColors(["u2", "u1"]).get("u2")).toBe(COLORS[1]);
		expect(assignColors(["u2"]).get("u2")).toBe(COLORS[0]);
	});

	test("duplicates and blanks are ignored, palette wraps past sixteen", () => {
		// Zero-padded so lexicographic sort matches numeric order.
		const ids = [
			"",
			...Array.from({ length: 17 }, (_, i) => `u${String(i).padStart(2, "0")}`),
			"u00",
			"u00",
		];
		const dealt = assignColors(ids);
		expect(dealt.size).toBe(17);
		expect(dealt.get("u16")).toBe(COLORS[0]);
		expect(new Set(COLORS).size).toBe(16);
	});
});

describe("people lookup", () => {
	const people = new Map([["u1", user("u1", "Ada")]]);

	test("finds the profile behind an owner id", () => {
		expect(userOf("u1", people)?.name).toBe("Ada");
	});

	test("unknown or absent owners have no profile", () => {
		expect(userOf("u2", people)).toBeUndefined();
		expect(userOf(undefined, people)).toBeUndefined();
	});
});

describe("relative time", () => {
	const micro = (msAgo: number) => (Date.now() - msAgo) * 1000;

	test("near timestamps read as just now", () => {
		expect(relativeTime(micro(10_000))).toBe("just now");
	});

	test("older timestamps pick the matching unit", () => {
		expect(relativeTime(micro(5 * 60_000))).toBe("5 minutes ago");
		expect(relativeTime(micro(3 * 3_600_000))).toBe("3 hours ago");
		expect(relativeTime(micro(3 * 86_400_000))).toBe("3 days ago");
	});
});
