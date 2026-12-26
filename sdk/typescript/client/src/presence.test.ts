import { describe, expect, jest, test } from "bun:test";
import { packDocId } from "./doc_id.js";
import { PresenceImpl } from "./presence.js";
import { SchemaDictionary } from "./schema_dictionary.js";
import type {
	ConnectionStatus,
	OkResponse,
	PresenceBroadcast,
	SharedStateBroadcast,
} from "./types.js";

function createMockConnection() {
	const dispatched: Record<string, unknown>[] = [];
	const schema = new SchemaDictionary();
	let presenceBroadcastHandler:
		| ((msg: PresenceBroadcast | SharedStateBroadcast) => void)
		| null = null;

	return {
		dispatch: (msg: Record<string, unknown>) => {
			const encoded = { ...msg };
			if (
				msg.type === "PresenceSet" &&
				msg.data &&
				typeof msg.data === "object"
			) {
				encoded.data = schema.encodePresenceUserValue(
					msg.data as Record<string, unknown>,
				);
			} else if (
				msg.type === "PresenceSetShared" &&
				msg.data &&
				typeof msg.data === "object"
			) {
				encoded.data = schema.encodePresenceSharedValue(
					msg.data as Record<string, unknown>,
				);
			}
			dispatched.push(encoded);
			return Promise.resolve({ type: "ok", id: 0 } as OkResponse);
		},
		onPresenceBroadcast: (
			handler: (msg: PresenceBroadcast | SharedStateBroadcast) => void,
		) => {
			presenceBroadcastHandler = handler;
		},
		on: () => {},
		schemaDictionary: schema,
		userId: null as string | null,
		status: "connected" as ConnectionStatus,
		dispatched,
		schema,
		fireBroadcast: (msg: PresenceBroadcast | SharedStateBroadcast) => {
			presenceBroadcastHandler?.(msg);
		},
	};
}

async function setupSchema(schema: SchemaDictionary) {
	await schema.processSchemaSync({
		version: "1.0.0",
		tables: ["users"],
		fields: [["id", "name"]],
		fieldFlags: [[3, 0]],
		presenceUserFields: ["cursor__x", "cursor__y", "status"],
		presenceSharedFields: ["slide", "playing"],
	});
}

describe("PresenceImpl", () => {
	test("set() dispatches PresenceSet with encoded data", async () => {
		const conn = createMockConnection();
		await setupSchema(conn.schema);
		const presence = new PresenceImpl(conn);

		presence.set({ status: "active" });

		expect(conn.dispatched.length).toBe(1);
		expect(conn.dispatched[0].type).toBe("PresenceSet");
		expect(conn.dispatched[0].data).toEqual([2, "active"]);
	});

	test("set() throttles to ~60fps", async () => {
		const conn = createMockConnection();
		await setupSchema(conn.schema);
		const presence = new PresenceImpl(conn);

		presence.set({ cursor: { x: 1, y: 2 } });
		presence.set({ cursor: { x: 3, y: 4 } });
		presence.set({ cursor: { x: 5, y: 6 } });

		expect(conn.dispatched.length).toBe(1);

		await new Promise((resolve) => setTimeout(resolve, 20));

		expect(conn.dispatched.length).toBe(2);
	});

	test("set() does not let a throttle timer overwrite newer data", async () => {
		const conn = createMockConnection();
		await setupSchema(conn.schema);
		const presence = new PresenceImpl(conn);

		jest.useFakeTimers();
		try {
			jest.advanceTimersByTime(16);
			presence.set({ cursor: { x: 1, y: 1 } });
			presence.set({ cursor: { x: 2, y: 2 } });
			jest.advanceTimersByTime(15);
			presence.set({ cursor: { x: 3, y: 3 } });
			jest.advanceTimersByTime(1);

			expect(conn.dispatched.length).toBe(2);
			const data = conn.dispatched.at(-1)?.data as unknown[];
			const xIndex = data.indexOf(1);
			expect(data[xIndex + 1]).toBe(3);
		} finally {
			jest.useRealTimers();
		}
	});

	test("set() coalescing preserves independent nested leaves", async () => {
		const conn = createMockConnection();
		await setupSchema(conn.schema);
		const presence = new PresenceImpl(conn);

		jest.useFakeTimers();
		try {
			presence.set({ status: "active" });
			presence.set({ cursor: { x: 1 } });
			presence.set({ cursor: { y: 2 } });
			jest.advanceTimersByTime(16);

			expect(conn.dispatched.map((message) => message.type)).toEqual([
				"PresenceSet",
				"PresenceSet",
			]);
			expect(conn.dispatched.at(-1)?.data).toEqual([0, 1, 1, 2]);
		} finally {
			jest.useRealTimers();
		}
	});

	test("set() coalescing keeps a queued clear's omitted leaves cleared", async () => {
		const conn = createMockConnection();
		await setupSchema(conn.schema);
		const presence = new PresenceImpl(conn);

		jest.useFakeTimers();
		try {
			jest.advanceTimersByTime(16);
			presence.set({ cursor: { x: 1, y: 2 } });
			presence.set({ cursor: null });
			presence.set({ cursor: { x: 3 } });
			jest.advanceTimersByTime(16);

			expect(conn.dispatched.at(-1)?.data).toEqual([0, 3, 1, null]);
		} finally {
			jest.useRealTimers();
		}
	});

	test("queued sets for different targets are not merged", async () => {
		const conn = createMockConnection();
		let targetNs = "room-a";
		Object.assign(conn, { getPresenceNamespace: () => targetNs });
		await setupSchema(conn.schema);
		const presence = new PresenceImpl(conn);
		presence.set({ status: "active" });
		const queuedA = presence.set({ cursor: { x: 1, y: 2 } });
		queuedA.catch(() => {});
		targetNs = "room-b";
		const queuedB = presence.set({ status: "away" });
		queuedB.catch(() => {});
		await new Promise((resolve) => setTimeout(resolve, 20));
		const sets = conn.dispatched.filter((msg) => msg.type === "PresenceSet");
		expect(sets).toHaveLength(2);
		expect(sets.at(-1)?.data).toEqual([2, "away"]);
	});

	test("setShared() dispatches PresenceSetShared with encoded data", async () => {
		const conn = createMockConnection();
		await setupSchema(conn.schema);
		const presence = new PresenceImpl(conn);

		presence.setShared({ slide: 5 });

		expect(conn.dispatched.length).toBe(1);
		expect(conn.dispatched[0].type).toBe("PresenceSetShared");
		expect(conn.dispatched[0].data).toEqual([0, 5]);
	});

	test("remove() awaits PresenceRemove", async () => {
		const conn = createMockConnection();
		const presence = new PresenceImpl(conn);

		await presence.remove();

		expect(conn.dispatched.length).toBe(1);
		expect(conn.dispatched[0].type).toBe("PresenceRemove");
	});

	test("remove() cancels a queued throttled PresenceSet", async () => {
		const conn = createMockConnection();
		await setupSchema(conn.schema);
		const presence = new PresenceImpl(conn);

		jest.useFakeTimers();
		try {
			jest.advanceTimersByTime(16);
			presence.set({ status: "active" });
			presence.set({ status: "away" });
			await presence.remove();
			jest.advanceTimersByTime(16);

			expect(conn.dispatched.map((message) => message.type)).toEqual([
				"PresenceSet",
				"PresenceRemove",
			]);
		} finally {
			jest.useRealTimers();
		}
	});

	test("subscribe() dispatches PresenceSubscribe and populates cache from snapshot", async () => {
		const conn = createMockConnection();
		await setupSchema(conn.schema);
		const presence = new PresenceImpl(conn);

		conn.dispatch = (msg: Record<string, unknown>) => {
			conn.dispatched.push(msg);
			if (msg.type === "PresenceSubscribe") {
				return Promise.resolve({
					type: "ok",
					id: 0,
					users: [
						{
							userId: packDocId("user_1"),
							data: conn.schema.decodePresenceUserValue([
								0,
								100,
								1,
								200,
								2,
								"active",
							]),
							joinedAt: 1234567890,
						},
					],
				} as OkResponse);
			}
			return Promise.resolve({ type: "ok", id: 0 } as OkResponse);
		};

		let receivedUsers: { userId: string; data: Record<string, unknown> }[] = [];
		presence.subscribe((users) => {
			receivedUsers = users;
		});

		await new Promise((resolve) => setTimeout(resolve, 10));

		expect(conn.dispatched[0].type).toBe("PresenceSubscribe");
		expect(receivedUsers.length).toBe(1);
		expect(receivedUsers[0].data).toEqual({
			cursor: { x: 100, y: 200 },
			status: "active",
		});
	});

	test("subscribe() returns a handle whose unsubscribe awaits PresenceUnsubscribe", async () => {
		const conn = createMockConnection();
		await setupSchema(conn.schema);
		const presence = new PresenceImpl(conn);

		conn.dispatch = (msg: Record<string, unknown>) => {
			conn.dispatched.push(msg);
			if (msg.type === "PresenceSubscribe") {
				return Promise.resolve({
					type: "ok",
					id: 0,
					users: [],
				} as OkResponse);
			}
			return Promise.resolve({ type: "ok", id: 0 } as OkResponse);
		};

		const unsubscribe = await presence.subscribe(() => {});
		await new Promise((resolve) => setTimeout(resolve, 10));

		await unsubscribe();

		expect(conn.dispatched.some((m) => m.type === "PresenceUnsubscribe")).toBe(
			true,
		);
	});

	test("get() returns cached user entry", async () => {
		const conn = createMockConnection();
		await setupSchema(conn.schema);
		const presence = new PresenceImpl(conn);

		conn.dispatch = (msg: Record<string, unknown>) => {
			if (msg.type === "PresenceSubscribe") {
				return Promise.resolve({
					type: "ok",
					id: 0,
					users: [
						{
							userId: packDocId("user_1"),
							data: conn.schema.decodePresenceUserValue([2, "active"]),
							joinedAt: 1234567890,
						},
					],
				} as OkResponse);
			}
			return Promise.resolve({ type: "ok", id: 0 } as OkResponse);
		};

		presence.subscribe(() => {});
		await new Promise((resolve) => setTimeout(resolve, 10));

		const userId = conn.schema.decodeUserId(packDocId("user_1"));
		const entry = presence.get(userId);
		expect(entry).toBeDefined();
		expect(entry?.data.status).toBe("active");
	});

	test("getAll() excludes self by default", async () => {
		const conn = createMockConnection();
		await setupSchema(conn.schema);
		const presence = new PresenceImpl(conn);
		conn.userId = conn.schema.decodeUserId(packDocId("user_1"));

		conn.dispatch = (msg: Record<string, unknown>) => {
			if (msg.type === "PresenceSubscribe") {
				return Promise.resolve({
					type: "ok",
					id: 0,
					users: [
						{
							userId: packDocId("user_1"),
							data: conn.schema.decodePresenceUserValue([2, "active"]),
							joinedAt: 1234567890,
						},
					],
				} as OkResponse);
			}
			return Promise.resolve({ type: "ok", id: 0 } as OkResponse);
		};

		presence.subscribe(() => {});
		await new Promise((resolve) => setTimeout(resolve, 10));

		const others = presence.getAll();
		expect(others.length).toBe(0);

		const everyone = presence.getAll({ includeSelf: true });
		expect(everyone.length).toBe(1);
	});

	test("PresenceBroadcast updates cache and fires callbacks", async () => {
		const conn = createMockConnection();
		await setupSchema(conn.schema);
		const presence = new PresenceImpl(conn);

		conn.dispatch = (msg: Record<string, unknown>) => {
			if (msg.type === "PresenceSubscribe") {
				return Promise.resolve({
					type: "ok",
					id: 0,
					users: [],
				} as OkResponse);
			}
			return Promise.resolve({ type: "ok", id: 0 } as OkResponse);
		};

		let callbackCount = 0;
		presence.subscribe(() => {
			callbackCount++;
		});
		await new Promise((resolve) => setTimeout(resolve, 10));

		conn.fireBroadcast({
			type: "PresenceBroadcast",
			users: [
				{
					userId: packDocId("user_2"),
					event: "join",
					data: conn.schema.decodePresenceUserValue([0, 50, 1, 75]),
					joinedAt: 9999,
				},
			],
		} as PresenceBroadcast);

		expect(callbackCount).toBe(2);
		const userId = conn.schema.decodeUserId(packDocId("user_2"));
		const entry = presence.get(userId);
		expect(entry?.data).toEqual({ cursor: { x: 50, y: 75 } });
	});

	test("a self-only broadcast still notifies subscribers", async () => {
		const conn = createMockConnection();
		await setupSchema(conn.schema);
		conn.userId = "user_1";
		const presence = new PresenceImpl(conn);

		conn.dispatch = (msg: Record<string, unknown>) => {
			if (msg.type === "PresenceSubscribe") {
				return Promise.resolve({
					type: "ok",
					id: 0,
					users: [],
				} as OkResponse);
			}
			return Promise.resolve({ type: "ok", id: 0 } as OkResponse);
		};

		let callbackCount = 0;
		presence.subscribe(() => {
			callbackCount++;
		});
		await new Promise((resolve) => setTimeout(resolve, 10));
		const before = callbackCount;

		conn.fireBroadcast({
			type: "PresenceBroadcast",
			users: [
				{
					userId: packDocId("user_1"),
					event: "update",
					data: conn.schema.decodePresenceUserValue([0, 50, 1, 75]),
					joinedAt: 0,
				},
			],
		} as PresenceBroadcast);

		expect(callbackCount).toBe(before + 1);
	});

	test("PresenceBroadcast merges nested partial updates", async () => {
		const conn = createMockConnection();
		await setupSchema(conn.schema);
		const presence = new PresenceImpl(conn);

		conn.dispatch = (msg: Record<string, unknown>) => {
			if (msg.type === "PresenceSubscribe") {
				return Promise.resolve({
					type: "ok",
					id: 0,
					users: [],
				} as OkResponse);
			}
			return Promise.resolve({ type: "ok", id: 0 } as OkResponse);
		};

		presence.subscribe(() => {});
		await new Promise((resolve) => setTimeout(resolve, 10));

		const userId = conn.schema.decodeUserId(packDocId("user_5"));
		const packedUserId = packDocId("user_5");
		conn.fireBroadcast({
			type: "PresenceBroadcast",
			users: [
				{
					userId: packedUserId,
					event: "join",
					data: conn.schema.decodePresenceUserValue([0, 10, 1, 0, 2, "active"]),
					joinedAt: 1,
				},
			],
		} as PresenceBroadcast);

		conn.fireBroadcast({
			type: "PresenceBroadcast",
			users: [
				{
					userId: packedUserId,
					event: "update",
					data: conn.schema.decodePresenceUserValue([1, 1]),
				},
			],
		} as PresenceBroadcast);

		expect(presence.get(userId)?.data).toEqual({
			cursor: { x: 10, y: 1 },
			status: "active",
		});
	});

	test("PresenceBroadcast removal preserves lookups and older snapshots", async () => {
		const conn = createMockConnection();
		await setupSchema(conn.schema);
		const presence = new PresenceImpl(conn);

		conn.dispatch = (msg: Record<string, unknown>) => {
			if (msg.type === "PresenceSubscribe") {
				return Promise.resolve({
					type: "ok",
					id: 0,
					users: [
						{
							userId: packDocId("user_3"),
							data: conn.schema.decodePresenceUserValue([2, "active"]),
							joinedAt: 1111,
						},
						{
							userId: packDocId("user_4"),
							data: conn.schema.decodePresenceUserValue([2, "active"]),
							joinedAt: 2222,
						},
					],
				} as OkResponse);
			}
			return Promise.resolve({ type: "ok", id: 0 } as OkResponse);
		};

		const snapshots: Array<ReturnType<typeof presence.getAll>> = [];
		presence.subscribe((users) => snapshots.push(users));
		await new Promise((resolve) => setTimeout(resolve, 10));
		const initialSnapshot = snapshots[0];

		conn.fireBroadcast({
			type: "PresenceBroadcast",
			users: [
				{
					userId: packDocId("user_3"),
					event: "leave",
				},
			],
		} as PresenceBroadcast);

		const removedId = conn.schema.decodeUserId(packDocId("user_3"));
		const retainedId = conn.schema.decodeUserId(packDocId("user_4"));
		expect(presence.get(removedId)).toBeUndefined();
		expect(presence.get(retainedId)?.data.status).toBe("active");
		expect(presence.getAll().map((entry) => entry.userId)).toEqual([
			retainedId,
		]);
		expect(snapshots[1]).not.toBe(initialSnapshot);
		expect(initialSnapshot.map((entry) => entry.userId)).toEqual([
			removedId,
			retainedId,
		]);

		conn.fireBroadcast({
			type: "PresenceBroadcast",
			users: [
				{
					userId: packDocId("user_4"),
					event: "update",
					data: conn.schema.decodePresenceUserValue([2, "idle"]),
				},
			],
		} as PresenceBroadcast);

		expect(presence.get(retainedId)?.data.status).toBe("idle");
		expect(initialSnapshot[1].data.status).toBe("active");
	});

	test("a throwing presence callback does not block later callbacks", async () => {
		const conn = createMockConnection();
		await setupSchema(conn.schema);
		const presence = new PresenceImpl(conn);
		const landed: string[] = [];
		await presence.subscribe(() => {
			throw new Error("boom");
		});
		await presence.subscribe((users) => {
			landed.push(...users.map((user) => user.userId));
		});

		conn.fireBroadcast({
			type: "PresenceBroadcast",
			users: [
				{
					userId: packDocId("user_9"),
					event: "update",
					data: conn.schema.decodePresenceUserValue([2, "active"]),
				},
			],
		} as PresenceBroadcast);
		await new Promise((resolve) => setTimeout(resolve, 10));
		landed.length = 0;

		conn.fireBroadcast({
			type: "PresenceBroadcast",
			users: [
				{
					userId: packDocId("user_10"),
					event: "update",
					data: conn.schema.decodePresenceUserValue([2, "active"]),
				},
			],
		} as PresenceBroadcast);

		expect(landed).toContain("user_10");
	});

	test("PresenceBroadcast update for unknown user inserts entry with fallback joinedAt 0", async () => {
		const conn = createMockConnection();
		await setupSchema(conn.schema);
		const presence = new PresenceImpl(conn);

		conn.dispatch = (msg: Record<string, unknown>) => {
			if (msg.type === "PresenceSubscribe") {
				return Promise.resolve({
					type: "ok",
					id: 0,
					users: [],
				} as OkResponse);
			}
			return Promise.resolve({ type: "ok", id: 0 } as OkResponse);
		};

		presence.subscribe(() => {});
		await new Promise((resolve) => setTimeout(resolve, 10));

		conn.fireBroadcast({
			type: "PresenceBroadcast",
			users: [
				{
					userId: packDocId("user_5"),
					event: "update",
					data: conn.schema.decodePresenceUserValue([2, "online"]),
				},
			],
		} as PresenceBroadcast);

		const unknownId = conn.schema.decodeUserId(packDocId("user_5"));
		const entry = presence.get(unknownId);
		expect(entry).toBeDefined();
		expect(entry?.joinedAt).toBe(0);
		expect(entry?.data.status).toBe("online");
	});

	test("subscribeShared() dispatches PresenceSubscribeShared and populates cache", async () => {
		const conn = createMockConnection();
		await setupSchema(conn.schema);
		const presence = new PresenceImpl(conn);

		conn.dispatch = (msg: Record<string, unknown>) => {
			conn.dispatched.push(msg);
			if (msg.type === "PresenceSubscribeShared") {
				return Promise.resolve({
					type: "ok",
					id: 0,
					shared: conn.schema.decodePresenceSharedValue([0, 5, 1, true]),
				} as OkResponse);
			}
			return Promise.resolve({ type: "ok", id: 0 } as OkResponse);
		};

		let receivedShared: Record<string, unknown> | null = null;
		presence.subscribeShared((shared) => {
			receivedShared = shared;
		});

		await new Promise((resolve) => setTimeout(resolve, 10));

		expect(conn.dispatched[0].type).toBe("PresenceSubscribeShared");
		expect(receivedShared).toEqual({ slide: 5, playing: true });
	});

	test("getShared() returns cached shared state", async () => {
		const conn = createMockConnection();
		await setupSchema(conn.schema);
		const presence = new PresenceImpl(conn);

		conn.dispatch = (msg: Record<string, unknown>) => {
			if (msg.type === "PresenceSubscribeShared") {
				return Promise.resolve({
					type: "ok",
					id: 0,
					shared: conn.schema.decodePresenceSharedValue([0, 10]),
				} as OkResponse);
			}
			return Promise.resolve({ type: "ok", id: 0 } as OkResponse);
		};

		presence.subscribeShared(() => {});
		await new Promise((resolve) => setTimeout(resolve, 10));

		expect(presence.getShared()).toEqual({ slide: 10 });
	});

	test("SharedStateBroadcast merges into cache", async () => {
		const conn = createMockConnection();
		await setupSchema(conn.schema);
		const presence = new PresenceImpl(conn);

		conn.dispatch = (msg: Record<string, unknown>) => {
			if (msg.type === "PresenceSubscribeShared") {
				return Promise.resolve({
					type: "ok",
					id: 0,
					shared: conn.schema.decodePresenceSharedValue([0, 1]),
				} as OkResponse);
			}
			return Promise.resolve({ type: "ok", id: 0 } as OkResponse);
		};

		let receivedShared: Record<string, unknown> | null = null;
		presence.subscribeShared((shared) => {
			receivedShared = shared;
		});
		await new Promise((resolve) => setTimeout(resolve, 10));

		conn.fireBroadcast({
			type: "SharedStateBroadcast",
			data: [conn.schema.decodePresenceSharedValue([1, false])],
		} as SharedStateBroadcast);

		expect(receivedShared).toEqual({ slide: 1, playing: false });
	});

	test("invalidate() clears caches and subscriptions but preserves callbacks", async () => {
		const conn = createMockConnection();
		await setupSchema(conn.schema);
		const presence = new PresenceImpl(conn);

		let callbackFired = false;

		conn.dispatch = (msg: Record<string, unknown>) => {
			if (msg.type === "PresenceSubscribe") {
				return Promise.resolve({
					type: "ok",
					id: 0,
					users: [
						{
							userId: packDocId("user_1"),
							data: conn.schema.decodePresenceUserValue([2, "active"]),
							joinedAt: 1234,
						},
					],
				} as OkResponse);
			}
			return Promise.resolve({ type: "ok", id: 0 } as OkResponse);
		};

		presence.subscribe(() => {
			callbackFired = true;
		});
		await new Promise((resolve) => setTimeout(resolve, 10));

		expect(presence.getAll().length).toBe(1);

		presence.invalidate();

		// Caches cleared but callbacks survive
		expect(presence.getAll().length).toBe(0);
		expect(presence.getShared()).toBeNull();

		// replaySubscriptions should work because callbacks are preserved
		callbackFired = false;
		presence.replaySubscriptions();
		await new Promise((resolve) => setTimeout(resolve, 10));
		expect(callbackFired).toBe(true);
	});

	test("replaySubscriptions skips an already-established subscription", async () => {
		const conn = createMockConnection();
		await setupSchema(conn.schema);
		const presence = new PresenceImpl(conn);
		let subscribeCount = 0;

		conn.dispatch = (msg: Record<string, unknown>) => {
			if (msg.type === "PresenceSubscribe") {
				subscribeCount++;
				return Promise.resolve({
					type: "ok",
					id: 0,
					users: [],
				} as OkResponse);
			}
			return Promise.resolve({ type: "ok", id: 0 } as OkResponse);
		};

		presence.subscribe(() => {});
		await new Promise((resolve) => setTimeout(resolve, 10));

		// A retry on the same connection must not create a second server
		// subscription for a scope that is already live.
		await presence.replaySubscriptions();
		expect(subscribeCount).toBe(1);
	});

	test("stale subscribe promise does not overwrite cache after invalidate()", async () => {
		const conn = createMockConnection();
		await setupSchema(conn.schema);
		const presence = new PresenceImpl(conn);

		let resolveStale: (value: OkResponse) => void = () => {};
		const stalePromise = new Promise<OkResponse>((resolve) => {
			resolveStale = resolve;
		});

		let isFirstSubscribe = true;
		conn.dispatch = (msg: Record<string, unknown>) => {
			if (msg.type === "PresenceSubscribe") {
				if (isFirstSubscribe) {
					isFirstSubscribe = false;
					return stalePromise;
				}
				// Second subscribe = new namespace data
				return Promise.resolve({
					type: "ok",
					id: 0,
					users: [
						{
							userId: packDocId("user_2"),
							data: conn.schema.decodePresenceUserValue([2, "new_status"]),
							joinedAt: 5678,
						},
					],
				} as OkResponse);
			}
			return Promise.resolve({ type: "ok", id: 0 } as OkResponse);
		};

		presence.subscribe(() => {});
		expect(presence.getAll().length).toBe(0);

		// Simulate namespace switch: invalidate then re-subscribe
		presence.invalidate();
		presence.replaySubscriptions();
		await new Promise((resolve) => setTimeout(resolve, 10));

		// Cache has new data
		expect(presence.getAll().length).toBe(1);

		// Now resolve the stale promise from the old subscription
		resolveStale({
			type: "ok",
			id: 0,
			users: [
				{
					userId: packDocId("user_1"),
					data: conn.schema.decodePresenceUserValue([2, "stale_status"]),
					joinedAt: 1234,
				},
			],
		} as OkResponse);
		await new Promise((resolve) => setTimeout(resolve, 10));

		// Cache should NOT have stale data: still has the new namespace data
		expect(presence.getAll().length).toBe(1);
		const newUserId = conn.schema.decodeUserId(packDocId("user_2"));
		expect(presence.get(newUserId)).toBeDefined();
		const staleUserId = conn.schema.decodeUserId(packDocId("user_1"));
		expect(presence.get(staleUserId)).toBeUndefined();
	});

	test("a listener joining during stale unsubscribe gets a new subscription", async () => {
		const conn = createMockConnection();
		await setupSchema(conn.schema);
		const presence = new PresenceImpl(conn);
		let subscribeCalls = 0;
		let unsubscribeCalls = 0;
		let resolveReplay: (value: OkResponse) => void = () => {};
		const replayPromise = new Promise<OkResponse>((resolve) => {
			resolveReplay = resolve;
		});
		let resolveUnsubscribe: (value: OkResponse) => void = () => {};
		const unsubscribePromise = new Promise<OkResponse>((resolve) => {
			resolveUnsubscribe = resolve;
		});
		conn.dispatch = (msg: Record<string, unknown>) => {
			if (msg.type === "PresenceSubscribe") {
				subscribeCalls++;
				if (subscribeCalls === 1) {
					return Promise.resolve({
						type: "ok",
						id: 0,
						users: [],
					} as OkResponse);
				}
				if (subscribeCalls === 2) return replayPromise;
				return Promise.resolve({
					type: "ok",
					id: 0,
					users: [],
				} as OkResponse);
			}
			if (msg.type === "PresenceUnsubscribe") {
				unsubscribeCalls++;
				return unsubscribePromise;
			}
			return Promise.resolve({ type: "ok", id: 0 } as OkResponse);
		};

		const unsubscribe = await presence.subscribe(() => {});
		presence.invalidate();
		const replaying = presence.replaySubscriptions();
		const closing = unsubscribe();
		closing.catch(() => {});
		resolveReplay({
			type: "ok",
			id: 0,
			users: [],
		} as OkResponse);
		await new Promise((resolve) => setTimeout(resolve, 10));
		expect(unsubscribeCalls).toBe(1);

		const next = presence.subscribe(() => {});
		next.catch(() => {});
		expect(subscribeCalls).toBe(2);
		resolveUnsubscribe({ type: "ok", id: 0 } as OkResponse);
		await replaying;
		await next;

		expect(subscribeCalls).toBe(3);
	});
	test("a shared listener joining during stale unsubscribe gets a new subscription", async () => {
		const conn = createMockConnection();
		await setupSchema(conn.schema);
		const presence = new PresenceImpl(conn);
		let subscribeCalls = 0;
		let unsubscribeCalls = 0;
		let resolveReplay: (value: OkResponse) => void = () => {};
		const replayPromise = new Promise<OkResponse>((resolve) => {
			resolveReplay = resolve;
		});
		let resolveUnsubscribe: (value: OkResponse) => void = () => {};
		const unsubscribePromise = new Promise<OkResponse>((resolve) => {
			resolveUnsubscribe = resolve;
		});
		conn.dispatch = (msg: Record<string, unknown>) => {
			if (msg.type === "PresenceSubscribeShared") {
				subscribeCalls++;
				if (subscribeCalls === 1) {
					return Promise.resolve({
						type: "ok",
						id: 0,
					} as OkResponse);
				}
				if (subscribeCalls === 2) return replayPromise;
				return Promise.resolve({
					type: "ok",
					id: 0,
				} as OkResponse);
			}
			if (msg.type === "PresenceUnsubscribeShared") {
				unsubscribeCalls++;
				return unsubscribePromise;
			}
			return Promise.resolve({ type: "ok", id: 0 } as OkResponse);
		};

		const unsubscribe = await presence.subscribeShared(() => {});
		presence.invalidate();
		const replaying = presence.replaySubscriptions();
		const closing = unsubscribe();
		closing.catch(() => {});
		resolveReplay({ type: "ok", id: 0 } as OkResponse);
		await new Promise((resolve) => setTimeout(resolve, 10));
		expect(unsubscribeCalls).toBe(1);

		const next = presence.subscribeShared(() => {});
		next.catch(() => {});
		expect(subscribeCalls).toBe(2);
		resolveUnsubscribe({ type: "ok", id: 0 } as OkResponse);
		await replaying;
		await next;

		expect(subscribeCalls).toBe(3);
	});
	test("a listener joining during failed cleanup still subscribes", async () => {
		const conn = createMockConnection();
		await setupSchema(conn.schema);
		const presence = new PresenceImpl(conn);
		let subscribeCalls = 0;
		let unsubscribeCalls = 0;
		let resolveReplay: (value: OkResponse) => void = () => {};
		const replayPromise = new Promise<OkResponse>((resolve) => {
			resolveReplay = resolve;
		});
		let rejectUnsubscribe: (reason?: unknown) => void = () => {};
		const unsubscribePromise = new Promise<OkResponse>((_, reject) => {
			rejectUnsubscribe = reject;
		});
		conn.dispatch = (msg: Record<string, unknown>) => {
			if (msg.type === "PresenceSubscribe") {
				subscribeCalls++;
				if (subscribeCalls === 1) {
					return Promise.resolve({
						type: "ok",
						id: 0,
						users: [],
					} as OkResponse);
				}
				if (subscribeCalls === 2) return replayPromise;
				return Promise.resolve({
					type: "ok",
					id: 0,
					users: [],
				} as OkResponse);
			}
			if (msg.type === "PresenceUnsubscribe") {
				unsubscribeCalls++;
				return unsubscribePromise;
			}
			return Promise.resolve({ type: "ok", id: 0 } as OkResponse);
		};

		const unsubscribe = await presence.subscribe(() => {});
		presence.invalidate();
		const replaying = presence.replaySubscriptions();
		const replayOutcome = replaying.then(
			() => null,
			(err: unknown) => err,
		);
		const closing = unsubscribe();
		const closingOutcome = closing.then(
			() => null,
			(err: unknown) => err,
		);
		resolveReplay({
			type: "ok",
			id: 0,
			users: [],
		} as OkResponse);
		await new Promise((resolve) => setTimeout(resolve, 10));
		expect(unsubscribeCalls).toBe(1);

		const next = presence.subscribe(() => {});
		const nextOutcome = next.then(
			() => null,
			(err: unknown) => err,
		);
		expect(subscribeCalls).toBe(2);
		rejectUnsubscribe(new Error("unsubscribe failed"));

		expect(await replayOutcome).toBeInstanceOf(Error);
		expect(await closingOutcome).toBeInstanceOf(Error);
		expect(await nextOutcome).toBeNull();
		expect(subscribeCalls).toBe(3);
	});
	test("a shared listener joining during failed cleanup still subscribes", async () => {
		const conn = createMockConnection();
		await setupSchema(conn.schema);
		const presence = new PresenceImpl(conn);
		let subscribeCalls = 0;
		let unsubscribeCalls = 0;
		let resolveReplay: (value: OkResponse) => void = () => {};
		const replayPromise = new Promise<OkResponse>((resolve) => {
			resolveReplay = resolve;
		});
		let rejectUnsubscribe: (reason?: unknown) => void = () => {};
		const unsubscribePromise = new Promise<OkResponse>((_, reject) => {
			rejectUnsubscribe = reject;
		});
		conn.dispatch = (msg: Record<string, unknown>) => {
			if (msg.type === "PresenceSubscribeShared") {
				subscribeCalls++;
				if (subscribeCalls === 1) {
					return Promise.resolve({
						type: "ok",
						id: 0,
					} as OkResponse);
				}
				if (subscribeCalls === 2) return replayPromise;
				return Promise.resolve({
					type: "ok",
					id: 0,
				} as OkResponse);
			}
			if (msg.type === "PresenceUnsubscribeShared") {
				unsubscribeCalls++;
				return unsubscribePromise;
			}
			return Promise.resolve({ type: "ok", id: 0 } as OkResponse);
		};

		const unsubscribe = await presence.subscribeShared(() => {});
		presence.invalidate();
		const replaying = presence.replaySubscriptions();
		const replayOutcome = replaying.then(
			() => null,
			(err: unknown) => err,
		);
		const closing = unsubscribe();
		const closingOutcome = closing.then(
			() => null,
			(err: unknown) => err,
		);
		resolveReplay({ type: "ok", id: 0 } as OkResponse);
		await new Promise((resolve) => setTimeout(resolve, 10));
		expect(unsubscribeCalls).toBe(1);

		const next = presence.subscribeShared(() => {});
		const nextOutcome = next.then(
			() => null,
			(err: unknown) => err,
		);
		expect(subscribeCalls).toBe(2);
		rejectUnsubscribe(new Error("unsubscribe failed"));

		expect(await replayOutcome).toBeInstanceOf(Error);
		expect(await closingOutcome).toBeInstanceOf(Error);
		expect(await nextOutcome).toBeNull();
		expect(subscribeCalls).toBe(3);
	});
	test("a stale subscription completion does not unsubscribe a replacement", async () => {
		const conn = createMockConnection();
		await setupSchema(conn.schema);
		const presence = new PresenceImpl(conn);
		let resolveStale: (value: OkResponse) => void = () => {};
		const stalePromise = new Promise<OkResponse>((resolve) => {
			resolveStale = resolve;
		});
		let subscribeCall = 0;
		let unsubscribes = 0;
		conn.dispatch = (msg: Record<string, unknown>) => {
			if (msg.type === "PresenceSubscribe") {
				subscribeCall++;
				if (subscribeCall === 1) return stalePromise;
				return Promise.resolve({
					type: "ok",
					id: 0,
					users: [],
				} as OkResponse);
			}
			if (msg.type === "PresenceUnsubscribe") {
				unsubscribes++;
			}
			return Promise.resolve({ type: "ok", id: 0 } as OkResponse);
		};

		presence.subscribe(() => {});
		presence.invalidate();
		presence.replaySubscriptions();
		await new Promise((resolve) => setTimeout(resolve, 10));

		resolveStale({
			type: "ok",
			id: 0,
			users: [],
		} as OkResponse);
		await new Promise((resolve) => setTimeout(resolve, 10));
		expect(unsubscribes).toBe(0);
	});
	test("a stale shared subscription completion does not unsubscribe a replacement", async () => {
		const conn = createMockConnection();
		await setupSchema(conn.schema);
		const presence = new PresenceImpl(conn);
		let resolveStale: (value: OkResponse) => void = () => {};
		const stalePromise = new Promise<OkResponse>((resolve) => {
			resolveStale = resolve;
		});
		let subscribeCall = 0;
		let unsubscribes = 0;
		conn.dispatch = (msg: Record<string, unknown>) => {
			if (msg.type === "PresenceSubscribeShared") {
				subscribeCall++;
				if (subscribeCall === 1) return stalePromise;
				return Promise.resolve({
					type: "ok",
					id: 0,
				} as OkResponse);
			}
			if (msg.type === "PresenceUnsubscribeShared") {
				unsubscribes++;
			}
			return Promise.resolve({ type: "ok", id: 0 } as OkResponse);
		};

		presence.subscribeShared(() => {});
		presence.invalidate();
		presence.replaySubscriptions();
		await new Promise((resolve) => setTimeout(resolve, 10));

		resolveStale({
			type: "ok",
			id: 0,
		} as OkResponse);
		await new Promise((resolve) => setTimeout(resolve, 10));
		expect(unsubscribes).toBe(0);
	});
	test("invalidate() resets lastSetTime so first set() after reconnect is not throttled", async () => {
		const conn = createMockConnection();
		await setupSchema(conn.schema);
		const presence = new PresenceImpl(conn);

		presence.set({ status: "active" });
		expect(conn.dispatched.length).toBe(1);

		// Without resetting lastSetTime, the second set would compute
		// elapsed < THROTTLE_INTERVAL_MS and be throttled/delayed.
		presence.invalidate();
		presence.set({ status: "away" });

		// With the fix, second set dispatches immediately.
		expect(conn.dispatched.length).toBe(2);
	});

	test("replaySubscriptions unsubscribes user if client unsubscribed before promise resolves", async () => {
		const conn = createMockConnection();
		await setupSchema(conn.schema);
		const presence = new PresenceImpl(conn);

		let resolveReplay: (value: OkResponse) => void = () => {};
		const replayPromise = new Promise<OkResponse>((resolve) => {
			resolveReplay = resolve;
		});

		let subscribeCall = 0;
		const handleSubscribe = (msg: Record<string, unknown>) => {
			if (msg.type !== "PresenceSubscribe") return null;
			subscribeCall++;
			if (subscribeCall === 1) {
				return Promise.resolve({
					type: "ok",
					id: 0,
					users: [],
				} as OkResponse);
			}
			if (subscribeCall === 2) return replayPromise;
			return null;
		};
		conn.dispatch = (msg: Record<string, unknown>) => {
			conn.dispatched.push(msg);
			return (
				handleSubscribe(msg) ??
				Promise.resolve({ type: "ok", id: 0 } as OkResponse)
			);
		};

		const unsubscribe = await presence.subscribe(() => {});
		await new Promise((resolve) => setTimeout(resolve, 10));

		expect(
			conn.dispatched.filter((m) => m.type === "PresenceSubscribe").length,
		).toBe(1);

		conn.dispatched.length = 0;

		presence.invalidate();
		presence.replaySubscriptions();

		const closing = unsubscribe();

		resolveReplay({
			type: "ok",
			id: 0,
			users: [],
		} as OkResponse);
		await new Promise((resolve) => setTimeout(resolve, 10));
		await closing;

		const unsubMsgs = conn.dispatched.filter(
			(m) => m.type === "PresenceUnsubscribe",
		);
		expect(unsubMsgs.length).toBe(1);
		expect(unsubMsgs[0]).toEqual({ type: "PresenceUnsubscribe" });
	});

	test("replaySubscriptions unsubscribes shared if client unsubscribed before promise resolves", async () => {
		const conn = createMockConnection();
		await setupSchema(conn.schema);
		const presence = new PresenceImpl(conn);

		let resolveReplay: (value: OkResponse) => void = () => {};
		const replayPromise = new Promise<OkResponse>((resolve) => {
			resolveReplay = resolve;
		});

		let subscribeCall = 0;
		const handleSubscribeShared = (msg: Record<string, unknown>) => {
			if (msg.type !== "PresenceSubscribeShared") return null;
			subscribeCall++;
			if (subscribeCall === 1) {
				return Promise.resolve({
					type: "ok",
					id: 0,
				} as OkResponse);
			}
			if (subscribeCall === 2) return replayPromise;
			return null;
		};
		conn.dispatch = (msg: Record<string, unknown>) => {
			conn.dispatched.push(msg);
			return (
				handleSubscribeShared(msg) ??
				Promise.resolve({ type: "ok", id: 0 } as OkResponse)
			);
		};

		const unsubscribe = await presence.subscribeShared(() => {});
		await new Promise((resolve) => setTimeout(resolve, 10));

		expect(
			conn.dispatched.filter((m) => m.type === "PresenceSubscribeShared")
				.length,
		).toBe(1);

		conn.dispatched.length = 0;

		presence.invalidate();
		presence.replaySubscriptions();

		const closing = unsubscribe();

		resolveReplay({
			type: "ok",
			id: 0,
		} as OkResponse);
		await new Promise((resolve) => setTimeout(resolve, 10));
		await closing;

		const unsubMsgs = conn.dispatched.filter(
			(m) => m.type === "PresenceUnsubscribeShared",
		);
		expect(unsubMsgs.length).toBe(1);
		expect(unsubMsgs[0]).toEqual({ type: "PresenceUnsubscribeShared" });
	});

	test("subscribe() fires for every change and excludes self from the payload", async () => {
		const conn = createMockConnection();
		await setupSchema(conn.schema);
		const presence = new PresenceImpl(conn);
		const selfId = conn.schema.decodeUserId(packDocId("user_self"));
		conn.userId = selfId;

		conn.dispatch = (msg: Record<string, unknown>) => {
			if (msg.type === "PresenceSubscribe") {
				return Promise.resolve({
					type: "ok",
					id: 0,
					users: [
						{
							userId: packDocId("user_self"),
							data: conn.schema.decodePresenceUserValue([2, "active"]),
							joinedAt: 1000,
						},
						{
							userId: packDocId("user_other"),
							data: conn.schema.decodePresenceUserValue([2, "active"]),
							joinedAt: 2000,
						},
					],
				} as OkResponse);
			}
			return Promise.resolve({ type: "ok", id: 0 } as OkResponse);
		};

		const snapshots: Array<ReturnType<typeof presence.getAll>> = [];
		presence.subscribe((users) => {
			snapshots.push(users);
		});
		await new Promise((resolve) => setTimeout(resolve, 10));

		expect(snapshots.length).toBe(1);
		expect(snapshots[0].map((u) => u.userId)).toEqual([
			conn.schema.decodeUserId(packDocId("user_other")),
		]);

		// Self-only broadcast updates the cache and notifies, without adding self
		conn.fireBroadcast({
			type: "PresenceBroadcast",
			users: [
				{
					userId: packDocId("user_self"),
					event: "update",
					data: conn.schema.decodePresenceUserValue([2, "idle"]),
				},
			],
		} as PresenceBroadcast);
		expect(snapshots.length).toBe(2);
		expect(presence.get(selfId)?.data.status).toBe("idle");

		// Mixed batch fires once with only the other user's entry
		conn.fireBroadcast({
			type: "PresenceBroadcast",
			users: [
				{
					userId: packDocId("user_self"),
					event: "update",
					data: conn.schema.decodePresenceUserValue([2, "away"]),
				},
				{
					userId: packDocId("user_other"),
					event: "update",
					data: conn.schema.decodePresenceUserValue([2, "idle"]),
				},
			],
		} as PresenceBroadcast);
		expect(snapshots.length).toBe(3);
		expect(snapshots[2].map((u) => u.userId)).toEqual([
			conn.schema.decodeUserId(packDocId("user_other")),
		]);
		expect(snapshots[2][0].data.status).toBe("idle");
	});

	test("two subscribe listeners share one server subscription and lifecycle", async () => {
		const conn = createMockConnection();
		await setupSchema(conn.schema);
		const presence = new PresenceImpl(conn);

		conn.dispatch = (msg: Record<string, unknown>) => {
			conn.dispatched.push(msg);
			if (msg.type === "PresenceSubscribe") {
				return Promise.resolve({
					type: "ok",
					id: 0,
					users: [
						{
							userId: packDocId("user_1"),
							data: conn.schema.decodePresenceUserValue([2, "active"]),
							joinedAt: 1000,
						},
					],
				} as OkResponse);
			}
			return Promise.resolve({ type: "ok", id: 0 } as OkResponse);
		};

		const unsubFirst = await presence.subscribe(() => {});
		const unsubSecond = await presence.subscribe(() => {});
		await new Promise((resolve) => setTimeout(resolve, 10));

		expect(
			conn.dispatched.filter((m) => m.type === "PresenceSubscribe").length,
		).toBe(1);

		// Remove first listener: second keeps server subscription alive
		await unsubFirst();
		expect(
			conn.dispatched.filter((m) => m.type === "PresenceUnsubscribe").length,
		).toBe(0);
		expect(presence.getAll().length).toBe(1);

		// Remove second listener: now no subscribers remain, so unsubscribe and clear cache
		await unsubSecond();
		expect(
			conn.dispatched.filter((m) => m.type === "PresenceUnsubscribe").length,
		).toBe(1);
		expect(presence.getAll().length).toBe(0);
	});
});

describe("PresenceImpl layers", () => {
	/** Records the patches layers write; `respond` decides each write's outcome. */
	function setup(status: ConnectionStatus = "connected") {
		const conn = createMockConnection();
		conn.status = status;
		const presence = new PresenceImpl(conn);
		const writes: Record<string, unknown>[] = [];
		let respond: () => Promise<void> = () => Promise.resolve();
		presence.set = (data: Record<string, unknown>) => {
			writes.push(data);
			return respond();
		};
		return {
			conn,
			presence,
			writes,
			onWrite: (next: () => Promise<void>) => {
				respond = next;
			},
		};
	}

	function deferred() {
		let release!: () => void;
		const promise = new Promise<void>((resolve) => {
			release = resolve;
		});
		return { promise, release };
	}

	const tick = () => new Promise<void>((resolve) => setTimeout(resolve, 0));

	test("later layers win per key; set() keeps precedence; dispose() reverts", async () => {
		const { presence, writes } = setup();
		const a = presence.layer({ mode: "a", cursor: { x: 1 } });
		const b = presence.layer({ mode: "b" });
		await tick();
		expect(writes).toEqual([{ mode: "b", cursor: { x: 1 } }]);

		a.set({ mode: "a2", cursor: { x: 1 } });
		await tick();
		expect(writes).toHaveLength(1);

		b.dispose();
		await tick();
		expect(writes.at(-1)).toEqual({ mode: "a2" });
	});

	test("removed keys clear as leaf nulls, and undefined means absent", async () => {
		const { presence, writes } = setup();
		const layer = presence.layer({ cursor: { x: 1, y: 2 }, label: "a" });
		await tick();

		layer.set({ cursor: { x: 1, y: undefined }, label: "a" });
		await tick();
		expect(writes.at(-1)).toEqual({ cursor: { y: null } });

		layer.dispose();
		layer.set({ label: "ignored after dispose" });
		await tick();
		expect(writes.at(-1)).toEqual({ cursor: { x: null }, label: null });
		expect(writes).toHaveLength(3);
	});

	test("a change during a pending write is sent after it settles", async () => {
		const { presence, writes, onWrite } = setup();
		const gate = deferred();
		onWrite(() => gate.promise);
		const layer = presence.layer({ mode: "a" });
		await tick();

		layer.set({ mode: "b" });
		await tick();
		expect(writes).toEqual([{ mode: "a" }]);

		onWrite(() => Promise.resolve());
		gate.release();
		await tick();
		expect(writes).toEqual([{ mode: "a" }, { mode: "b" }]);
	});

	test("a reapply requested during a pending write survives it", async () => {
		const { presence, writes, onWrite } = setup();
		const gate = deferred();
		onWrite(() => gate.promise);
		presence.layer({ mode: "edit" });
		await tick();

		presence.reapplyLayers();
		expect(writes).toHaveLength(1);

		onWrite(() => Promise.resolve());
		gate.release();
		await tick();
		expect(writes).toEqual([{ mode: "edit" }, { mode: "edit" }]);
	});

	test("a failed write stays pending for the next flush", async () => {
		const { presence, writes, onWrite } = setup();
		const layer = presence.layer({ mode: "edit" });
		await tick();

		// A rejected clear never advances the baseline.
		onWrite(() => Promise.reject(new Error("denied")));
		layer.set(undefined);
		await tick();
		expect(writes.at(-1)).toEqual({ mode: null });

		onWrite(() => Promise.resolve());
		layer.set({ status: "idle" });
		await tick();
		expect(writes.at(-1)).toEqual({ mode: null, status: "idle" });

		// A failed forced resend is forced again by the next flush.
		onWrite(() => Promise.reject(new Error("denied")));
		presence.reapplyLayers();
		await tick();
		onWrite(() => Promise.resolve());
		presence.layer();
		await tick();
		expect(writes.at(-1)).toEqual({ status: "idle" });
	});

	test("nothing is sent before connect; reapplyLayers() sends it", async () => {
		const { conn, presence, writes } = setup("connecting");
		presence.layer({ mode: "edit" });
		await tick();
		expect(writes).toEqual([]);

		conn.status = "connected";
		presence.reapplyLayers();
		expect(writes).toEqual([{ mode: "edit" }]);
	});

	test("the last dispose while disconnected is reconciled by the next layer", async () => {
		const { conn, presence, writes } = setup();
		const first = presence.layer({ mode: "edit", label: "a" });
		await tick();

		conn.status = "disconnected";
		first.dispose();
		await tick();
		conn.status = "connected";
		presence.reapplyLayers();
		expect(writes).toHaveLength(1);

		// Server presence is per connection: resend unchanged keys and clear the
		// ones removed while offline.
		presence.layer({ mode: "edit", status: "idle" });
		await tick();
		expect(writes.at(-1)).toEqual({
			mode: "edit",
			status: "idle",
			label: null,
		});
	});

	test("an array mutated in place is sent again", async () => {
		const { presence, writes } = setup();
		const tags = ["a"];
		const layer = presence.layer({ tags });
		await tick();

		tags.push("b");
		layer.set({ tags });
		await tick();
		expect(writes).toEqual([{ tags: ["a"] }, { tags: ["a", "b"] }]);
	});

	test("after remove(), the next layer write resends every declared key", async () => {
		const { presence, writes } = setup();
		presence.layer({ mode: "edit" });
		const label = presence.layer({ label: "a" });
		await tick();

		await presence.remove();
		label.set({ label: "b" });
		await tick();
		expect(writes.at(-1)).toEqual({ mode: "edit", label: "b" });
	});

	test("invalidate() waits for reapplyLayers() instead of flushing", async () => {
		const { presence, writes } = setup();
		presence.layer({ mode: "edit" });
		await tick();

		presence.invalidate();
		await tick();
		expect(writes).toHaveLength(1);

		presence.reapplyLayers();
		expect(writes).toEqual([{ mode: "edit" }, { mode: "edit" }]);
	});
});

describe("SchemaDictionary presence encode/decode", () => {
	test("encodePresenceUserValue flattens and indexes nested data", async () => {
		const schema = new SchemaDictionary();
		await setupSchema(schema);

		const encoded = schema.encodePresenceUserValue({
			cursor: { x: 100, y: 200 },
			status: "active",
		});

		expect(encoded).toEqual([0, 100, 1, 200, 2, "active"]);
	});

	test("decodePresenceUserValue unindexes and unflattens wire data", async () => {
		const schema = new SchemaDictionary();
		await setupSchema(schema);

		const decoded = schema.decodePresenceUserValue([
			0,
			100,
			1,
			200,
			2,
			"active",
		]);

		expect(decoded).toEqual({
			cursor: { x: 100, y: 200 },
			status: "active",
		});
	});

	test("encodePresenceSharedValue flattens and indexes nested data", async () => {
		const schema = new SchemaDictionary();
		await setupSchema(schema);

		const encoded = schema.encodePresenceSharedValue({
			slide: 5,
			playing: true,
		});

		expect(encoded).toEqual([0, 5, 1, true]);
	});

	test("decodePresenceSharedValue unindexes and unflattens wire data", async () => {
		const schema = new SchemaDictionary();
		await setupSchema(schema);

		const decoded = schema.decodePresenceSharedValue([0, 5, 1, true]);

		expect(decoded).toEqual({ slide: 5, playing: true });
	});

	test("decodePresenceUserValue rejects odd-length sparse arrays", async () => {
		const schema = new SchemaDictionary();
		await setupSchema(schema);

		expect(() => schema.decodePresenceUserValue([0])).toThrow(
			"odd-length sparse field array",
		);
	});

	test("decodeUserId converts bin16 to UUID string", async () => {
		const schema = new SchemaDictionary();
		await setupSchema(schema);

		const bin = packDocId("019c1e50-7d11-7abc-9def-0123456789ab");
		const uuid = schema.decodeUserId(bin);

		expect(uuid).toBe("019c1e50-7d11-7abc-9def-0123456789ab");
	});

	test("encodePresenceUserValue expands a null object namespace into leaf tombstones", async () => {
		const schema = new SchemaDictionary();
		await setupSchema(schema);

		expect(schema.encodePresenceUserValue({ cursor: null })).toEqual([
			0,
			null,
			1,
			null,
		]);
	});

	test("encodePresenceUserValue keeps scalar nulls and rejects unknown nulls", async () => {
		const schema = new SchemaDictionary();
		await setupSchema(schema);

		expect(schema.encodePresenceUserValue({ status: null })).toEqual([2, null]);
		expect(() => schema.encodePresenceUserValue({ unknown: null })).toThrow(
			"unknown presence user field",
		);
	});

	test("encodePresenceUserValue throws on unknown field", async () => {
		const schema = new SchemaDictionary();
		await setupSchema(schema);

		expect(() => schema.encodePresenceUserValue({ unknown: "field" })).toThrow(
			"unknown presence user field",
		);
	});

	test("hasPresenceUserFields returns true when fields are defined", async () => {
		const schema = new SchemaDictionary();
		await setupSchema(schema);
		expect(schema.hasPresenceUserFields()).toBe(true);
	});

	test("hasPresenceUserFields returns false when no fields defined", async () => {
		const schema = new SchemaDictionary();
		await schema.processSchemaSync({
			version: "1.0.0",
			tables: ["users"],
			fields: [["id"]],
			fieldFlags: [[3]],
		});
		expect(schema.hasPresenceUserFields()).toBe(false);
	});

	test("decodePresenceUserValue handles null-with-nested-key conflict without crashing", async () => {
		const schema = new SchemaDictionary();
		await schema.processSchemaSync({
			version: "1.0.0",
			tables: ["users"],
			fields: [["id", "name"]],
			fieldFlags: [[3, 0]],
			presenceUserFields: ["cursor", "cursor__x", "cursor__y", "status"],
		});

		// Wire data that maps to flat keys "cursor" (null) and "cursor__x" (100).
		// Without the null check in path.ts's setDeepProperty, typeof null === "object"
		// bypasses the initialization block and throws TypeError.
		expect(() =>
			schema.decodePresenceUserValue([0, null, 1, 100, 2, 200, 3, "active"]),
		).not.toThrow();
	});
});
