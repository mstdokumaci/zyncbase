import { describe, expect, test } from "bun:test";

import * as Y from "yjs";
import { SchemaDictionary } from "../schema_dictionary.js";
import type { JsonValue, Presence } from "../types.js";
import {
	type AwarenessPresence,
	PresenceAwarenessBridge,
} from "./awareness.js";
import {
	pickRelativePosition,
	prosemirrorFromPresence,
	prosemirrorToPresence,
} from "./prosemirror.js";
import { FakePresence } from "./test-helpers.js";

const NAMESPACE = "doc-1";

interface TestClient extends AwarenessPresence {
	presenceNamespace: string;
}

interface Harness {
	bridge: PresenceAwarenessBridge;
	presence: FakePresence;
	client: TestClient;
	errors: unknown[];
}

function makeHarness(
	doc: Y.Doc,
	options: { namespace?: string } = {},
): Harness {
	const presence = new FakePresence();
	const client: TestClient = {
		presence: presence as unknown as Presence,
		presenceNamespace: NAMESPACE,
	};
	const errors: unknown[] = [];
	const bridge = new PresenceAwarenessBridge({
		doc,
		client,
		namespace: options.namespace ?? NAMESPACE,
		onError: (error) => errors.push(error),
	});
	return { bridge, presence, client, errors };
}

function lastSet(presence: FakePresence): Record<string, unknown> {
	const call = presence.setCalls.at(-1);
	if (call === undefined) throw new Error("no presence.set call");
	return call;
}

function flush(): Promise<void> {
	return new Promise((resolve) => setTimeout(resolve, 0));
}

describe("PresenceAwarenessBridge local state", () => {
	test("publishes the local state with the client id and clears removed keys", () => {
		const doc = new Y.Doc();
		const { bridge, presence } = makeHarness(doc);
		bridge.start();

		expect(presence.setCalls[0]).toEqual({ yjsClientId: doc.clientID });

		bridge.awareness.setLocalStateField("cursor", { x: 1, y: 2 });
		expect(lastSet(presence)).toEqual({
			cursor: { x: 1, y: 2 },
			yjsClientId: doc.clientID,
		});

		bridge.awareness.setLocalState({});
		expect(lastSet(presence)).toEqual({
			cursor: { x: null, y: null },
			yjsClientId: doc.clientID,
		});

		bridge.destroy();
		doc.destroy();
	});

	test("carries a real relative position without reshaping it", () => {
		const doc = new Y.Doc();
		doc.getText("body").insert(0, "hello");
		const { bridge, presence } = makeHarness(doc);
		bridge.start();

		const at = Y.createRelativePositionFromTypeIndex(doc.getText("body"), 3);
		bridge.awareness.setLocalStateField("cursor", { anchor: at, head: at });
		const cursor = lastSet(presence).cursor as {
			anchor: Record<string, unknown>;
		};
		// Null leaves are preserved on the first write so a stale leaf from
		// another connection of the same user is cleared.
		expect(cursor.anchor).toEqual({
			type: null,
			...Y.relativePositionToJSON(at),
		});
		expect(cursor.anchor.tname).toBe("body");

		// A caret on an empty node has a root type ID and nothing else; dropping
		// it makes ProseMirror-based peers throw "Unexpected case".
		const typeOnly = Y.createRelativePositionFromJSON({
			type: { client: doc.clientID, clock: 0 },
			assoc: 0,
		});
		bridge.awareness.setLocalStateField("cursor", {
			anchor: typeOnly,
			head: typeOnly,
		});
		const id = lastSet(presence).cursor as {
			anchor: {
				type?: { client: number; clock: number };
				tname?: string | null;
				item?: { client: number | null; clock: number | null };
			};
		};
		expect(id.anchor.type).toEqual({ client: doc.clientID, clock: 0 });
		// The absent leaves are cleared explicitly, so the previous position
		// cannot survive the merge.
		expect(id.anchor.tname).toBeNull();
		expect(id.anchor.item).toEqual({ client: null, clock: null });

		bridge.destroy();
		doc.destroy();
	});

	test("the first-write patch encodes against the presence schema", async () => {
		const doc = new Y.Doc();
		doc.getText("body").insert(0, "hello");
		const { bridge, presence } = makeHarness(doc);
		bridge.start();

		const at = Y.createRelativePositionFromTypeIndex(doc.getText("body"), 3);
		bridge.awareness.setLocalStateField("cursor", { anchor: at, head: at });

		const ends = ["anchor", "head"];
		const schema = new SchemaDictionary();
		await schema.processSchemaSync({
			version: "1.0.0",
			tables: ["users"],
			fields: [["id"]],
			fieldFlags: [[3]],
			presenceUserFields: [
				"yjsClientId",
				...ends.flatMap((end) => [
					`cursor__${end}__type__client`,
					`cursor__${end}__type__clock`,
					`cursor__${end}__tname`,
					`cursor__${end}__item__client`,
					`cursor__${end}__item__clock`,
					`cursor__${end}__assoc`,
				]),
			],
		});

		// The bridge keeps `type: null`; the encoder expands it to the
		// declared leaves instead of rejecting the namespace.
		expect(() =>
			schema.encodePresenceUserValue(
				lastSet(presence) as Record<string, JsonValue>,
			),
		).not.toThrow();

		bridge.destroy();
		doc.destroy();
	});

	test("clearing an object field expands it into leaf nulls", () => {
		const doc = new Y.Doc();
		const { bridge, presence } = makeHarness(doc);
		bridge.start();
		bridge.awareness.setLocalState({ cursor: { x: 1, y: 2 } });

		bridge.awareness.setLocalState({ cursor: null });
		expect(lastSet(presence)).toEqual({
			cursor: { x: null, y: null },
			yjsClientId: doc.clientID,
		});

		bridge.awareness.setLocalState({ cursor: { x: null, y: 2 } });
		expect(lastSet(presence)).toEqual({
			cursor: { x: null, y: 2 },
			yjsClientId: doc.clientID,
		});

		bridge.destroy();
		doc.destroy();
	});

	test("clears nested leaves omitted from a changed object", () => {
		const doc = new Y.Doc();
		const { bridge, presence } = makeHarness(doc);
		bridge.start();
		bridge.awareness.setLocalState({ cursor: { x: 1, y: 2 } });

		bridge.awareness.setLocalState({ cursor: { x: 3 } });
		expect(lastSet(presence)).toEqual({
			cursor: { x: 3, y: null },
			yjsClientId: doc.clientID,
		});

		bridge.destroy();
		doc.destroy();
	});

	test("retries a tombstone after the publish fails", async () => {
		const doc = new Y.Doc();
		const { bridge, presence } = makeHarness(doc);
		bridge.start();
		bridge.awareness.setLocalState({ cursor: { x: 1, y: 2 } });

		presence.failures = 1;
		bridge.awareness.setLocalState({});
		await flush();

		bridge.awareness.setLocalState({ status: "active" });
		expect(lastSet(presence)).toEqual({
			cursor: { x: null, y: null },
			status: "active",
			yjsClientId: doc.clientID,
		});

		bridge.destroy();
		doc.destroy();
	});

	test("clearing the local state removes the client id so peers drop the entry", () => {
		const doc = new Y.Doc();
		const { bridge, presence } = makeHarness(doc);
		bridge.start();
		bridge.awareness.setLocalState({ cursor: { x: 1, y: 2 } });

		bridge.awareness.setLocalState(null);
		expect(lastSet(presence)).toEqual({
			cursor: { x: null, y: null },
			yjsClientId: null,
		});

		bridge.destroy();
		doc.destroy();
	});

	test("stop clears every field this bridge published", async () => {
		const doc = new Y.Doc();
		const { bridge, presence } = makeHarness(doc);
		bridge.start();
		bridge.awareness.setLocalState({ cursor: { x: 1, y: 2 } });
		await flush();

		bridge.stop();
		expect(lastSet(presence)).toEqual({
			cursor: { x: null, y: null },
			yjsClientId: null,
		});
		expect(presence.subscribers).toBe(0);
		doc.destroy();
	});
});

describe("PresenceAwarenessBridge remote state", () => {
	test("applies presence entries as awareness states and removes leavers", () => {
		const doc = new Y.Doc();
		const { bridge, presence } = makeHarness(doc);
		bridge.start();

		presence.emit([
			{
				userId: "u2",
				data: { yjsClientId: 4242, cursor: { x: 5, y: 6 } },
				joinedAt: 1,
			},
		]);
		expect(bridge.awareness.getStates().get(4242)).toEqual({
			cursor: { x: 5, y: 6 },
		});

		presence.emit([]);
		expect(bridge.awareness.getStates().has(4242)).toBe(false);

		bridge.destroy();
		doc.destroy();
	});

	test("restores a remote state removed by the awareness timeout", () => {
		const doc = new Y.Doc();
		const { bridge, presence } = makeHarness(doc);
		bridge.start();
		const entry = {
			userId: "u2",
			data: { yjsClientId: 99, cursor: { x: 1 } },
			joinedAt: 1,
		};
		presence.emit([entry]);
		expect(bridge.awareness.getStates().has(99)).toBe(true);

		// The awareness timeout deletes the state but keeps its meta clock.
		bridge.awareness.states.delete(99);
		presence.emit([entry]);
		expect(bridge.awareness.getStates().get(99)).toEqual({
			cursor: { x: 1 },
		});

		bridge.destroy();
		doc.destroy();
	});

	test("ignores entries without a client id, its own id, and duplicates", () => {
		const doc = new Y.Doc();
		const { bridge, presence } = makeHarness(doc);
		bridge.start();

		presence.emit([
			{ userId: "u1", data: { cursor: { x: 1 } }, joinedAt: 1 },
			{
				userId: "self",
				data: { yjsClientId: doc.clientID, cursor: { x: 2 } },
				joinedAt: 1,
			},
			{
				userId: "u2",
				data: { yjsClientId: 77, cursor: { x: 3 } },
				joinedAt: 1,
			},
			{
				userId: "u3",
				data: { yjsClientId: 77, cursor: { x: 4 } },
				joinedAt: 1,
			},
		]);

		expect(bridge.awareness.getLocalState()).toEqual({});
		expect(bridge.awareness.getStates().get(77)).toEqual({
			cursor: { x: 3 },
		});

		bridge.destroy();
		doc.destroy();
	});

	test("an unchanged snapshot refreshes the timeout without a new clock", () => {
		const doc = new Y.Doc();
		const { bridge, presence } = makeHarness(doc);
		bridge.start();

		const entry = {
			userId: "u2",
			data: { yjsClientId: 99, cursor: { x: 1 } },
			joinedAt: 1,
		};
		presence.emit([entry]);
		const meta = bridge.awareness.meta.get(99);
		expect(meta).toBeDefined();
		if (meta === undefined) throw new Error("missing meta");
		const clock = meta.clock;
		meta.lastUpdated = 0;

		presence.emit([entry]);
		expect(meta.clock).toBe(clock);
		expect(meta.lastUpdated).toBeGreaterThan(0);

		bridge.destroy();
		doc.destroy();
	});

	test("stop removes applied remote states", async () => {
		const doc = new Y.Doc();
		const { bridge, presence } = makeHarness(doc);
		bridge.start();
		presence.emit([
			{
				userId: "u2",
				data: { yjsClientId: 12, cursor: { x: 1 } },
				joinedAt: 1,
			},
		]);
		expect(bridge.awareness.getStates().has(12)).toBe(true);

		bridge.stop();
		expect(bridge.awareness.getStates().has(12)).toBe(false);
		await flush();
		doc.destroy();
	});
});

describe("PresenceAwarenessBridge guards", () => {
	test("pauses while the client namespace differs and resumes when it matches", () => {
		const doc = new Y.Doc();
		const { bridge, presence, client, errors } = makeHarness(doc, {
			namespace: "other",
		});
		bridge.start();
		expect(presence.setCalls).toHaveLength(0);
		expect(errors).toHaveLength(1);

		client.presenceNamespace = "other";
		bridge.awareness.setLocalStateField("cursor", { x: 1 });
		expect(lastSet(presence)).toEqual({
			cursor: { x: 1 },
			yjsClientId: doc.clientID,
		});

		bridge.destroy();
		doc.destroy();
	});

	test("allows one active bridge per client", async () => {
		const presence = new FakePresence();
		const client: AwarenessPresence = {
			presence: presence as unknown as Presence,
			presenceNamespace: NAMESPACE,
		};
		const errors: unknown[] = [];
		const firstDoc = new Y.Doc();
		const secondDoc = new Y.Doc();
		const first = new PresenceAwarenessBridge({
			doc: firstDoc,
			client,
			namespace: NAMESPACE,
			onError: (error) => errors.push(error),
		});
		const second = new PresenceAwarenessBridge({
			doc: secondDoc,
			client,
			namespace: NAMESPACE,
			onError: (error) => errors.push(error),
		});

		first.start();
		second.start();
		expect(errors).toHaveLength(1);
		expect(presence.subscribers).toBe(1);

		first.stop();
		await flush();
		expect(presence.subscribers).toBe(0);
		second.start();
		expect(presence.subscribers).toBe(1);

		second.destroy();
		firstDoc.destroy();
		secondDoc.destroy();
	});
});

describe("PresenceAwarenessBridge prosemirror preset", () => {
	const anchor = {
		type: { client: 4, clock: 9 },
		tname: "default",
		item: { client: 7, clock: 3 },
		assoc: 0,
	};
	// The form y-tiptap produces for a caret on an empty non-text node: a root
	// type ID and nothing else. Dropping it crashes every peer.
	const emptyNode = { type: { client: 4, clock: 9 }, assoc: 0 };

	function makePresetHarness(doc: Y.Doc): {
		bridge: PresenceAwarenessBridge;
		presence: FakePresence;
		errors: unknown[];
	} {
		const presence = new FakePresence();
		const errors: unknown[] = [];
		const bridge = new PresenceAwarenessBridge({
			doc,
			client: {
				presence: presence as unknown as Presence,
				presenceNamespace: NAMESPACE,
			},
			namespace: NAMESPACE,
			preset: "prosemirror",
			onError: (error) => errors.push(error),
		});
		return { bridge, presence, errors };
	}

	test("preserves preset null leaves on the first write", () => {
		const doc = new Y.Doc();
		const { bridge, presence } = makePresetHarness(doc);
		bridge.start();

		// Another tab of the same user may already own these leaves; the first
		// write must clear them instead of relying on a previous shape.
		bridge.awareness.setLocalStateField("cursor", {
			anchor,
			head: emptyNode,
		});
		expect(lastSet(presence)).toEqual({
			cursor: {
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
			},
			yjsClientId: doc.clientID,
		});

		bridge.destroy();
		doc.destroy();
	});

	test("nulls the leaves the previous cursor owned", () => {
		const doc = new Y.Doc();
		const { bridge, presence } = makePresetHarness(doc);
		bridge.start();

		bridge.awareness.setLocalStateField("cursor", { anchor, head: anchor });
		bridge.awareness.setLocalStateField("cursor", {
			anchor,
			head: emptyNode,
		});
		expect(lastSet(presence)).toEqual({
			cursor: {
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
			},
			yjsClientId: doc.clientID,
		});

		bridge.destroy();
		doc.destroy();
	});

	test("keeps other fields while dropping an unusable cursor", () => {
		expect(
			prosemirrorToPresence({
				cursor: { anchor: { assoc: 0 } },
				user: { name: "a" },
			}),
		).toEqual({ user: { name: "a" } });
		expect(prosemirrorToPresence({ cursor: { anchor: { assoc: 0 } } })).toBe(
			null,
		);
	});

	test("drops the cursor plugin's lastSelection bookkeeping field", async () => {
		const doc = new Y.Doc();
		const { bridge, presence } = makePresetHarness(doc);
		bridge.start();

		// y-tiptap publishes the local selection as one setLocalState call that
		// also carries `lastSelection` (per-root entries with timestamps). It is
		// plugin bookkeeping, not a presence field: forwarding it makes the
		// presence encoder reject the whole patch, cursor included, so no
		// caret ever leaves the client.
		bridge.awareness.setLocalState({
			user: { name: "Ada", color: "#c96a4b" },
			cursor: { anchor, head: anchor },
			lastSelection: {
				default: { anchor, head: anchor, time: 1, focused: true },
			},
		});
		expect(lastSet(presence)).toEqual({
			user: { name: "Ada", color: "#c96a4b" },
			cursor: { anchor, head: anchor },
			yjsClientId: doc.clientID,
		});

		const ends = ["anchor", "head"];
		const schema = new SchemaDictionary();
		await schema.processSchemaSync({
			version: "1.0.0",
			tables: ["users"],
			fields: [["id"]],
			fieldFlags: [[3]],
			presenceUserFields: [
				"yjsClientId",
				"user__name",
				"user__color",
				...ends.flatMap((end) => [
					`cursor__${end}__type__client`,
					`cursor__${end}__type__clock`,
					`cursor__${end}__tname`,
					`cursor__${end}__item__client`,
					`cursor__${end}__item__clock`,
					`cursor__${end}__assoc`,
				]),
			],
		});
		expect(() =>
			schema.encodePresenceUserValue(
				lastSet(presence) as Record<string, JsonValue>,
			),
		).not.toThrow();

		bridge.destroy();
		doc.destroy();
	});

	test("restores a remote cursor and strips null user leaves", () => {
		expect(
			prosemirrorFromPresence({
				cursor: {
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
				},
				user: { name: "a", email: null },
			}),
		).toEqual({
			cursor: {
				anchor: {
					type: { client: 4, clock: 9 },
					tname: "default",
					item: { client: 7, clock: 3 },
					assoc: 0,
				},
				head: { type: { client: 4, clock: 9 }, assoc: 0 },
			},
			user: { name: "a" },
		});
	});

	test("applies a remote presence cursor to awareness", async () => {
		const doc = new Y.Doc();
		const { bridge, presence } = makePresetHarness(doc);
		bridge.start();

		presence.emit([
			{
				userId: "u1",
				data: { yjsClientId: 99, cursor: { anchor, head: emptyNode } },
				joinedAt: 1,
			},
		]);
		expect(bridge.awareness.getStates().get(99)).toEqual({
			cursor: {
				anchor: {
					type: { client: 4, clock: 9 },
					tname: "default",
					item: { client: 7, clock: 3 },
					assoc: 0,
				},
				head: { type: { client: 4, clock: 9 }, assoc: 0 },
			},
		});

		bridge.destroy();
		await flush();
		doc.destroy();
	});

	test("caps the remote type name", () => {
		expect(pickRelativePosition({ tname: "x".repeat(128) })).toMatchObject({
			tname: "x".repeat(128),
		});
		expect(pickRelativePosition({ tname: "x".repeat(129) })).toBeNull();
	});

	test("rejects preset combined with custom transforms", () => {
		const doc = new Y.Doc();
		expect(
			() =>
				new PresenceAwarenessBridge({
					doc,
					client: {
						presence: new FakePresence() as unknown as Presence,
						presenceNamespace: NAMESPACE,
					},
					namespace: NAMESPACE,
					preset: "prosemirror",
					toPresence: (state) => state,
					onError: () => {},
				}),
		).toThrow(/cannot be combined/);
		doc.destroy();
	});

	test("rejects an unknown preset", () => {
		const doc = new Y.Doc();
		expect(
			() =>
				new PresenceAwarenessBridge({
					doc,
					client: {
						presence: new FakePresence() as unknown as Presence,
						presenceNamespace: NAMESPACE,
					},
					namespace: NAMESPACE,
					// A JS caller can pass anything.
					preset: "tiptap" as unknown as "prosemirror",
					onError: () => {},
				}),
		).toThrow(/Unknown awareness.preset/);
		doc.destroy();
	});
});
