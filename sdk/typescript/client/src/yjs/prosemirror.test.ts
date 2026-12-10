import { describe, expect, test } from "bun:test";

import {
	cursorFromPresence,
	cursorToPresence,
	pickRelativePosition,
} from "./prosemirror.js";

describe("presence cursor", () => {
	const anchor = {
		type: { client: 4, clock: 9 },
		tname: "default",
		item: { client: 7, clock: 3 },
		assoc: 0,
	};
	// The form y-tiptap produces for a caret on an empty non-text node: a root
	// type ID and nothing else. Dropping it used to crash every peer.
	const emptyNode = { type: { client: 4, clock: 9 }, assoc: 0 };

	test("keeps every reference and nulls the absent leaves", () => {
		expect(cursorToPresence({ anchor, head: emptyNode })).toEqual({
			anchor: {
				type: { client: 4, clock: 9 },
				tname: "default",
				item: { client: 7, clock: 3 },
				assoc: 0,
			},
			head: {
				type: { client: 4, clock: 9 },
				tname: null,
				item: { client: null, clock: null },
				assoc: 0,
			},
		});
	});

	test("drops a position with no reference at all", () => {
		expect(pickRelativePosition({ assoc: 0 })).toBeNull();
		expect(pickRelativePosition(null)).toBeNull();
		expect(
			cursorToPresence({ anchor: { assoc: 0 }, head: emptyNode }),
		).toBeNull();
	});

	test("restores awareness state from presence", () => {
		expect(
			cursorFromPresence({
				anchor: {
					type: { client: 4, clock: 9 },
					tname: "default",
					item: { client: 7, clock: 3 },
					assoc: 0,
				},
				head: {
					type: { client: 4, clock: 9 },
					tname: null,
					item: { client: null, clock: null },
					assoc: 0,
				},
			}),
		).toEqual({
			anchor: {
				type: { client: 4, clock: 9 },
				tname: "default",
				item: { client: 7, clock: 3 },
				assoc: 0,
			},
			head: { type: { client: 4, clock: 9 }, assoc: 0 },
		});
	});

	test("omits a cursor that cannot be placed", () => {
		expect(cursorFromPresence(null)).toBeNull();
		expect(
			cursorFromPresence({
				anchor: { assoc: 0 },
				head: { assoc: 0 },
			}),
		).toBeNull();
		expect(cursorToPresence({})).toBeNull();
	});
});
