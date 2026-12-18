import { describe, expect, test } from "bun:test";
import type {
	ActionContext,
	ActionHandler,
	ActionRegisterOptions,
	ZyncBaseClient,
} from "@zyncbase/client";
import { createActionDispatcher, type DispatcherEntry } from "./dispatcher";

type DisconnectListener = (detail: { retryable: boolean }) => void;

function fakeClient(log: string[], name: string) {
	const state = {
		handlers: {} as Record<string, ActionHandler>,
		options: undefined as ActionRegisterOptions | undefined,
		listeners: [] as DisconnectListener[],
	};
	const emit = (retryable: boolean) => {
		for (const listener of state.listeners) listener({ retryable });
	};
	const client = {
		actions: {
			async handleAll(
				handlers: Record<string, ActionHandler>,
				options: ActionRegisterOptions,
			) {
				state.handlers = handlers;
				state.options = options;
			},
			async drain() {
				log.push(`${name}:drain`);
			},
		},
		on(event: string, listener: DisconnectListener) {
			if (event === "disconnected") state.listeners.push(listener);
		},
		disconnect() {
			log.push(`${name}:disconnect`);
			emit(false);
		},
	} as unknown as ZyncBaseClient;
	return { client, state, emit };
}

function ctx(namespace: string): ActionContext {
	return { userId: "user", namespace, execId: 1, claims: {} };
}

async function tick(ms = 5): Promise<void> {
	await Bun.sleep(ms);
}

/** A dispatcher whose entries answer `echo` with the caller's namespace. */
async function setup(
	overrides: {
		start?: (namespace: string) => Promise<DispatcherEntry>;
		onError?: (error: unknown, namespace: string) => void;
	} = {},
) {
	const log: string[] = [];
	const root = fakeClient(log, "root");
	const starts: string[] = [];
	const entries: ReturnType<typeof fakeClient>[] = [];
	const dispatcher = await createActionDispatcher({
		client: root.client,
		pattern: "room:*",
		actions: ["echo"],
		idleMs: 0,
		sweepIntervalMs: 0,
		onError: overrides.onError,
		start:
			overrides.start ??
			(async (namespace) => {
				starts.push(namespace);
				const entry = fakeClient(log, namespace);
				entries.push(entry);
				return {
					client: entry.client,
					handlers: {
						echo: async (c: ActionContext) => ({ namespace: c.namespace }),
					},
					stop: () => {
						log.push(`${namespace}:stop`);
					},
				};
			}),
	});
	const call = (namespace: string, action = "echo") => {
		const handler = root.state.handlers[action];
		if (!handler) throw new Error(`${action} not registered`);
		return Promise.resolve(handler(ctx(namespace), {}));
	};
	return { dispatcher, root, starts, entries, log, call };
}

describe("createActionDispatcher", () => {
	test("registers the actions for the pattern with one call", async () => {
		const { dispatcher, root } = await setup();
		expect(Object.keys(root.state.handlers)).toEqual(["echo"]);
		expect(root.state.options).toEqual({ pattern: "room:*" });
		await dispatcher.stop();
	});

	test("starts one entry per namespace and routes calls to it", async () => {
		const { dispatcher, starts, call } = await setup();
		const [a1, a2, b] = await Promise.all([
			call("room:a"),
			call("room:a"),
			call("room:b"),
		]);
		expect(a1).toEqual({ namespace: "room:a" });
		expect(a2).toEqual(a1);
		expect(b).toEqual({ namespace: "room:b" });
		expect(starts).toEqual(["room:a", "room:b"]);
		expect(dispatcher.size).toBe(2);
		await dispatcher.stop();
	});

	test("a failed start fails the call with NO_ACTION_WORKER and reports it", async () => {
		const reported: [unknown, string][] = [];
		const boom = new Error("invalid room");
		const { dispatcher, call } = await setup({
			start: async () => {
				throw boom;
			},
			onError: (error, namespace) => reported.push([error, namespace]),
		});
		await expect(call("room:x")).rejects.toMatchObject({
			code: "NO_ACTION_WORKER",
		});
		expect(reported).toEqual([[boom, "room:x"]]);
		expect(dispatcher.size).toBe(0);
		await dispatcher.stop();
	});

	test("an entry without the handler fails with NO_ACTION_WORKER", async () => {
		const log: string[] = [];
		const { dispatcher, call } = await setup({
			start: async (namespace) => ({
				client: fakeClient(log, namespace).client,
				handlers: {},
			}),
		});
		await expect(call("room:a")).rejects.toMatchObject({
			code: "NO_ACTION_WORKER",
		});
		await dispatcher.stop();
	});

	test("a namespace with a call in flight is not evicted", async () => {
		let release = () => {};
		const gate = new Promise<void>((resolveGate) => {
			release = resolveGate;
		});
		const log: string[] = [];
		const { dispatcher, call } = await setup({
			start: async (namespace) => ({
				client: fakeClient(log, namespace).client,
				handlers: {
					echo: async () => {
						await gate;
						return {};
					},
				},
			}),
		});
		const pending = call("room:a");
		await tick();
		await dispatcher.sweep();
		expect(dispatcher.size).toBe(1);

		release();
		await pending;
		await dispatcher.sweep();
		expect(dispatcher.size).toBe(0);
		expect(log).toEqual(["room:a:disconnect"]);
		await dispatcher.stop();
	});

	test("an entry whose client stops reconnecting is stopped and replaced", async () => {
		const { dispatcher, starts, entries, log, call } = await setup();
		await call("room:a");
		entries[0]?.emit(true);
		await tick();
		expect(dispatcher.size).toBe(1);

		entries[0]?.emit(false);
		await tick();
		expect(dispatcher.size).toBe(0);
		expect(log).toContain("room:a:stop");

		await call("room:a");
		expect(starts).toEqual(["room:a", "room:a"]);
		await dispatcher.stop();
	});

	test("stop drains the dispatcher before stopping entries", async () => {
		const { dispatcher, log, call } = await setup();
		await call("room:a");
		await Promise.all([dispatcher.stop(), dispatcher.stop()]);
		expect(log).toEqual(["root:drain", "room:a:stop", "room:a:disconnect"]);
	});

	test("drops an entry whose client was already disconnected before start returned", async () => {
		const log: string[] = [];
		let count = 0;
		const { dispatcher, call } = await setup({
			start: async (namespace) => {
				count++;
				const entry = fakeClient(log, `${namespace}#${count}`);
				if (count === 1) {
					(entry.client as unknown as { status: string }).status =
						"disconnected";
				}
				return {
					client: entry.client,
					handlers: {
						echo: async () => ({ count }),
					},
					stop: () => {
						log.push(`${namespace}#${count}:stop`);
					},
				};
			},
		});
		expect(await call("room:a")).toEqual({ count: 1 });
		await tick();
		expect(dispatcher.size).toBe(0);
		expect(await call("room:a")).toEqual({ count: 2 });
		await dispatcher.stop();
	});
});
