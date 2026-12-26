import { describe, expect, spyOn, test } from "bun:test";
import type { OutboundRequest } from "./connection_wire.js";
import { ZyncBaseError } from "./errors.js";
import { SchemaDictionary } from "./schema_dictionary.js";
import { type StoreConnection, StoreImpl } from "./store.js";
import { SubscriptionTracker } from "./subscriptions.js";
import type { JsonValue, ListenHandle, OkResponse } from "./types.js";
import { type FakeRow, FakeStore } from "./yjs/test-helpers.js";

function makeStore(
	responses: Array<OkResponse | Error | Promise<OkResponse | Error>> = [],
	schemaDictionary?: SchemaDictionary,
	options: { ready?: boolean } = {},
) {
	const messages: OutboundRequest[] = [];
	const responseTableIndexes: Array<number | undefined> = [];
	const errors: unknown[] = [];
	const pendingResponses = [...responses];

	const schema = schemaDictionary ?? new SchemaDictionary();

	const conn: StoreConnection = {
		dispatch: async (
			msg: OutboundRequest,
			responseTableIndex?: number,
		): Promise<OkResponse> => {
			messages.push(msg);
			responseTableIndexes.push(responseTableIndex);
			const response = await pendingResponses.shift();
			if (response instanceof Error) throw response;
			return response ?? { type: "ok", id: messages.length };
		},
		dispatchWrite: async (msg: OutboundRequest): Promise<void> => {
			messages.push(msg);
			const response = await pendingResponses.shift();
			if (response instanceof Error) throw response;
		},
		on: () => {},
		schemaDictionary: schema,
	};

	const tracker = new SubscriptionTracker();
	const store = new StoreImpl(conn, tracker, (err) => errors.push(err));
	if (options.ready !== false) void store.markSessionReady();

	return {
		store,
		tracker,
		messages,
		responseTableIndexes,
		errors,
		conn,
		schema,
	};
}

async function flushPromises(): Promise<void> {
	await Promise.resolve();
	await Promise.resolve();
}

/** Waits one macrotask tick so the batched materialized-view flush runs. */
async function flushTimers(): Promise<void> {
	await new Promise((resolve) => setTimeout(resolve, 0));
}

async function makeReadySchema(): Promise<SchemaDictionary> {
	const schema = new SchemaDictionary();
	await schema.processSchemaSync({
		version: "1.0.0",
		tables: ["users"],
		fields: [["id", "name"]],
		fieldFlags: [[0, 0]],
	});
	return schema;
}

describe("StoreImpl", () => {
	test("set dispatches one built StoreSet message", async () => {
		const { store, messages } = makeStore();

		await store.set("users.u1", {
			name: "Ada",
			address: { city: "London" },
		});

		expect(messages).toEqual([
			{
				type: "StoreSet",
				path: ["users", "u1"],
				value: {
					name: "Ada",
					address__city: "London",
				},
			},
		]);
	});

	test("get dispatches StoreQuery and returns shaped document results", async () => {
		const { store, messages } = makeStore([
			{
				type: "ok",
				id: 1,
				value: [{ name: "Ada", address: { city: "London" } }],
			},
		]);

		await expect(store.get("users.u1")).resolves.toEqual({
			name: "Ada",
			address: { city: "London" },
		});
		expect(messages).toEqual([
			{
				type: "StoreQuery",
				table_index: "users",
				conditions: [["id", 0, "u1"]],
			},
		]);
	});

	test("dispatch errors are emitted and rethrown as SDK errors", async () => {
		const { store, errors } = makeStore([new Error("socket failed")]);

		await expect(store.set("users.u1", { name: "Ada" })).rejects.toMatchObject({
			code: "INTERNAL_ERROR",
			message: "socket failed",
		});
		expect(errors).toHaveLength(1);
		expect(errors[0]).toMatchObject({
			code: "INTERNAL_ERROR",
			message: "socket failed",
		});
	});

	test("listen registers with SubscriptionTracker and emits initial snapshot", async () => {
		const { store, messages } = makeStore([
			{
				type: "ok",
				id: 1,
				subId: 7,
				value: [{ id: "u1", name: "Ada" }],
			},
		]);
		const values: JsonValue[] = [];

		const handle = store.listen("users.u1", (value) => values.push(value));
		await handle.ready;

		expect(messages[0]).toEqual({
			type: "StoreSubscribe",
			table_index: "users",
			conditions: [["id", 0, "u1"]],
		});
		expect(values).toEqual([{ id: "u1", name: "Ada" }]);

		handle.unlisten();
		// Local detach resolves immediately; the server unsubscribe lands
		// after the grace window.
		expect(messages).toHaveLength(1);
		await new Promise((resolve) => setTimeout(resolve, 350));
		expect(messages[1]).toEqual({ type: "StoreUnsubscribe", subId: 7 });
	});

	test("listen handle follows the subId replaced on scope restore", async () => {
		const { store, tracker, messages } = makeStore([
			{ type: "ok", id: 1, subId: 7 },
			{ type: "ok", id: 2, subId: 11 },
		]);
		const handle = store.listen("users.u1", () => {});
		await handle.ready;
		expect(tracker.get(7)).toBeDefined();

		// A scope restore assigns a fresh server subId.
		store.markNotReady();
		await store.markSessionReady();
		expect(tracker.get(7)).toBeUndefined();
		expect(tracker.get(11)).toBeDefined();
		handle.unlisten();
		await new Promise((resolve) => setTimeout(resolve, 350));

		expect(tracker.get(11)).toBeUndefined();
		expect(messages.at(-1)).toEqual({ type: "StoreUnsubscribe", subId: 11 });
	});

	test("subscribe handle follows the subId replaced on scope restore", async () => {
		const { store, tracker, messages } = makeStore(
			[
				{ type: "ok", id: 1, subId: 9, value: [] },
				{ type: "ok", id: 2, subId: 12, value: [] },
			],
			await makeReadySchema(),
		);
		const handle = store.subscribe("users", {}, () => {});
		await handle.ready;
		expect(tracker.get(9)).toBeDefined();

		store.markNotReady();
		await store.markSessionReady();
		expect(tracker.get(12)).toBeDefined();
		handle.unsubscribe();
		await new Promise((resolve) => setTimeout(resolve, 350));

		expect(tracker.get(12)).toBeUndefined();
		expect(messages.at(-1)).toEqual({ type: "StoreUnsubscribe", subId: 12 });
	});

	test("subscribe delivers an acknowledged empty snapshot", async () => {
		const { store } = makeStore(
			[{ type: "ok", id: 1, subId: 9, value: [] }],
			await makeReadySchema(),
		);
		const snapshots: JsonValue[][] = [];
		const handle = store.subscribe("users", {}, (value) =>
			snapshots.push(value),
		);
		await handle.ready;

		expect(snapshots).toEqual([[]]);
		expect(handle.getSnapshot()).toEqual([]);
		handle.unsubscribe();
	});

	test("subscribe registers collection view and loadMore dispatches cursor request", async () => {
		const { store, messages, responseTableIndexes } = makeStore(
			[
				{
					type: "ok",
					id: 1,
					subId: 9,
					value: [{ id: "u1", name: "Ada" }],
					hasMore: true,
					nextCursor: "next",
				},
				{
					type: "ok",
					id: 2,
					value: [{ id: "u2", name: "Grace" }],
					hasMore: false,
					nextCursor: null,
				},
			],
			await makeReadySchema(),
		);
		const snapshots: JsonValue[][] = [];

		const handle = store.subscribe("users", {}, (value) =>
			snapshots.push(value),
		);
		expect(handle.hasMore).toBe(false);
		await handle.ready;

		// The initial snapshot is delivered inside the ack, before `ready`.
		expect(handle.hasMore).toBe(true);
		expect(snapshots).toEqual([[{ id: "u1", name: "Ada" }]]);

		await handle.loadMore();
		await flushTimers();

		expect(messages[1]).toEqual({
			type: "StoreLoadMore",
			subId: 9,
			nextCursor: "next",
		});
		expect(responseTableIndexes[1]).toBe(0);
		expect(handle.hasMore).toBe(false);
		expect(snapshots.at(-1)).toEqual([
			{ id: "u1", name: "Ada" },
			{ id: "u2", name: "Grace" },
		]);
	});

	test("subscribe before the session is ready queues and dispatches on readiness", async () => {
		const { store, messages, errors } = makeStore(
			[{ type: "ok", id: 1, subId: 9, value: [] }],
			await makeReadySchema(),
			{ ready: false },
		);

		const pending = store.subscribe("users", {}, () => {});
		expect(messages).toHaveLength(0);
		expect(errors).toHaveLength(0);

		await store.markSessionReady();
		await pending.ready;
		expect(messages[0]).toMatchObject({
			type: "StoreSubscribe",
			table_index: "users",
		});
	});

	test("rejectPending rejects queued registrations with CONNECTION_FAILED", async () => {
		const { store, messages, errors } = makeStore([], undefined, {
			ready: false,
		});

		const onError: unknown[] = [];
		const pending = store.subscribe("users", {}, () => {}, {
			onError: (error) => onError.push(error),
		});
		store.rejectPending();

		await expect(pending.ready).rejects.toMatchObject({
			code: "CONNECTION_FAILED",
		});
		expect(pending.disposed).toBe(true);
		expect(pending.error).toMatchObject({ code: "CONNECTION_FAILED" });
		expect(onError).toEqual([pending.error]);
		expect(messages).toHaveLength(0);
		// `disconnect()` is not an error event; only the handle hears it.
		expect(errors).toHaveLength(0);
		// The establishment loop must be woken so it can observe `closed`
		// and exit, not parked on readySignal() forever.
		expect(
			(store as unknown as { readyWaiters: unknown[] }).readyWaiters,
		).toHaveLength(0);
	});

	test("two consumers of the same path share one server subscription", async () => {
		const { store, messages, tracker } = makeStore([
			{
				type: "ok",
				id: 1,
				subId: 7,
				value: [{ id: "u1", name: "Ada" }],
			},
		]);
		const first: JsonValue[] = [];
		const second: JsonValue[] = [];

		const h1 = store.listen("users.u1", (value) => first.push(value));
		await h1.ready;
		const h2 = store.listen("users.u1", (value) => second.push(value));
		await h2.ready;
		await flushPromises();

		expect(
			messages.filter((message) => message.type === "StoreSubscribe"),
		).toHaveLength(1);
		// The second consumer attaches locally and receives the retained snapshot.
		expect(second).toEqual([{ id: "u1", name: "Ada" }]);
		expect(tracker.get(7)?.callbacks).toHaveLength(2);

		h1.unlisten();
		expect(tracker.get(7)).toBeDefined();

		h2.unlisten();
		await new Promise((resolve) => setTimeout(resolve, 350));
		expect(messages.at(-1)).toEqual({ type: "StoreUnsubscribe", subId: 7 });
	});

	test("different fields of one document get separate projections", async () => {
		const record = { id: "u1", name: "Ada", email: "ada@example.com" };
		const { store, messages } = makeStore([
			{ type: "ok", id: 1, subId: 7, value: [record] },
			{ type: "ok", id: 2, subId: 8, value: [record] },
		]);
		const names: JsonValue[] = [];
		const emails: JsonValue[] = [];

		const nameHandle = store.listen("users.u1.name", (value) =>
			names.push(value),
		);
		const emailHandle = store.listen("users.u1.email", (value) =>
			emails.push(value),
		);
		await Promise.all([nameHandle.ready, emailHandle.ready]);

		expect(
			messages.filter((message) => message.type === "StoreSubscribe"),
		).toHaveLength(2);
		expect(names).toEqual(["Ada"]);
		expect(emails).toEqual(["ada@example.com"]);
		expect(nameHandle.getSnapshot()).toBe("Ada");
		expect(emailHandle.getSnapshot()).toBe("ada@example.com");

		nameHandle.unlisten();
		emailHandle.unlisten();
	});

	test("reattaching within the grace window cancels the unsubscribe", async () => {
		const { store, messages } = makeStore([
			{
				type: "ok",
				id: 1,
				subId: 7,
				value: [{ id: "u1", name: "Ada" }],
			},
		]);
		const values: JsonValue[] = [];
		const subs = new Map<number, ListenHandle>();

		const h1 = store.listen("users.u1", () => {});
		await h1.ready;
		h1.unlisten();
		await new Promise((resolve) => setTimeout(resolve, 50));

		// The retained value must not fire before store.listen() returns: a
		// caller that stores the handle first must still receive it.
		const key = 1;
		const h2 = store.listen("users.u1", (value) => {
			if (!subs.has(key)) return;
			values.push(value);
		});
		subs.set(key, h2);
		await h2.ready;

		// Past the original deadline the unsubscribe must never fire.
		await new Promise((resolve) => setTimeout(resolve, 350));

		expect(
			messages.filter((message) => message.type === "StoreUnsubscribe"),
		).toHaveLength(0);
		expect(values).toEqual([{ id: "u1", name: "Ada" }]);
		h2.unlisten();
	});

	test("an immediate detach after re-attach suppresses the retained value", async () => {
		const { store } = makeStore([
			{ type: "ok", id: 1, subId: 7, value: [{ id: "u1", name: "Ada" }] },
		]);
		const h1 = store.listen("users.u1", () => {});
		await h1.ready;

		const values: JsonValue[] = [];
		const h2 = store.listen("users.u1", (value) => values.push(value));
		h2.unlisten();
		await flushPromises();

		expect(values).toEqual([]);
		h1.unlisten();
	});

	test("getSnapshot reads the retained value without a round trip", async () => {
		const { store, messages } = makeStore(
			[
				{
					type: "ok",
					id: 1,
					subId: 7,
					value: [{ id: "u1", name: "Ada" }],
				},
				{
					type: "ok",
					id: 2,
					subId: 9,
					value: [{ id: "u2", name: "Grace" }],
					hasMore: false,
					nextCursor: null,
				},
			],
			await makeReadySchema(),
		);

		const listenHandle = store.listen("users.u1", () => {});
		await listenHandle.ready;
		const subscribeHandle = store.subscribe("users", {}, () => {});
		await subscribeHandle.ready;

		// A document listen snapshots the record itself; a collection
		// subscribe snapshots the materialized row array.
		expect(listenHandle.getSnapshot()).toEqual({ id: "u1", name: "Ada" });
		expect(subscribeHandle.getSnapshot()).toEqual([
			{ id: "u2", name: "Grace" },
		]);
		expect(messages).toHaveLength(2);
	});

	test("loadMore rejection does not mutate pagination state", async () => {
		const schema = await makeReadySchema();
		const { store } = makeStore(
			[
				{
					type: "ok",
					id: 1,
					subId: 9,
					value: [{ id: "u1", name: "Ada" }],
					hasMore: true,
					nextCursor: "next",
				},
				new Error("Invalid positional store record"),
			],
			schema,
		);
		const snapshots: JsonValue[][] = [];
		const handle = store.subscribe("users", {}, (value) =>
			snapshots.push(value),
		);
		await handle.ready;

		await expect(handle.loadMore()).rejects.toThrow(
			"Invalid positional store record",
		);
		expect(handle.hasMore).toBe(true);
		expect(snapshots).toEqual([[{ id: "u1", name: "Ada" }]]);
	});

	test("loadMore discards a page whose subscription was restored mid-flight", async () => {
		const { store, tracker, conn } = makeStore(
			[
				{
					type: "ok",
					id: 1,
					subId: 9,
					value: [{ id: "u1", name: "Ada" }],
					hasMore: true,
					nextCursor: "next",
				},
				{
					type: "ok",
					id: 2,
					subId: 12,
					value: [{ id: "u1", name: "Ada" }],
					hasMore: true,
					nextCursor: "next",
				},
			],
			await makeReadySchema(),
		);
		const handle = store.subscribe("users", {}, () => {});
		await handle.ready;
		expect(handle.hasMore).toBe(true);

		// Hold the page response so the scope restore can land first.
		let release!: (ok: OkResponse) => void;
		const deferred = new Promise<OkResponse>((resolve) => {
			release = resolve;
		});
		const dispatch = conn.dispatch.bind(conn);
		let pendingMessage: OutboundRequest | undefined;
		conn.dispatch = async (msg, responseTableIndex) => {
			if (msg.type === "StoreLoadMore") {
				pendingMessage = msg;
				return deferred;
			}
			return dispatch(msg, responseTableIndex);
		};

		const loading = handle.loadMore();
		await flushPromises();
		expect(pendingMessage).toEqual({
			type: "StoreLoadMore",
			subId: 9,
			nextCursor: "next",
		});

		// A scope restore replaces the subscription while the page is pending.
		store.markNotReady();
		await store.markSessionReady();
		release({
			type: "ok",
			id: 3,
			value: [{ id: "late", name: "Late" }],
			hasMore: false,
			nextCursor: null,
		});
		await loading;

		expect(handle.hasMore).toBe(true);
		expect(tracker.get(12)?.materializedView?.records.has("late")).toBe(false);
	});

	test("every write kind goes through dispatchWrite", async () => {
		const { store, messages, conn } = makeStore();
		conn.dispatch = () => Promise.reject(new Error("writes must not dispatch"));

		await store.set("users.u1", { name: "Ada" });
		await store.remove("users.u1");
		await store.increment("users.u1.age", 1);
		await store.create("users", { name: "Bo" });
		await store.batch([{ op: "remove", path: "users.u2" }]);

		expect(messages.map((m) => m.type)).toEqual([
			"StoreSet",
			"StoreRemove",
			"StoreBatch",
			"StoreSet",
			"StoreBatch",
		]);
	});

	test("an un-awaited failing write emits on error without an unhandled rejection", async () => {
		const { store, errors } = makeStore([
			new Error("set failed"),
			new Error("create failed"),
		]);
		const unhandled: unknown[] = [];
		const onUnhandled = (reason: unknown) => unhandled.push(reason);
		process.on("unhandledRejection", onUnhandled);
		try {
			void store.set("users.u1", { name: "Ada" });
			void store.create("users", { name: "Bo" });
			await flushTimers();
		} finally {
			process.off("unhandledRejection", onUnhandled);
		}

		expect(unhandled).toEqual([]);
		expect(errors).toMatchObject([
			{ message: "set failed" },
			{ message: "create failed" },
		]);
	});

	test("a delta that precedes its subscribe ack is applied after the snapshot", async () => {
		const { store, tracker, conn } = makeStore([], await makeReadySchema());
		// The server registered subId 7 and pushed a delta before the ack, whose
		// snapshot was read before that commit.
		conn.dispatch = async () => {
			tracker.dispatch({
				type: "StoreDelta",
				subId: 7,
				ops: [
					{
						op: "set",
						path: ["users", "u1"],
						value: { id: "u1", name: "Ada" },
					},
				],
			});
			return { type: "ok", id: 1, subId: 7, value: [] };
		};

		const handle = store.subscribe("users", {}, () => {});
		await handle.ready;
		await flushTimers();

		expect(handle.getSnapshot()).toEqual([{ id: "u1", name: "Ada" }]);
		handle.unsubscribe();
	});

	test("an early delta for a subscription awaiting its ack is applied to the snapshot", async () => {
		const { store, tracker, conn } = makeStore([], await makeReadySchema());
		let releaseFirst!: (ok: OkResponse) => void;
		let releaseSecond!: (ok: OkResponse) => void;
		const firstAck = new Promise<OkResponse>((resolve) => {
			releaseFirst = resolve;
		});
		const secondAck = new Promise<OkResponse>((resolve) => {
			releaseSecond = resolve;
		});
		let dispatchCount = 0;
		conn.dispatch = async () => {
			dispatchCount += 1;
			return dispatchCount === 1 ? firstAck : secondAck;
		};

		const first = store.subscribe("users", {}, () => {});
		const second = store.subscribe("users", { limit: 5 }, () => {});
		await flushPromises();

		// The server pushes subId 8's delta before either ack reveals its subId.
		tracker.dispatch({
			type: "StoreDelta",
			subId: 8,
			ops: [
				{
					op: "set",
					path: ["users", "u1"],
					value: { id: "u1", name: "Old" },
				},
			],
		});

		releaseFirst({ type: "ok", id: 1, subId: 7, value: [] });
		await first.ready;
		releaseSecond({ type: "ok", id: 2, subId: 8, value: [] });
		await second.ready;
		await flushTimers();

		expect(second.getSnapshot()).toEqual([{ id: "u1", name: "Old" }]);
		first.unsubscribe();
		second.unsubscribe();
	});

	test("a resolved write has already delivered the deltas sent before it", async () => {
		const { store, tracker, conn } = makeStore(
			[{ type: "ok", id: 1, subId: 9, value: [] }],
			await makeReadySchema(),
		);
		const snapshots: JsonValue[][] = [];
		const handle = store.subscribe("users", {}, (value) =>
			snapshots.push(value),
		);
		await handle.ready;
		// The server pushes the write's delta, then its WriteCommitted.
		conn.dispatchWrite = async () => {
			tracker.dispatch({
				type: "StoreDelta",
				subId: 9,
				ops: [
					{
						op: "set",
						path: ["users", "u1"],
						value: { id: "u1", name: "Ada" },
					},
				],
			});
		};

		await store.set("users.u1", { name: "Ada" });

		expect(snapshots.at(-1)).toEqual([{ id: "u1", name: "Ada" }]);
		expect(handle.getSnapshot()).toEqual([{ id: "u1", name: "Ada" }]);
		handle.unsubscribe();
	});

	test("a write that fails to build rejects and emits on error", async () => {
		const { store, messages, errors } = makeStore();

		await expect(store.set("users", { name: "Ada" })).rejects.toMatchObject({
			code: "INVALID_PATH",
		});
		expect(messages).toEqual([]);
		expect(errors).toHaveLength(1);
	});

	describe("required field validation", () => {
		async function setupSchemaWithRequiredFields() {
			const schema = new SchemaDictionary();
			await schema.processSchemaSync({
				version: "1.0.0",
				tables: ["posts"],
				fields: [
					[
						"id",
						"namespace_id",
						"owner_id",
						"title",
						"body",
						"address__city",
						"created_at",
						"updated_at",
					],
				],
				fieldFlags: [
					[
						0b01, // id: system
						0b01, // namespace_id: system
						0b01, // owner_id: system
						0b100, // title: required
						0b00, // body: not required
						0b100, // address__city: required (nested)
						0b01, // created_at: system
						0b01, // updated_at: system
					],
				],
			});
			return schema;
		}

		test("create throws SCHEMA_VALIDATION_FAILED when required fields are missing", async () => {
			const schema = await setupSchemaWithRequiredFields();
			const { store } = makeStore([], schema);

			await expect(
				store.create("posts", { body: "Hello" }),
			).rejects.toMatchObject({
				code: "SCHEMA_VALIDATION_FAILED",
				message: "Missing required field(s): title, address.city",
			});
		});

		test("create includes missingFields in error details", async () => {
			const schema = await setupSchemaWithRequiredFields();
			const { store } = makeStore([], schema);

			try {
				await store.create("posts", { body: "Hello" });
				expect.fail("should have thrown");
			} catch (err) {
				expect(
					(err as { details?: { missingFields?: string[] } }).details,
				).toBeDefined();
				expect(
					(err as { details?: { missingFields?: string[] } }).details
						?.missingFields,
				).toEqual(["title", "address.city"]);
			}
		});

		test("create succeeds when all required fields are present", async () => {
			const schema = await setupSchemaWithRequiredFields();
			const { store, messages } = makeStore([], schema);

			const id = await store.create("posts", {
				title: "Hello",
				body: "World",
				address: { city: "London" },
			});

			expect(id).toBeDefined();
			expect(messages).toHaveLength(1);
			expect(messages[0]).toMatchObject({
				type: "StoreSet",
				path: ["posts", id],
			});
		});

		test("create with nested required field shows dot notation in error", async () => {
			const schema = await setupSchemaWithRequiredFields();
			const { store } = makeStore([], schema);

			await expect(
				store.create("posts", { title: "Hello" }),
			).rejects.toMatchObject({
				message: "Missing required field(s): address.city",
			});
		});

		test("set does NOT validate required fields", async () => {
			const schema = await setupSchemaWithRequiredFields();
			const { store, messages } = makeStore([], schema);

			await store.set("posts.p1", { body: "partial update" });

			expect(messages).toHaveLength(1);
			expect(messages[0]).toMatchObject({
				type: "StoreSet",
				path: ["posts", "p1"],
			});
		});

		test("create treats explicit undefined as missing", async () => {
			const schema = await setupSchemaWithRequiredFields();
			const { store } = makeStore([], schema);

			await expect(
				store.create("posts", {
					title: undefined as unknown as JsonValue,
					body: "Hello",
				}),
			).rejects.toMatchObject({
				code: "SCHEMA_VALIDATION_FAILED",
				message: expect.stringContaining("address.city"),
			});
		});

		test("create rejects null for required fields", async () => {
			const schema = await setupSchemaWithRequiredFields();
			const { store } = makeStore([], schema);

			await expect(
				store.create("posts", {
					title: null,
					body: "Hello",
					address: { city: "London" },
				}),
			).rejects.toMatchObject({
				code: "SCHEMA_VALIDATION_FAILED",
				message: expect.stringContaining("title"),
			});
		});

		test("create skips validation when schema is not ready", async () => {
			const schema = new SchemaDictionary();
			const { store, messages } = makeStore([], schema);

			const id = await store.create("posts", { anything: "goes" });

			expect(id).toBeDefined();
			expect(messages).toHaveLength(1);
		});

		test("set preserves Uint8Array payload without flattening", async () => {
			const { store, messages } = makeStore();
			const bytes = new Uint8Array([1, 2, 3, 4, 5]);

			await store.set("files.f1", { data: bytes, nested: { blob: bytes } });
			expect(messages).toHaveLength(1);
			expect(messages[0]).toMatchObject({
				type: "StoreSet",
				path: ["files", "f1"],
				value: {
					data: bytes,
					nested__blob: bytes,
				},
			});
		});
	});

	describe("queryOne and queryAll", () => {
		const tooLarge = () =>
			ZyncBaseError.fromServerResponse({
				code: "RESPONSE_TOO_LARGE",
				message: "too large",
			});

		test("queryOne sends limit 1 and drops caller limit and after", async () => {
			const { store, messages } = makeStore([
				{ type: "ok", id: 1, value: [{ id: "u1", name: "Ada" }] },
			]);

			await expect(
				store.queryOne("users", {
					where: { name: "Ada" },
					limit: 50,
					after: "cursor",
				}),
			).resolves.toEqual({ id: "u1", name: "Ada" });
			expect(messages).toEqual([
				{
					type: "StoreQuery",
					table_index: "users",
					conditions: [["name", 0, "Ada"]],
					limit: 1,
				},
			]);
		});

		test("queryOne returns null when nothing matches", async () => {
			const { store } = makeStore([{ type: "ok", id: 1, value: [] }]);

			await expect(store.queryOne("users")).resolves.toBeNull();
		});

		test("queryOne emits and rethrows a dispatch error", async () => {
			const { store, errors } = makeStore([new Error("socket failed")]);

			await expect(store.queryOne("users")).rejects.toMatchObject({
				code: "INTERNAL_ERROR",
				message: "socket failed",
			});
			expect(errors).toHaveLength(1);
		});

		test("query emits and rethrows a dispatch error", async () => {
			const { store, errors } = makeStore([new Error("socket failed")]);

			await expect(store.query("users")).rejects.toMatchObject({
				code: "INTERNAL_ERROR",
			});
			expect(errors).toHaveLength(1);
		});

		test("queryAll pages with the default page size", async () => {
			const { store, messages } = makeStore([
				{ type: "ok", id: 1, value: [{ id: "a" }], nextCursor: "c1" },
				{ type: "ok", id: 2, value: [{ id: "b" }], nextCursor: null },
			]);

			await expect(store.queryAll("users")).resolves.toEqual([
				{ id: "a" },
				{ id: "b" },
			]);
			expect(messages).toEqual([
				{ type: "StoreQuery", table_index: "users", limit: 1000 },
				{
					type: "StoreQuery",
					table_index: "users",
					limit: 1000,
					after: "c1",
				},
			]);
		});

		test("queryAll ignores runtime limit and after from callers", async () => {
			const { store, messages } = makeStore([
				{ type: "ok", id: 1, value: [], nextCursor: null },
			]);

			await store.queryAll("users", { limit: 5, after: "bogus" });
			expect(messages).toEqual([
				{ type: "StoreQuery", table_index: "users", limit: 1000 },
			]);
		});

		test("queryAll snapshots where and orderBy at invocation", async () => {
			const where = { name: "Ada" };
			const orderBy: { created_at: "asc" | "desc" }[] = [{ created_at: "asc" }];
			const { store, messages } = makeStore([
				{ type: "ok", id: 1, value: [{ id: "a" }], nextCursor: "c1" },
				{ type: "ok", id: 2, value: [{ id: "b" }], nextCursor: null },
			]);

			const pending = store.queryAll("users", { where, orderBy });
			where.name = "Grace";
			orderBy[0].created_at = "desc";
			await pending;

			expect(messages[1]).toEqual({
				type: "StoreQuery",
				table_index: "users",
				conditions: [["name", 0, "Ada"]],
				orderBy: [["created_at", 0]],
				limit: 1000,
				after: "c1",
			});
		});

		test("queryAll stops when the namespace changes between pages", async () => {
			let resolvePage!: (value: OkResponse) => void;
			const secondPage = new Promise<OkResponse>((resolve) => {
				resolvePage = resolve;
			});
			const { store, errors } = makeStore([
				{ type: "ok", id: 1, value: [{ id: "a" }], nextCursor: "c1" },
				secondPage,
			]);

			const pending = store.queryAll("users");
			await flushTimers();
			store.beginNamespaceSwitch();
			store.commitNamespaceSwitch();
			resolvePage({
				type: "ok",
				id: 2,
				value: [{ id: "b" }],
				nextCursor: null,
			});

			await expect(pending).rejects.toMatchObject({
				code: "REQUEST_SUPERSEDED",
			});
			expect(errors).toHaveLength(1);
		});

		test("queryAll halves the page size on RESPONSE_TOO_LARGE without emitting", async () => {
			const { store, messages, errors } = makeStore([
				tooLarge(),
				{ type: "ok", id: 2, value: [{ id: "a" }], nextCursor: null },
			]);

			await expect(store.queryAll("users", { pageSize: 100 })).resolves.toEqual(
				[{ id: "a" }],
			);
			expect(messages).toEqual([
				{ type: "StoreQuery", table_index: "users", limit: 100 },
				{ type: "StoreQuery", table_index: "users", limit: 50 },
			]);
			expect(errors).toHaveLength(0);
		});

		test("queryAll retries the same cursor after halving", async () => {
			const { store, messages } = makeStore([
				{ type: "ok", id: 1, value: [{ id: "a" }], nextCursor: "c1" },
				tooLarge(),
				{ type: "ok", id: 2, value: [{ id: "b" }], nextCursor: null },
			]);

			await expect(store.queryAll("users", { pageSize: 100 })).resolves.toEqual(
				[{ id: "a" }, { id: "b" }],
			);
			expect(messages).toEqual([
				{ type: "StoreQuery", table_index: "users", limit: 100 },
				{ type: "StoreQuery", table_index: "users", limit: 100, after: "c1" },
				{ type: "StoreQuery", table_index: "users", limit: 50, after: "c1" },
			]);
		});

		test("queryAll rethrows RESPONSE_TOO_LARGE at limit 1 and emits once", async () => {
			const { store, errors } = makeStore([tooLarge()]);

			await expect(
				store.queryAll("users", { pageSize: 1 }),
			).rejects.toMatchObject({ code: "RESPONSE_TOO_LARGE" });
			expect(errors).toHaveLength(1);
		});

		test("queryAll succeeds when the cursor ends exactly at maxRows", async () => {
			const { store } = makeStore([
				{ type: "ok", id: 1, value: [{ id: "a" }], nextCursor: "c1" },
				{ type: "ok", id: 2, value: [{ id: "b" }], nextCursor: null },
			]);

			await expect(
				store.queryAll("users", { maxRows: 2 }),
			).resolves.toHaveLength(2);
		});

		test("queryAll throws RESOURCE_EXHAUSTED when more rows follow maxRows", async () => {
			const { store, errors } = makeStore([
				{
					type: "ok",
					id: 1,
					value: [{ id: "a" }, { id: "b" }],
					nextCursor: "c1",
				},
			]);

			await expect(
				store.queryAll("users", { maxRows: 2 }),
			).rejects.toMatchObject({ code: "RESOURCE_EXHAUSTED" });
			expect(errors).toHaveLength(1);
		});

		test("queryAll rejects a cursor that does not advance", async () => {
			const { store, errors } = makeStore([
				{ type: "ok", id: 1, value: [{ id: "a" }], nextCursor: "c1" },
				{ type: "ok", id: 2, value: [{ id: "b" }], nextCursor: "c1" },
			]);

			await expect(store.queryAll("users")).rejects.toMatchObject({
				code: "INTERNAL_ERROR",
			});
			expect(errors).toHaveLength(1);
		});

		test("queryAll rejects an empty page that still has a cursor", async () => {
			const { store } = makeStore([
				{ type: "ok", id: 1, value: [], nextCursor: "c1" },
			]);

			await expect(store.queryAll("users")).rejects.toMatchObject({
				code: "INTERNAL_ERROR",
			});
		});

		test("queryAll validates pageSize and maxRows before dispatching", async () => {
			const { store, messages, errors } = makeStore();

			await expect(
				store.queryAll("users", { pageSize: 0 }),
			).rejects.toMatchObject({ code: "INVALID_MESSAGE" });
			await expect(
				store.queryAll("users", { maxRows: 0 }),
			).rejects.toMatchObject({ code: "INVALID_MESSAGE" });
			expect(messages).toHaveLength(0);
			expect(errors).toHaveLength(2);
		});

		test("queryAll rejects a pre-aborted signal without emitting", async () => {
			const { store, errors } = makeStore();
			const controller = new AbortController();
			const reason = new Error("stop");
			controller.abort(reason);

			await expect(
				store.queryAll("users", { signal: controller.signal }),
			).rejects.toBe(reason);
			expect(errors).toHaveLength(0);
		});

		test("queryAll rejects when aborted mid-page without emitting", async () => {
			let resolvePage!: (value: OkResponse) => void;
			const page = new Promise<OkResponse>((resolve) => {
				resolvePage = resolve;
			});
			const { store, errors } = makeStore([page]);
			const controller = new AbortController();
			const reason = new Error("stop");

			const pending = store.queryAll("users", {
				signal: controller.signal,
			});
			controller.abort(reason);
			resolvePage({
				type: "ok",
				id: 1,
				value: [{ id: "a" }],
				nextCursor: null,
			});

			await expect(pending).rejects.toBe(reason);
			expect(errors).toHaveLength(0);
		});

		test("FakeStore queryAll follows the same halving policy", async () => {
			const fake = new FakeStore();
			fake.maxQueryLimit = 2;
			for (let index = 0; index < 3; index++) {
				fake.seed("users", `u${index}`, { name: `U${index}` });
			}

			await expect(
				fake.queryAll("users", { pageSize: 8 }),
			).resolves.toHaveLength(3);
			expect(fake.queries.map((query) => query.options.limit)).toEqual([
				8, 4, 2, 2,
			]);
		});
		test("FakeStore queryAll follows descending order without duplicates", async () => {
			const fake = new FakeStore();
			for (let index = 0; index < 5; index++) {
				fake.seed("users", `u${index}`, { name: `U${index}` });
			}

			const rows = await fake.queryAll("users", {
				orderBy: [{ created_at: "desc" }],
				pageSize: 2,
			});

			expect(rows.map((row) => (row as unknown as FakeRow).id)).toEqual([
				"u4",
				"u3",
				"u2",
				"u1",
				"u0",
			]);
		});

		test("FakeStore queryAll continues after the boundary row is deleted", async () => {
			const fake = new FakeStore();
			for (let index = 0; index < 5; index++) {
				fake.seed("users", `u${index}`, { name: `U${index}` });
			}
			let calls = 0;
			fake.afterQuery = () => {
				calls++;
				// Page 1 ended on u3; remove it before page 2 is fetched.
				if (calls === 2) fake.delete("users", "u3");
			};

			const rows = await fake.queryAll("users", {
				orderBy: [{ created_at: "desc" }],
				pageSize: 2,
			});

			expect(rows.map((row) => (row as unknown as FakeRow).id)).toEqual([
				"u4",
				"u3",
				"u2",
				"u1",
				"u0",
			]);
		});
		test("FakeStore batch merges a partial document set over the existing row", async () => {
			const fake = new FakeStore();
			fake.seed("users", "u1", { name: "Ada", score: 1 });

			await fake.batch([
				{ op: "set", path: ["users", "u1"], value: { score: 2 } },
			]);

			expect(fake.collection("users").get("u1")).toMatchObject({
				name: "Ada",
				score: 2,
			});
		});

		test("FakeStore batch merges nested leaves without mutating or merging arrays", async () => {
			const fake = new FakeStore();
			fake.seed("users", "u1", {
				profile: { handle: "ada", address: { city: "London", zip: "E1" } },
				tags: ["a", "keep"],
			});
			const before = fake.collection("users").get("u1");

			await fake.batch([
				{
					op: "set",
					path: ["users", "u1"],
					value: {
						profile: { address: { city: "Paris" } },
						tags: ["b"],
					},
				},
			]);

			expect(fake.collection("users").get("u1")).toMatchObject({
				profile: { handle: "ada", address: { city: "Paris", zip: "E1" } },
				tags: ["b"],
			});
			// The pre-batch row and its nested objects are untouched.
			expect(before).toMatchObject({
				profile: { address: { city: "London" } },
				tags: ["a", "keep"],
			});
		});
	});
});

describe("StoreImpl subscription handles", () => {
	function deferred<T>(): {
		promise: Promise<T>;
		resolve: (value: T) => void;
	} {
		let resolve!: (value: T) => void;
		const promise = new Promise<T>((res) => {
			resolve = res;
		});
		return { promise, resolve };
	}

	test("a pre-aborted signal returns an inert handle without registering", async () => {
		const { store, messages } = makeStore();
		const controller = new AbortController();
		controller.abort();
		const calls: unknown[] = [];
		const controls = {
			signal: controller.signal,
			onError: (error: unknown) => calls.push(error),
		};

		const sub = store.subscribe("users", {}, () => calls.push("cb"), controls);
		const listen = store.listen("users.u1", () => calls.push("cb"), controls);
		await sub.ready;
		await listen.ready;
		await sub.loadMore();
		sub.unsubscribe();
		listen.unlisten();
		await flushTimers();

		expect(sub).toMatchObject({ disposed: true, error: null, hasMore: false });
		expect(sub.getSnapshot()).toEqual([]);
		expect(sub.pendingIds.size).toBe(0);
		expect(listen).toMatchObject({
			disposed: true,
			error: null,
			isPending: false,
		});
		expect(listen.getSnapshot()).toBeUndefined();
		expect(messages).toEqual([]);
		expect((store as unknown as { keys: Map<string, unknown> }).keys.size).toBe(
			0,
		);
		expect(calls).toEqual([]);
		// Input validation still runs first.
		expect(() => store.listen("users", () => {}, controls)).toThrow();
	});

	test("aborting mid-flight detaches, resolves ready, and frees the late ack", async () => {
		const ack = deferred<OkResponse>();
		const { store, messages, errors } = makeStore([ack.promise]);
		const controller = new AbortController();
		const onError: unknown[] = [];
		const values: JsonValue[] = [];
		const handle = store.listen("users.u1", (value) => values.push(value), {
			signal: controller.signal,
			onError: (error) => onError.push(error),
		});
		await flushPromises();

		controller.abort();
		expect(handle.disposed).toBe(true);
		await handle.ready;
		ack.resolve({
			type: "ok",
			id: 1,
			subId: 7,
			value: [{ id: "u1", name: "Ada" }],
		});
		await flushTimers();

		expect(values).toEqual([]);
		expect(onError).toEqual([]);
		expect(errors).toEqual([]);
		expect(handle.error).toBeNull();
		// Nobody is left on the key, so the late ack's subscription is freed.
		expect(messages.at(-1)).toEqual({ type: "StoreUnsubscribe", subId: 7 });
	});

	test("unsubscribe before the ack resolves ready without onError", async () => {
		const ack = deferred<OkResponse>();
		const { store } = makeStore([ack.promise], await makeReadySchema());
		const onError: unknown[] = [];
		const handle = store.subscribe("users", {}, () => {}, {
			onError: (error) => onError.push(error),
		});

		handle.unsubscribe();
		handle.unsubscribe();
		await handle.ready;

		expect(handle.disposed).toBe(true);
		expect(handle.error).toBeNull();
		expect(onError).toEqual([]);
	});

	test("the same callback passed twice yields independent handles", async () => {
		const { store, tracker } = makeStore([
			{ type: "ok", id: 1, subId: 7, value: [{ id: "u1", name: "Ada" }] },
		]);
		const values: JsonValue[] = [];
		const callback = (value: JsonValue) => values.push(value);
		const first = store.listen("users.u1", callback);
		await first.ready;
		const second = store.listen("users.u1", callback);
		await second.ready;
		await flushPromises();
		expect(values).toHaveLength(2);

		first.unlisten();
		expect(first.disposed).toBe(true);
		expect(second.disposed).toBe(false);
		expect(tracker.get(7)?.callbacks).toHaveLength(1);
		tracker.dispatch({
			type: "StoreDelta",
			subId: 7,
			ops: [
				{
					op: "set",
					path: ["users", "u1"],
					value: { id: "u1", name: "Grace" },
				},
			],
		});

		expect(values).toHaveLength(3);
		expect(values.at(-1)).toEqual({ id: "u1", name: "Grace" });
		second.unlisten();
	});

	test("a write in the attach tick is not overtaken by the retained snapshot", async () => {
		const { store, conn } = makeStore(
			[{ type: "ok", id: 1, subId: 9, value: [{ id: "u1", name: "Ada" }] }],
			await makeReadySchema(),
		);
		// Keep the write pending so only its optimistic delivery is in play.
		conn.dispatchWrite = () => new Promise<void>(() => {});
		const first = store.subscribe("users", {}, () => {});
		await first.ready;

		const seen: unknown[] = [];
		const second = store.subscribe("users", {}, (rows) =>
			seen.push((rows[0] as { name?: unknown } | undefined)?.name),
		);
		void store.set("users.u1", { name: "Grace" });
		await flushPromises();

		expect(seen).toEqual(["Grace"]);
		expect(second.getSnapshot()).toMatchObject([{ name: "Grace" }]);
	});

	test("a definitive failure disposes live handles once and isolates onError", async () => {
		const ack = deferred<OkResponse | Error>();
		const { store, errors } = makeStore([ack.promise]);
		const seen: unknown[] = [];
		const first = store.listen("users.u1", () => {}, {
			onError: (error) => {
				seen.push(error);
				throw new Error("listener bug");
			},
		});
		const second = store.listen("users.u1", () => {}, {
			onError: (error) => seen.push(error),
		});
		const detached = store.listen("users.u1", () => {}, {
			onError: (error) => seen.push(error),
		});
		detached.unlisten();
		const logged = spyOn(console, "error").mockImplementation(() => {});
		try {
			ack.resolve(new Error("denied"));
			await expect(first.ready).rejects.toMatchObject({ message: "denied" });
			await expect(second.ready).rejects.toMatchObject({ message: "denied" });
			expect(logged).toHaveBeenCalledTimes(1);
		} finally {
			logged.mockRestore();
		}

		expect(first).toMatchObject({ disposed: true });
		expect(first.error).toMatchObject({ message: "denied" });
		expect(seen).toEqual([first.error, second.error]);
		// `client.on("error")` still hears one report per consumer.
		expect(errors).toHaveLength(2);
		await detached.ready;
		expect(detached.error).toBeNull();
	});

	test("a transient failure across a scope bump keeps ready pending and retries", async () => {
		const firstAck = deferred<OkResponse | Error>();
		const { store, messages, errors } = makeStore([
			firstAck.promise,
			{ type: "ok", id: 2, subId: 8, value: [{ id: "u1", name: "Ada" }] },
		]);
		const onError: unknown[] = [];
		const values: JsonValue[] = [];
		const handle = store.listen("users.u1", (value) => values.push(value), {
			onError: (error) => onError.push(error),
		});
		let settled = false;
		void handle.ready.then(
			() => {
				settled = true;
			},
			() => {},
		);
		await flushPromises();

		store.markNotReady();
		firstAck.resolve(new Error("connection lost"));
		await flushTimers();
		expect(settled).toBe(false);
		expect(handle.disposed).toBe(false);

		await store.markSessionReady();
		await handle.ready;
		expect(values).toEqual([{ id: "u1", name: "Ada" }]);
		expect(onError).toEqual([]);
		expect(errors).toEqual([]);
		expect(
			messages.filter((message) => message.type === "StoreSubscribe"),
		).toHaveLength(2);
	});

	test("a non-empty initial snapshot is delivered before ready resolves", async () => {
		const { store } = makeStore(
			[{ type: "ok", id: 1, subId: 9, value: [{ id: "u1", name: "Ada" }] }],
			await makeReadySchema(),
		);
		const order: string[] = [];
		const handle = store.subscribe("users", {}, (rows) =>
			order.push(`rows:${rows.length}`),
		);

		await handle.ready.then(() => order.push("ready"));

		expect(order).toEqual(["rows:1", "ready"]);
		expect(handle.getSnapshot()).toEqual([{ id: "u1", name: "Ada" }]);
	});

	test("loadMore before the ack waits for ready", async () => {
		const ack = deferred<OkResponse>();
		const { store, messages } = makeStore(
			[
				ack.promise,
				{
					type: "ok",
					id: 2,
					value: [{ id: "u2", name: "Grace" }],
					hasMore: false,
					nextCursor: null,
				},
			],
			await makeReadySchema(),
		);
		const handle = store.subscribe("users", {}, () => {});

		const loading = handle.loadMore();
		ack.resolve({
			type: "ok",
			id: 1,
			subId: 9,
			value: [{ id: "u1", name: "Ada" }],
			hasMore: true,
			nextCursor: "next",
		});
		await loading;

		expect(messages[1]).toEqual({
			type: "StoreLoadMore",
			subId: 9,
			nextCursor: "next",
		});
		expect(handle.hasMore).toBe(false);
	});

	test("loadMore before the ack rejects with the registration failure", async () => {
		const { store } = makeStore([new Error("denied")], await makeReadySchema());
		const handle = store.subscribe("users", {}, () => {});

		await expect(handle.loadMore()).rejects.toMatchObject({
			message: "denied",
		});
		expect(handle.disposed).toBe(true);
	});

	test("a consumer detaching inside its callback does not starve the next one", async () => {
		const { store, tracker } = makeStore([
			{ type: "ok", id: 1, subId: 7, value: [{ id: "u1", name: "Ada" }] },
		]);
		const second: JsonValue[] = [];
		const first: ListenHandle = store.listen("users.u1", (value) => {
			if ((value as { name?: string } | null)?.name === "Grace") {
				first.unlisten();
			}
		});
		await first.ready;
		const other = store.listen("users.u1", (value) => second.push(value));
		await other.ready;
		await flushPromises();

		tracker.dispatch({
			type: "StoreDelta",
			subId: 7,
			ops: [
				{
					op: "set",
					path: ["users", "u1"],
					value: { id: "u1", name: "Grace" },
				},
			],
		});

		expect(first.disposed).toBe(true);
		expect(second.at(-1)).toEqual({ id: "u1", name: "Grace" });
		other.unlisten();
	});

	test("loadMore after dispose is a no-op", async () => {
		const { store, messages } = makeStore(
			[
				{
					type: "ok",
					id: 1,
					subId: 9,
					value: [],
					hasMore: true,
					nextCursor: "next",
				},
			],
			await makeReadySchema(),
		);
		const handle = store.subscribe("users", {}, () => {});
		await handle.ready;
		handle.unsubscribe();

		await handle.loadMore();

		expect(
			messages.filter((message) => message.type === "StoreLoadMore"),
		).toHaveLength(0);
	});

	test("an onError-only failed registration raises no unhandled rejection", async () => {
		const { store } = makeStore([new Error("denied")]);
		const unhandled: unknown[] = [];
		const onUnhandled = (reason: unknown) => unhandled.push(reason);
		const onError: unknown[] = [];
		process.on("unhandledRejection", onUnhandled);
		try {
			store.listen("users.u1", () => {}, {
				onError: (error) => onError.push(error),
			});
			await flushTimers();
		} finally {
			process.off("unhandledRejection", onUnhandled);
		}

		expect(unhandled).toEqual([]);
		expect(onError).toHaveLength(1);
	});

	test("a rejected replay disposes the key's live handles with the error", async () => {
		const error = new ZyncBaseError("revoked", {
			code: "PERMISSION_DENIED",
			category: "authorization",
			retryable: false,
		});
		const { store, errors } = makeStore([
			{ type: "ok", id: 1, subId: 7, value: [{ id: "u1", name: "Ada" }] },
			error,
		]);
		const onError: unknown[] = [];
		const handle = store.listen("users.u1", () => {}, {
			onError: (error) => onError.push(error),
		});
		await handle.ready;

		store.markNotReady();
		await store.markSessionReady();

		expect(handle.disposed).toBe(true);
		expect(handle.error).toBe(error);
		expect(handle.getSnapshot()).toBeUndefined();
		expect(onError).toEqual([error]);
		expect(errors).toEqual([error]);
	});
});

describe("StoreImpl scope restore", () => {
	function deferred<T>(): {
		promise: Promise<T>;
		resolve: (value: T) => void;
	} {
		let resolve!: (value: T) => void;
		const promise = new Promise<T>((res) => {
			resolve = res;
		});
		return { promise, resolve };
	}

	test("retains the last snapshot until the restored ack replaces it", async () => {
		const replay = deferred<OkResponse>();
		const { store } = makeStore(
			[
				{
					type: "ok",
					id: 1,
					subId: 7,
					value: [{ id: "u1", name: "Ada" }],
				},
				replay.promise,
			],
			await makeReadySchema(),
		);
		const handle = store.subscribe("users", {}, () => {});
		await handle.ready;
		expect(handle.getSnapshot()).toEqual([{ id: "u1", name: "Ada" }]);

		store.markNotReady();
		expect(handle.getSnapshot()).toEqual([{ id: "u1", name: "Ada" }]);
		const restoring = store.markSessionReady();
		await flushPromises();
		expect(handle.getSnapshot()).toEqual([{ id: "u1", name: "Ada" }]);

		replay.resolve({
			type: "ok",
			id: 2,
			subId: 9,
			value: [{ id: "u1", name: "Grace" }],
		});
		await restoring;
		expect(handle.getSnapshot()).toEqual([{ id: "u1", name: "Grace" }]);
	});

	test("an empty restored snapshot reaches subscribers", async () => {
		const { store } = makeStore(
			[
				{
					type: "ok",
					id: 1,
					subId: 7,
					value: [{ id: "u1", name: "Ada" }],
				},
				{ type: "ok", id: 2, subId: 9, value: [] },
			],
			await makeReadySchema(),
		);
		const snapshots: JsonValue[][] = [];
		const handle = store.subscribe("users", {}, (value) =>
			snapshots.push(value),
		);
		await handle.ready;
		expect(snapshots).toEqual([[{ id: "u1", name: "Ada" }]]);

		store.markNotReady();
		await store.markSessionReady();
		expect(snapshots.at(-1)).toEqual([]);
	});

	test("a restored snapshot applies before an early delta for the new subId", async () => {
		const replay = deferred<OkResponse>();
		const { store, tracker } = makeStore(
			[
				{
					type: "ok",
					id: 1,
					subId: 7,
					value: [{ id: "u1", name: "one" }],
				},
				replay.promise,
			],
			await makeReadySchema(),
		);
		const snapshots: JsonValue[][] = [];
		const handle = store.subscribe("users", {}, (value) =>
			snapshots.push(value),
		);
		await handle.ready;

		store.markNotReady();
		const restoring = store.markSessionReady();
		await flushPromises();
		tracker.dispatch({
			type: "StoreDelta",
			subId: 9,
			ops: [
				{ op: "set", path: ["users", "u1"], value: { id: "u1", name: "two" } },
			],
		});
		replay.resolve({
			type: "ok",
			id: 2,
			subId: 9,
			value: [{ id: "u1", name: "one" }],
		});
		await restoring;
		await flushTimers();

		expect(snapshots.at(-2)).toEqual([{ id: "u1", name: "one" }]);
		expect(snapshots.at(-1)).toEqual([{ id: "u1", name: "two" }]);
	});

	test("a retryable replay failure retries without dropping the handle", async () => {
		const { store, messages, errors } = makeStore(
			[
				{ type: "ok", id: 1, subId: 7, value: [] },
				new ZyncBaseError("busy", {
					code: "BACKPRESSURE_LIMIT",
					category: "network",
					retryable: true,
				}),
				{ type: "ok", id: 3, subId: 9, value: [] },
			],
			await makeReadySchema(),
		);
		const onError: unknown[] = [];
		const handle = store.subscribe("users", {}, () => {}, {
			onError: (error) => onError.push(error),
		});
		await handle.ready;

		store.markNotReady();
		await store.markSessionReady();

		expect(handle.disposed).toBe(false);
		expect(onError).toEqual([]);
		expect(errors).toEqual([]);
		expect(
			messages.filter((message) => message.type === "StoreSubscribe"),
		).toHaveLength(3);
	});

	test("a detach after invalidation drops a key with no active registration", async () => {
		const { store, messages } = makeStore([
			{
				type: "ok",
				id: 1,
				subId: 7,
				value: [{ id: "u1", name: "Ada" }],
			},
			{
				type: "ok",
				id: 2,
				subId: 8,
				value: [{ id: "u1", name: "Grace" }],
			},
		]);
		const first = store.listen("users.u1", () => {});
		await first.ready;

		store.markNotReady();
		first.unlisten();
		await store.markSessionReady();

		const seen: JsonValue[] = [];
		const second = store.listen("users.u1", (value) => seen.push(value));
		await second.ready;

		expect(
			messages.filter((message) => message.type === "StoreSubscribe"),
		).toHaveLength(2);
		expect(seen.at(-1)).toMatchObject({ id: "u1", name: "Grace" });
	});
});
