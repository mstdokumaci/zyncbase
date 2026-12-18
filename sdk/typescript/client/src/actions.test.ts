import { describe, expect, test } from "bun:test";
import { ActionsImpl } from "./actions.js";
import type { OutboundRequest } from "./connection_wire.js";
import {
	ActionError,
	ActionExecutionError,
	ActionTimeoutError,
	ActionValidationError,
	ErrorCodes,
	NoActionWorkerError,
	WorkerDisconnectedError,
	ZyncBaseError,
} from "./errors.js";
import { SchemaDictionary } from "./schema_dictionary.js";
import type { ActionContext, ActionForward, OkResponse } from "./types.js";

async function setupSchema(schema: SchemaDictionary): Promise<void> {
	await schema.processSchemaSync({
		version: "1.0.0",
		tables: ["users"],
		fields: [["id", "name"]],
		fieldFlags: [[3, 0]],
		actions: ["player_move", "checkout"],
		actionParams: [["direction", "seq"], ["cart_id"]],
		actionReturns: [[], ["order_id"]],
		// player_move: presence scope, async. checkout: store scope, sync.
		actionFlags: [0b10, 0b01],
	});
}

function createMockConnection(options?: {
	response?: OkResponse;
	error?: unknown;
	errorFor?: (msg: OutboundRequest) => unknown;
	ready?: boolean;
}) {
	const schema = new SchemaDictionary();
	const dispatched: OutboundRequest[] = [];
	const replies: OutboundRequest[] = [];
	const sentFrames: Uint8Array[] = [];
	let forwardHandler: ((msg: ActionForward) => void) | null = null;

	return {
		dispatchNoRetry: (msg: OutboundRequest) => {
			dispatched.push(msg);
			const error = options?.errorFor?.(msg) ?? options?.error;
			if (error) return Promise.reject(error);
			return Promise.resolve(
				options?.response ?? ({ type: "ok", id: 0 } as OkResponse),
			);
		},
		encodeOutbound: (msg: OutboundRequest) => {
			replies.push(msg);
			return new Uint8Array([0x01]);
		},
		send: (data: Uint8Array) => {
			sentFrames.push(data);
		},
		onActionForward: (handler: (msg: ActionForward) => void) => {
			forwardHandler = handler;
		},
		isSchemaReady: () => options?.ready ?? true,
		schemaDictionary: schema,
		dispatched,
		replies,
		sentFrames,
		fireForward: (msg: ActionForward) => {
			forwardHandler?.(msg);
		},
	};
}

function nextTick(): Promise<void> {
	return new Promise((resolve) => setTimeout(resolve, 0));
}

describe("ActionsImpl.call", () => {
	test("resolves undefined for async actions", async () => {
		const conn = createMockConnection();
		await setupSchema(conn.schemaDictionary);
		const actions = new ActionsImpl(conn);

		const result = await actions.call("player_move", {
			direction: "up",
			seq: 3,
		});

		expect(result).toBeUndefined();
		expect(conn.dispatched).toHaveLength(1);
		expect(conn.dispatched[0]).toMatchObject({
			type: "ActionCall",
			action_id: "player_move",
			params: { direction: "up", seq: 3 },
		});
	});

	test("resolves actionResult for sync actions and forwards timeoutMs", async () => {
		const conn = createMockConnection({
			response: {
				type: "ok",
				id: 1,
				actionResult: { order_id: "o1" },
			},
		});
		await setupSchema(conn.schemaDictionary);
		const actions = new ActionsImpl(conn);

		const result = await actions.call(
			"checkout",
			{ cart_id: "c1" },
			{ timeoutMs: 500 },
		);

		expect(result).toEqual({ order_id: "o1" });
		expect(conn.dispatched[0]).toMatchObject({
			type: "ActionCall",
			action_id: "checkout",
			timeoutMs: 500,
		});
	});

	test("maps server action errors to public classes", async () => {
		await setupSchema(new SchemaDictionary());
		const cases: Array<[string, unknown]> = [
			[ErrorCodes.NO_ACTION_WORKER, NoActionWorkerError],
			[ErrorCodes.ACTION_TIMEOUT, ActionTimeoutError],
			[ErrorCodes.WORKER_DISCONNECTED, WorkerDisconnectedError],
			[ErrorCodes.SCHEMA_VALIDATION_FAILED, ActionValidationError],
		];

		for (const [code, expected] of cases) {
			const conn = createMockConnection({
				error: new ZyncBaseError("failed", {
					code,
					category: "server",
					retryable: false,
				}),
			});
			await setupSchema(conn.schemaDictionary);
			const actions = new ActionsImpl(conn);
			await expect(
				actions.call("checkout", { cart_id: "c1" }),
			).rejects.toBeInstanceOf(expected as never);
		}
	});

	test("maps custom worker codes to ActionExecutionError", async () => {
		const conn = createMockConnection({
			error: new ZyncBaseError("too poor", {
				code: "INSUFFICIENT_FUNDS",
				category: "unknown",
				retryable: false,
			}),
		});
		await setupSchema(conn.schemaDictionary);
		const actions = new ActionsImpl(conn);

		try {
			await actions.call("checkout", { cart_id: "c1" });
			throw new Error("expected rejection");
		} catch (err) {
			expect(err).toBeInstanceOf(ActionExecutionError);
			expect((err as ActionExecutionError).code).toBe("INSUFFICIENT_FUNDS");
		}
	});

	test("rejects unknown actions locally", async () => {
		const conn = createMockConnection();
		await setupSchema(conn.schemaDictionary);
		const actions = new ActionsImpl(conn);
		await expect(actions.call("nope")).rejects.toBeInstanceOf(
			ActionValidationError,
		);
	});
});

describe("ActionsImpl.handle", () => {
	test("throws SESSION_NOT_READY before the schema is ready", async () => {
		const conn = createMockConnection({ ready: false });
		await setupSchema(conn.schemaDictionary);
		const actions = new ActionsImpl(conn);

		expect(() => actions.handle("checkout", () => ({}))).toThrow(
			/SESSION_NOT_READY|not ready/,
		);
		await expect(
			actions.call("checkout", { cart_id: "c" }),
		).rejects.toMatchObject({
			code: ErrorCodes.SESSION_NOT_READY,
		});
	});

	test("registers handlers and replies with encoded returns", async () => {
		const conn = createMockConnection();
		await setupSchema(conn.schemaDictionary);
		const actions = new ActionsImpl(conn);
		const contexts: ActionContext[] = [];

		actions.handle("checkout", (ctx, params) => {
			contexts.push(ctx);
			return { order_id: `o-${params.cart_id}` };
		});

		expect(conn.dispatched[0]).toMatchObject({
			type: "ActionRegister",
			action_ids: ["checkout"],
		});

		conn.fireForward({
			type: "ActionForward",
			execId: 42,
			userId: "user-1",
			action_id: 1,
			params: [0, "cart-9"],
			claims: { role: "member", corr: "trace-1" },
			namespace: "room:9",
		});
		await nextTick();

		// The namespace comes from the forward, not the worker's own scope.
		expect(contexts[0]).toMatchObject({
			userId: "user-1",
			namespace: "room:9",
			execId: 42,
			claims: { role: "member", corr: "trace-1" },
		});
		expect(conn.replies).toHaveLength(1);
		expect(conn.replies[0]).toMatchObject({
			type: "ActionReply",
			execId: 42,
			ok: true,
			payload: [0, "o-cart-9"],
		});
		expect(conn.sentFrames).toHaveLength(1);
	});

	test("sends worker ActionError as an error tuple", async () => {
		const conn = createMockConnection();
		await setupSchema(conn.schemaDictionary);
		const actions = new ActionsImpl(conn);

		actions.handle("checkout", () => {
			throw new ActionError("INSUFFICIENT_FUNDS", "too poor");
		});
		conn.fireForward({
			type: "ActionForward",
			execId: 7,
			userId: "user-1",
			action_id: 1,
			params: [0, "cart-1"],
			claims: {},
			namespace: "public",
		});
		await nextTick();

		expect(conn.replies[0]).toMatchObject({
			type: "ActionReply",
			execId: 7,
			ok: false,
			payload: ["INSUFFICIENT_FUNDS", "too poor"],
		});
	});

	test("hides unexpected worker exception details from callers", async () => {
		const conn = createMockConnection();
		await setupSchema(conn.schemaDictionary);
		const errors: ZyncBaseError[] = [];
		const actions = new ActionsImpl(conn, (err) => errors.push(err));

		actions.handle("checkout", () => {
			throw new Error("database password leaked");
		});
		conn.fireForward({
			type: "ActionForward",
			execId: 8,
			userId: "user-1",
			action_id: 1,
			params: [0, "cart-1"],
			claims: {},
			namespace: "public",
		});
		await nextTick();

		expect(conn.replies[0]).toMatchObject({
			type: "ActionReply",
			execId: 8,
			ok: false,
			payload: [ErrorCodes.INTERNAL_ERROR, "Action handler failed"],
		});
		expect(JSON.stringify(conn.replies[0])).not.toContain("database password");

		// The original exception stays worker-local for diagnostics.
		expect(errors).toHaveLength(1);
		expect(errors[0].message).toContain("database password leaked");
	});

	test("does not reply for async actions and reports handler errors", async () => {
		const conn = createMockConnection();
		await setupSchema(conn.schemaDictionary);
		const errors: ZyncBaseError[] = [];
		const actions = new ActionsImpl(conn, (err) => errors.push(err));
		let calls = 0;

		actions.handle("player_move", () => {
			calls += 1;
			throw new Error("boom");
		});
		conn.fireForward({
			type: "ActionForward",
			execId: 8,
			userId: "user-1",
			action_id: 0,
			params: [0, "up"],
			claims: {},
			namespace: "public",
		});
		await nextTick();

		expect(calls).toBe(1);
		expect(conn.replies).toHaveLength(0);
		expect(errors).toHaveLength(1);
	});

	test("ignores forwards for unregistered actions", async () => {
		const conn = createMockConnection();
		await setupSchema(conn.schemaDictionary);
		new ActionsImpl(conn);

		conn.fireForward({
			type: "ActionForward",
			execId: 9,
			userId: "user-1",
			action_id: 1,
			params: [0, "cart-1"],
			claims: {},
			namespace: "public",
		});
		await nextTick();

		expect(conn.replies).toHaveLength(0);
	});

	test("replayRegistrations re-sends registered handlers", async () => {
		const conn = createMockConnection();
		await setupSchema(conn.schemaDictionary);
		const actions = new ActionsImpl(conn);
		actions.handle("checkout", () => ({}));
		conn.dispatched.length = 0;

		actions.replayRegistrations();
		await nextTick();

		expect(conn.dispatched).toHaveLength(1);
		expect(conn.dispatched[0]).toMatchObject({
			type: "ActionRegister",
			action_ids: ["checkout"],
		});
	});
	test("replayRegistrations partitions store and presence batches", async () => {
		const conn = createMockConnection();
		await setupSchema(conn.schemaDictionary);
		const actions = new ActionsImpl(conn);
		await actions.handle("checkout", () => ({}));
		await actions.handle("player_move", () => {});
		conn.dispatched.length = 0;
		actions.replayRegistrations();
		await nextTick();
		expect(conn.dispatched).toHaveLength(2);
		expect(conn.dispatched).toContainEqual({
			type: "ActionRegister",
			action_ids: ["checkout"],
		});
		expect(conn.dispatched).toContainEqual({
			type: "ActionRegister",
			action_ids: ["player_move"],
		});
	});
	test("replayRegistrations(scope) replays only that bound scope", async () => {
		const conn = createMockConnection();
		await setupSchema(conn.schemaDictionary);
		const actions = new ActionsImpl(conn);
		await actions.handle("checkout", () => ({}));
		await actions.handle("player_move", () => {});
		conn.dispatched.length = 0;

		const storeReplay = actions.replayRegistrations("store");
		await storeReplay.store;
		expect(conn.dispatched).toEqual([
			{ type: "ActionRegister", action_ids: ["checkout"] },
		]);

		conn.dispatched.length = 0;
		const presenceReplay = actions.replayRegistrations("presence");
		await presenceReplay.presence;
		expect(conn.dispatched).toEqual([
			{ type: "ActionRegister", action_ids: ["player_move"] },
		]);
	});
	test("a presence registration failure does not block store replay", async () => {
		let failPresence = false;
		const presenceError = new ZyncBaseError("presence denied", {
			code: ErrorCodes.NAMESPACE_UNAUTHORIZED,
			category: "authorization",
			retryable: false,
		});
		const errors: ZyncBaseError[] = [];
		const conn = createMockConnection({
			errorFor: (msg) =>
				failPresence &&
				msg.type === "ActionRegister" &&
				msg.action_ids.includes("player_move")
					? presenceError
					: undefined,
		});
		await setupSchema(conn.schemaDictionary);
		const actions = new ActionsImpl(conn, (err) => errors.push(err));
		await actions.handle("checkout", () => ({}));
		await actions.handle("player_move", () => {});
		conn.dispatched.length = 0;
		failPresence = true;
		const replay = actions.replayRegistrations();
		await Promise.allSettled([replay.store, replay.presence]);
		expect(conn.dispatched).toHaveLength(2);
		expect(conn.dispatched).toContainEqual({
			type: "ActionRegister",
			action_ids: ["checkout"],
		});
		expect(errors.some((err) => err.code === "NAMESPACE_UNAUTHORIZED")).toBe(
			true,
		);
	});
	test("a retryable registration failure stays retryable", async () => {
		let fail = false;
		const registrationError = new ZyncBaseError("server busy", {
			code: ErrorCodes.INTERNAL_ERROR,
			category: "server",
			retryable: true,
		});
		const conn = createMockConnection({
			errorFor: (msg) =>
				fail && msg.type === "ActionRegister" ? registrationError : undefined,
		});
		await setupSchema(conn.schemaDictionary);
		const actions = new ActionsImpl(conn);
		await actions.handle("checkout", () => ({}));
		fail = true;
		const replay = actions.replayRegistrations();
		const rejected = await replay.store.then(
			() => null,
			(err: { retryable?: boolean }) => err,
		);
		expect(rejected?.retryable).toBe(true);
	});
});

describe("ActionsImpl pattern registration and drain", () => {
	function forward(execId: number, actionId: number): ActionForward {
		return {
			type: "ActionForward",
			execId,
			userId: "user-1",
			action_id: actionId,
			params: actionId === 1 ? [0, "cart-1"] : [0, "up"],
			claims: {},
			namespace: "room:a",
		};
	}

	test("handleAll sends one ActionRegister for every handler", async () => {
		const conn = createMockConnection();
		await setupSchema(conn.schemaDictionary);
		const actions = new ActionsImpl(conn);
		await actions.handleAll({ checkout: () => ({}), player_move: () => {} });
		expect(conn.dispatched).toEqual([
			{ type: "ActionRegister", action_ids: ["checkout", "player_move"] },
		]);
	});

	test("pattern registrations replay on reconnect but not on scope switches", async () => {
		const conn = createMockConnection();
		await setupSchema(conn.schemaDictionary);
		const actions = new ActionsImpl(conn);
		await actions.handleAll(
			{ checkout: () => ({}), player_move: () => {} },
			{ pattern: "room:*" },
		);
		expect(conn.dispatched).toEqual([
			{
				type: "ActionRegister",
				action_ids: ["checkout", "player_move"],
				pattern: "room:*",
			},
		]);

		conn.dispatched.length = 0;
		const scoped = actions.replayRegistrations("presence");
		await Promise.all([scoped.store, scoped.presence, scoped.patterns]);
		expect(conn.dispatched).toEqual([]);

		const full = actions.replayRegistrations();
		await Promise.all([full.store, full.presence, full.patterns]);
		expect(conn.dispatched).toEqual([
			{
				type: "ActionRegister",
				action_ids: ["checkout", "player_move"],
				pattern: "room:*",
			},
		]);
	});

	test("drain unregisters, waits for in-flight handlers, and stops replay", async () => {
		const conn = createMockConnection();
		await setupSchema(conn.schemaDictionary);
		const actions = new ActionsImpl(conn);
		let release: () => void = () => {};
		const running = new Promise<void>((resolve) => {
			release = resolve;
		});
		await actions.handle("checkout", async () => {
			await running;
			return { order_id: "o-1" };
		});
		conn.fireForward(forward(1, 1));

		let drained = false;
		const drain = actions.drain().then(() => {
			drained = true;
		});
		await nextTick();
		expect(conn.dispatched.at(-1)).toEqual({ type: "ActionUnregister" });
		expect(drained).toBe(false);

		release();
		await drain;
		expect(drained).toBe(true);
		expect(conn.replies[0]).toMatchObject({ execId: 1, ok: true });

		conn.dispatched.length = 0;
		const replay = actions.replayRegistrations();
		await Promise.all([replay.store, replay.presence, replay.patterns]);
		expect(conn.dispatched).toEqual([]);
	});

	test("drain stops waiting at its timeout", async () => {
		const conn = createMockConnection();
		await setupSchema(conn.schemaDictionary);
		const actions = new ActionsImpl(conn);
		await actions.handle("player_move", () => new Promise<void>(() => {}));
		conn.fireForward(forward(2, 0));
		await actions.drain({ timeoutMs: 5 });
		expect(conn.dispatched.at(-1)).toEqual({ type: "ActionUnregister" });
	});

	/** Holds every ActionUnregister open until `confirm()` runs. */
	function holdUnregister(conn: ReturnType<typeof createMockConnection>) {
		const send = conn.dispatchNoRetry;
		let confirm = () => {};
		conn.dispatchNoRetry = (msg) => {
			if (msg.type !== "ActionUnregister") return send(msg);
			conn.dispatched.push(msg);
			return new Promise<OkResponse>((resolve) => {
				confirm = () => resolve({ type: "ok", id: 0 } as OkResponse);
			});
		};
		return { confirm: () => confirm() };
	}

	test("a handler registered while drain waits survives it; drained ones do not", async () => {
		const conn = createMockConnection();
		await setupSchema(conn.schemaDictionary);
		const actions = new ActionsImpl(conn);
		await actions.handle("checkout", () => ({ order_id: "drained" }));
		const unregister = holdUnregister(conn);
		const drain = actions.drain();
		const registering = actions.handle("player_move", () => {});

		// Forwards sent before the unregister `ok` still reach the drained handler.
		conn.fireForward(forward(3, 1));
		await nextTick();
		expect(conn.replies).toHaveLength(1);

		unregister.confirm();
		await Promise.all([drain, registering]);
		conn.dispatched.length = 0;
		const replay = actions.replayRegistrations();
		await Promise.all([replay.store, replay.presence, replay.patterns]);
		expect(conn.dispatched).toEqual([
			{ type: "ActionRegister", action_ids: ["player_move"] },
		]);
		conn.fireForward(forward(4, 1));
		await nextTick();
		expect(conn.replies).toHaveLength(1);
	});

	test("a refused unregister on a live connection keeps the handlers and rejects", async () => {
		const conn = createMockConnection({
			errorFor: (msg) =>
				msg.type === "ActionUnregister"
					? new ZyncBaseError("slow down", {
							code: ErrorCodes.RATE_LIMITED,
							category: "rate_limit",
							retryable: true,
						})
					: undefined,
		});
		await setupSchema(conn.schemaDictionary);
		const actions = new ActionsImpl(conn);
		await actions.handle("checkout", () => ({ order_id: "kept" }));

		await expect(actions.drain()).rejects.toMatchObject({
			code: ErrorCodes.RATE_LIMITED,
		});
		conn.fireForward(forward(9, 1));
		await nextTick();
		expect(conn.replies).toMatchObject([{ execId: 9, payload: [0, "kept"] }]);
	});

	test("overlapping drains and registrations run one at a time", async () => {
		const conn = createMockConnection();
		await setupSchema(conn.schemaDictionary);
		const actions = new ActionsImpl(conn);
		await actions.handle("checkout", () => ({ order_id: "old" }));
		const unregister = holdUnregister(conn);
		const unregisters = () =>
			conn.dispatched.filter((msg) => msg.type === "ActionUnregister").length;
		const first = actions.drain();
		const registering = actions.handle("checkout", () => ({
			order_id: "new",
		}));
		const second = actions.drain();
		await nextTick();
		expect(unregisters()).toBe(1);
		expect(conn.dispatched.at(-1)).toEqual({ type: "ActionUnregister" });

		conn.fireForward(forward(7, 1));
		await nextTick();
		unregister.confirm();
		await Promise.all([first, registering]);
		await nextTick();
		expect(unregisters()).toBe(2);
		conn.fireForward(forward(8, 1));
		await nextTick();
		unregister.confirm();
		await second;
		expect(conn.replies).toMatchObject([
			{ execId: 7, payload: [0, "old"] },
			{ execId: 8, payload: [0, "new"] },
		]);
	});

	test("a failed registration does not remove a concurrent one for the same target", async () => {
		let failures = 1;
		const conn = createMockConnection({
			errorFor: (msg) =>
				msg.type === "ActionRegister" && failures-- > 0
					? new ZyncBaseError("busy", {
							code: ErrorCodes.INVALID_MESSAGE_FORMAT,
							category: "validation",
							retryable: false,
						})
					: undefined,
		});
		await setupSchema(conn.schemaDictionary);
		const actions = new ActionsImpl(conn);
		const handler = () => ({});
		const failed = actions.handle("checkout", handler, { pattern: "room:*" });
		const succeeded = actions.handle("checkout", handler, {
			pattern: "room:*",
		});
		await expect(failed).rejects.toMatchObject({
			code: ErrorCodes.INVALID_MESSAGE_FORMAT,
		});
		await succeeded;

		conn.dispatched.length = 0;
		const replay = actions.replayRegistrations();
		await Promise.all([replay.store, replay.presence, replay.patterns]);
		expect(conn.dispatched).toEqual([
			{ type: "ActionRegister", action_ids: ["checkout"], pattern: "room:*" },
		]);
	});

	test("a different handler for an action registered under another target is rejected", async () => {
		const conn = createMockConnection();
		await setupSchema(conn.schemaDictionary);
		const actions = new ActionsImpl(conn);
		const handler = () => ({});
		await actions.handle("checkout", handler, { pattern: "room:*" });

		await expect(
			actions.handle("checkout", () => ({}), { pattern: "lobby:*" }),
		).rejects.toBeInstanceOf(ActionValidationError);
		await expect(actions.handle("checkout", () => ({}))).rejects.toBeInstanceOf(
			ActionValidationError,
		);
		// The same handler may serve more targets, and the only target may be replaced.
		await actions.handle("checkout", handler, { pattern: "lobby:*" });
		await actions.handle("player_move", () => {});
		await actions.handle("player_move", () => {});
	});

	test("re-registering after drain does not resurrect drained handlers on replay", async () => {
		const conn = createMockConnection();
		await setupSchema(conn.schemaDictionary);
		const actions = new ActionsImpl(conn);
		await actions.handle("checkout", () => ({}));
		await actions.drain();
		await actions.handle("player_move", () => {});

		conn.dispatched.length = 0;
		const replay = actions.replayRegistrations();
		await Promise.all([replay.store, replay.presence, replay.patterns]);
		expect(conn.dispatched).toEqual([
			{ type: "ActionRegister", action_ids: ["player_move"] },
		]);
	});

	test("registering one action under two patterns replays both", async () => {
		const conn = createMockConnection();
		await setupSchema(conn.schemaDictionary);
		const actions = new ActionsImpl(conn);
		const handler = () => ({});
		await actions.handle("checkout", handler, { pattern: "room:*" });
		await actions.handle("checkout", handler, { pattern: "lobby:*" });

		conn.dispatched.length = 0;
		const replay = actions.replayRegistrations();
		await Promise.all([replay.store, replay.presence, replay.patterns]);
		expect(conn.dispatched).toEqual([
			{
				type: "ActionRegister",
				action_ids: ["checkout"],
				pattern: "room:*",
			},
			{
				type: "ActionRegister",
				action_ids: ["checkout"],
				pattern: "lobby:*",
			},
		]);
	});

	test("rejected registration is rolled back so reconnect does not replay it", async () => {
		let failPattern: string | undefined = "lobby:*";
		const conn = createMockConnection({
			errorFor: (msg) =>
				msg.type === "ActionRegister" && msg.pattern === failPattern
					? new ZyncBaseError("bad pattern", {
							code: ErrorCodes.INVALID_MESSAGE_FORMAT,
							category: "validation",
							retryable: false,
						})
					: undefined,
		});
		await setupSchema(conn.schemaDictionary);
		const actions = new ActionsImpl(conn);
		const first = () => ({ order_id: "room" });
		await actions.handle("checkout", first, { pattern: "room:*" });
		await expect(
			actions.handle("checkout", first, { pattern: "lobby:*" }),
		).rejects.toMatchObject({ code: ErrorCodes.INVALID_MESSAGE_FORMAT });
		await expect(
			actions.handle("player_move", () => {}, { pattern: "lobby:*" }),
		).rejects.toMatchObject({ code: ErrorCodes.INVALID_MESSAGE_FORMAT });

		failPattern = undefined;
		conn.dispatched.length = 0;
		const replay = actions.replayRegistrations();
		await Promise.all([replay.store, replay.presence, replay.patterns]);
		expect(conn.dispatched).toEqual([
			{
				type: "ActionRegister",
				action_ids: ["checkout"],
				pattern: "room:*",
			},
		]);
		conn.fireForward(forward(11, 1));
		await nextTick();
		expect(conn.replies[0]).toMatchObject({
			execId: 11,
			ok: true,
			payload: [0, "room"],
		});
	});

	test("RESOURCE_EXHAUSTED from ActionRegister is not wrapped as ActionExecutionError", async () => {
		const conn = createMockConnection({
			errorFor: (msg) =>
				msg.type === "ActionRegister"
					? new ZyncBaseError("limit", {
							code: ErrorCodes.RESOURCE_EXHAUSTED,
							category: "server",
							retryable: false,
						})
					: undefined,
		});
		await setupSchema(conn.schemaDictionary);
		const actions = new ActionsImpl(conn);
		const err = await actions
			.handle("checkout", () => ({}), { pattern: "room:*" })
			.then(
				() => null,
				(reason: unknown) => reason,
			);
		expect(err).toBeInstanceOf(ZyncBaseError);
		expect(err).not.toBeInstanceOf(ActionExecutionError);
		expect((err as ZyncBaseError).code).toBe(ErrorCodes.RESOURCE_EXHAUSTED);
	});
});
