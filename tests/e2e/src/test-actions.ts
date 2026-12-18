import {
	type ActionDispatcher,
	createActionDispatcher,
	createActionWorker,
	serviceAuth,
} from "@zyncbase/backend";
import {
	ActionError,
	ActionExecutionError,
	ActionValidationError,
	createClient,
	NoActionWorkerError,
	type ZyncBaseClient,
	ZyncBaseError,
} from "@zyncbase/client";
import { eventually } from "@zyncbase/testing";
import { createTestJwt, E2E_SERVICE_SECRET } from "./harness";

function assert(condition: unknown, message: string): asserts condition {
	if (!condition) throw new Error(message);
}

function sleep(ms: number): Promise<void> {
	return new Promise((resolve) => setTimeout(resolve, ms));
}

async function expectReject(
	promise: Promise<unknown>,
	message: string,
): Promise<unknown> {
	try {
		await promise;
	} catch (err) {
		return err;
	}
	throw new Error(message);
}

function serviceAuthFor(sub: string) {
	return serviceAuth({ secret: E2E_SERVICE_SECRET, sub });
}

/** Order ids are `<dispatcher>:<namespace>:<cart>`; returns the dispatcher name. */
function servedBy(result: unknown): string {
	const orderId = (result as { order_id?: string })?.order_id ?? "";
	return orderId.split(":")[0] ?? "";
}

interface TestDispatcher {
	name: string;
	client: ZyncBaseClient;
	dispatcher: ActionDispatcher;
}

/**
 * A `room:*` dispatcher whose entries answer checkout with
 * `<name>:<ctx.namespace>:<cart_id>`; cart `slow` takes 300ms.
 */
async function startDispatcher(
	url: string,
	name: string,
	slowStarted: Set<string>,
): Promise<TestDispatcher> {
	const auth = serviceAuthFor(`service:${name}`);
	const client = createClient({ url, auth, storeNamespace: null });
	await client.connect();
	const dispatcher = await createActionDispatcher({
		client,
		pattern: "room:*",
		actions: ["checkout"],
		sweepIntervalMs: 0,
		start: async (namespace) => {
			if (namespace === "room:refused") throw new Error("refused room");
			const entry = createClient({ url, auth, storeNamespace: namespace });
			try {
				await entry.connect();
			} catch (error) {
				entry.disconnect();
				throw error;
			}
			return {
				client: entry,
				handlers: {
					checkout: async (ctx, params) => {
						if (params.cart_id === "slow") {
							slowStarted.add(ctx.namespace);
							await sleep(300);
						}
						return { order_id: `${name}:${ctx.namespace}:${params.cart_id}` };
					},
				},
			};
		},
	});
	return { name, client, dispatcher };
}

/** Exact workers, service-only registration, and draining stop in `public`. */
async function runExactWorker(url: string, jwtSecret: string): Promise<void> {
	const caller = createClient({
		url,
		auth: {
			token: createTestJwt(jwtSecret, "actions-caller", {
				role: "member",
				corr: "trace-42",
				tenant: "acme",
			}),
		},
	});
	const worker = await createActionWorker({
		url,
		auth: serviceAuthFor("service:actions-worker"),
	});

	try {
		await caller.connect();

		// 1. No worker registered yet → NO_ACTION_WORKER.
		const noWorker = await expectReject(
			caller.actions.call("checkout", { cart_id: "c1" }),
			"expected NO_ACTION_WORKER before any worker registers",
		);
		assert(
			noWorker instanceof NoActionWorkerError,
			`expected NoActionWorkerError, got ${String(noWorker)}`,
		);

		// 2. Only service sessions may register handlers.
		const userRegister = await expectReject(
			caller.actions.handle("checkout", () => ({ order_id: "user" })),
			"expected a user session registration to be denied",
		);
		assert(
			userRegister instanceof ZyncBaseError &&
				userRegister.code === "PERMISSION_DENIED",
			`expected PERMISSION_DENIED for user registration, got ${String(userRegister)}`,
		);

		// 3. A service worker registers both scopes with one call each.
		const contexts: Array<{
			userId: string;
			namespace: string;
			execId: number;
			claims: Record<string, unknown>;
		}> = [];
		const moves: Array<Record<string, unknown>> = [];
		let slowStarted = false;
		let slowFinished = false;
		await worker.register({
			checkout: async (ctx, params) => {
				contexts.push(ctx);
				if (params.cart_id === "empty") {
					throw new ActionError("EMPTY_CART", "cart is empty");
				}
				if (params.cart_id === "slow") {
					slowStarted = true;
					await sleep(300);
					slowFinished = true;
				}
				return { order_id: `order-${params.cart_id}` };
			},
			player_move: (_ctx, params) => {
				moves.push(params);
			},
		});

		// 4. Sync action round-trip with typed returns.
		const result = (await caller.actions.call("checkout", {
			cart_id: "c1",
		})) as { order_id?: string };
		assert(
			result?.order_id === "order-c1",
			`unexpected sync result ${JSON.stringify(result)}`,
		);
		const [first] = contexts;
		assert(first, "worker handler was not invoked");
		assert(first.execId > 0, `expected positive execId, got ${first.execId}`);
		assert(
			first.namespace === "public",
			`unexpected namespace ${first.namespace}`,
		);
		assert(
			typeof first.userId === "string" && first.userId.length > 0,
			"expected a resolved userId in ActionContext",
		);

		// Projected session claims (schema `claims: ["role","corr","tenant_id"]`).
		assert(
			first.claims.role === "member",
			`expected role=member in claims, got ${JSON.stringify(first.claims)}`,
		);
		assert(
			first.claims.corr === "trace-42",
			`expected corr=trace-42 in claims, got ${JSON.stringify(first.claims)}`,
		);
		// Declared in schema but absent from the caller's session → omitted.
		assert(
			!("tenant_id" in first.claims),
			"declared-but-absent claim must be omitted, not null",
		);
		// Mapped into $session but not declared in the action → not projected.
		assert(
			!("tenant" in first.claims),
			"undeclared session claim must not be projected",
		);

		// 5. Worker application error surfaces as ActionExecutionError.
		const execErr = await expectReject(
			caller.actions.call("checkout", { cart_id: "empty" }),
			"expected worker ActionError",
		);
		assert(
			execErr instanceof ActionExecutionError && execErr.code === "EMPTY_CART",
			`expected ActionExecutionError EMPTY_CART, got ${String(execErr)}`,
		);

		// 6. Input params validation.
		const validationErr = await expectReject(
			caller.actions.call("checkout", {}),
			"expected params validation failure",
		);
		assert(
			validationErr instanceof ActionValidationError,
			`expected ActionValidationError, got ${String(validationErr)}`,
		);

		// 7. Async fire-and-forget resolves on admission and delivers to the worker.
		const asyncResult = await caller.actions.call("player_move", {
			direction: "up",
			seq: 1,
		});
		assert(
			asyncResult === undefined,
			`async action should resolve undefined, got ${JSON.stringify(asyncResult)}`,
		);
		await eventually(
			"worker to receive the async action",
			() => moves.length === 1,
			2000,
		);
		assert(
			moves[0]?.direction === "up",
			`unexpected async params ${JSON.stringify(moves[0])}`,
		);

		// 8. Invoke authorization denial stays PERMISSION_DENIED.
		const denied = await expectReject(
			caller.actions.call("locked", {}),
			"expected invoke denial",
		);
		assert(
			denied instanceof ZyncBaseError && denied.code === "PERMISSION_DENIED",
			`expected PERMISSION_DENIED, got ${String(denied)}`,
		);

		// 9. stop() unregisters, lets the in-flight call finish, then disconnects.
		const slow = caller.actions.call("checkout", { cart_id: "slow" });
		await eventually("slow handler to start", () => slowStarted, 2000);
		const [slowResult] = await Promise.all([
			slow,
			worker.stop(),
			worker.stop().then(() => {
				assert(
					slowFinished,
					"concurrent stop() resolved before drain finished",
				);
			}),
		]);
		assert(
			(slowResult as { order_id?: string })?.order_id === "order-slow",
			`in-flight call lost on stop: ${JSON.stringify(slowResult)}`,
		);
		const afterStop = await expectReject(
			caller.actions.call("checkout", { cart_id: "c2" }),
			"expected NO_ACTION_WORKER after the worker stopped",
		);
		assert(
			afterStop instanceof NoActionWorkerError,
			`expected NoActionWorkerError after stop, got ${String(afterStop)}`,
		);
	} finally {
		await worker.stop();
		caller.disconnect();
	}
}

/** Pattern dispatchers: cold start, exact precedence, affinity, draining stop. */
async function runDispatchers(url: string, jwtSecret: string): Promise<void> {
	const caller = createClient({
		url,
		auth: { token: createTestJwt(jwtSecret, "room-caller", {}) },
		storeNamespace: "room:a",
	});
	const slowStarted = new Set<string>();
	const dispatchers: TestDispatcher[] = [];
	const checkout = async (namespace: string, cart: string) => {
		await caller.setStoreNamespace(namespace);
		return await caller.actions.call("checkout", { cart_id: cart });
	};

	try {
		await caller.connect();
		const a = await startDispatcher(url, "A", slowStarted);
		dispatchers.push(a);

		// 1. A cold namespace starts an entry that sees the caller's namespace.
		const cold = await checkout("room:a", "x");
		assert(
			(cold as { order_id?: string })?.order_id === "A:room:a:x",
			`unexpected cold-start result ${JSON.stringify(cold)}`,
		);
		assert(a.dispatcher.size === 1, "expected one dispatcher entry");

		// A namespace the dispatcher refuses to start reaches the caller as no worker.
		const refused = await expectReject(
			checkout("room:refused", "x"),
			"expected NO_ACTION_WORKER for a refused namespace",
		);
		assert(
			refused instanceof NoActionWorkerError,
			`expected NoActionWorkerError for a refused start, got ${String(refused)}`,
		);

		// 2. An exact registration beats the pattern until it unregisters.
		const exact = await createActionWorker({
			url,
			auth: serviceAuthFor("service:room-b"),
			storeNamespace: "room:b",
		});
		try {
			await exact.register({ checkout: () => ({ order_id: "exact" }) });
			const exactResult = await checkout("room:b", "y");
			assert(
				(exactResult as { order_id?: string })?.order_id === "exact",
				`exact worker did not win: ${JSON.stringify(exactResult)}`,
			);
		} finally {
			await exact.stop();
		}
		const fallback = await checkout("room:b", "y");
		assert(
			servedBy(fallback) === "A",
			`dispatcher did not take over: ${JSON.stringify(fallback)}`,
		);

		// 3. Two dispatchers split namespaces, and each namespace stays on one.
		const b = await startDispatcher(url, "B", slowStarted);
		dispatchers.push(b);
		const owner = new Map<string, string>();
		for (let i = 0; i < 16; i++) {
			const namespace = `room:n${i}`;
			const firstBy = servedBy(await checkout(namespace, "1"));
			const secondBy = servedBy(await checkout(namespace, "2"));
			assert(
				firstBy === secondBy,
				`${namespace} moved from ${firstBy} to ${secondBy}`,
			);
			owner.set(namespace, firstBy);
		}
		const owners = new Set(owner.values());
		assert(
			owners.has("A") && owners.has("B"),
			`expected both dispatchers to own namespaces, got ${[...owners]}`,
		);

		// 4. Stopping a dispatcher finishes its in-flight call, then the other takes over.
		const onA = [...owner].find(([, by]) => by === "A")?.[0];
		assert(onA, "expected a namespace owned by A");
		const slow = checkout(onA, "slow");
		await eventually("slow dispatcher call to start", () =>
			slowStarted.has(onA),
		);
		const [slowResult] = await Promise.all([slow, a.dispatcher.stop()]);
		assert(
			(slowResult as { order_id?: string })?.order_id === `A:${onA}:slow`,
			`in-flight dispatcher call lost on stop: ${JSON.stringify(slowResult)}`,
		);
		const remaining: number = a.dispatcher.size;
		assert(remaining === 0, "stopped dispatcher kept entries");
		const takeover = await checkout(onA, "3");
		assert(
			servedBy(takeover) === "B",
			`expected B to take over ${onA}, got ${JSON.stringify(takeover)}`,
		);

		// 5. With every dispatcher stopped the namespace has no worker.
		await b.dispatcher.stop();
		const none = await expectReject(
			checkout(onA, "4"),
			"expected NO_ACTION_WORKER after both dispatchers stopped",
		);
		assert(
			none instanceof NoActionWorkerError,
			`expected NoActionWorkerError, got ${String(none)}`,
		);
	} finally {
		for (const { dispatcher, client } of dispatchers) {
			await dispatcher.stop();
			client.disconnect();
		}
		caller.disconnect();
	}
}

export async function run(port: number, jwtSecret: string): Promise<void> {
	const url = `ws://127.0.0.1:${port}`;
	await runExactWorker(url, jwtSecret);
	await runDispatchers(url, jwtSecret);
}
