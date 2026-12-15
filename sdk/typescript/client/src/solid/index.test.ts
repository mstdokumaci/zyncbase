import { GlobalRegistrator } from "@happy-dom/global-registrator";

GlobalRegistrator.register();

import { afterAll, afterEach, describe, expect, mock, test } from "bun:test";
import { dirname, join } from "node:path";
import { pathToFileURL } from "node:url";

// Bun's test resolver has no "browser" condition, so solid-js and
// @solidjs/web resolve to their server builds. Redirect both to the browser
// builds so the bindings and the renderer share one client copy. Solid 2
// stages signal writes, so tests call `flush()` after driving callbacks.
mock.module("solid-js", async () => {
	const pkgDir = dirname(
		Bun.resolveSync("solid-js/package.json", import.meta.dir),
	);
	return import(pathToFileURL(join(pkgDir, "dist/solid.js")).href);
});
mock.module("@solidjs/web", async () => {
	const resolved = Bun.resolveSync("@solidjs/web", import.meta.dir);
	return import(pathToFileURL(join(dirname(resolved), "web.js")).href);
});

const { createComponent, createRoot, createSignal, createStore, flush } =
	await import("solid-js");
const {
	createAction,
	createListen,
	createPresence,
	createQuery,
	createSyncStatus,
	createZyncBaseSolid,
	useClient,
	ZyncBaseProvider,
} = await import("./index.js");
const { render } = await import("@solidjs/web");

import type { ZyncBaseClient } from "../client.js";
import { ZyncBaseError } from "../errors.js";

// ─── Mocks (mirrors src/react/hooks.test.ts) ─────────────────────────────────

type QueryCallback = (
	rows: unknown[],
	meta: { pending: ReadonlySet<string> },
) => void;
type ListenCallback = (value: unknown, meta: { pending: boolean }) => void;

type HandleControls = { onError?: (error: ZyncBaseError) => void };

class FakeHandle {
	disposed = false;
	constructor(private readonly controls: HandleControls | undefined) {}
	fail(error: ZyncBaseError) {
		if (this.disposed) return;
		this.disposed = true;
		this.controls?.onError?.(error);
	}
}

class FakeSubscription extends FakeHandle {
	unsubscribed = 0;
	constructor(
		private readonly callback: QueryCallback,
		controls?: HandleControls,
	) {
		super(controls);
	}
	unsubscribe = () => {
		this.unsubscribed += 1;
		this.disposed = true;
	};
	push(rows: unknown[], pending: ReadonlySet<string> = new Set()) {
		if (!this.disposed) this.callback(rows, { pending });
	}
}

class FakeListener extends FakeHandle {
	unlistened = 0;
	constructor(
		private readonly callback: ListenCallback,
		controls?: HandleControls,
	) {
		super(controls);
	}
	unlisten = () => {
		this.unlistened += 1;
		this.disposed = true;
	};
	push(value: unknown, pending = false) {
		if (!this.disposed) this.callback(value, { pending });
	}
}

type FakeLayer = { initial: unknown; sets: unknown[]; disposed: boolean };

function makeClient(initial: { status?: string; synced?: boolean } = {}) {
	const querySubs: FakeSubscription[] = [];
	const listenSubs: Array<{ path: string; listener: FakeListener }> = [];
	const presenceListeners: Array<(entries: unknown[]) => void> = [];
	const presenceState = new Map<string, unknown>();
	const layers: FakeLayer[] = [];
	const actionCalls: Array<{
		name: string;
		params?: unknown;
		options?: unknown;
		receiver: unknown;
	}> = [];
	const eventListeners = new Map<string, Set<(...args: unknown[]) => void>>();

	let presenceUnsubscribes = 0;
	let actionImpl: (name: string, params?: unknown) => Promise<unknown> =
		async () => ({ ok: true });

	const client = {
		syncStatus: {
			status: initial.status ?? "disconnected",
			synced: initial.synced ?? false,
		},
		store: {
			subscribe: (
				_collection: string,
				_options: unknown,
				callback: QueryCallback,
				controls?: HandleControls,
			) => {
				const subscription = new FakeSubscription(callback, controls);
				querySubs.push(subscription);
				return subscription;
			},
			listen: (
				path: string,
				callback: ListenCallback,
				controls?: HandleControls,
			) => {
				const listener = new FakeListener(callback, controls);
				listenSubs.push({ path, listener });
				return listener;
			},
		},
		presence: {
			localUserId: "me",
			get: (userId: string) => presenceState.get(userId),
			subscribe: async (callback: (entries: unknown[]) => void) => {
				presenceListeners.push(callback);
				return async () => {
					presenceUnsubscribes += 1;
				};
			},
			layer: (data?: unknown) => {
				const layer: FakeLayer = { initial: data, sets: [], disposed: false };
				layers.push(layer);
				return {
					set: (next: unknown) => layer.sets.push(next),
					dispose: () => {
						layer.disposed = true;
					},
				};
			},
		},
		actions: {
			marker: "actions-receiver",
			call(name: string, params?: unknown, options?: unknown) {
				actionCalls.push({ name, params, options, receiver: this.marker });
				return actionImpl(name, params);
			},
		},
		on: (event: string, callback: (...args: unknown[]) => void) => {
			let set = eventListeners.get(event);
			if (set === undefined) {
				set = new Set();
				eventListeners.set(event, set);
			}
			set.add(callback);
		},
		off: (event: string, callback: (...args: unknown[]) => void) => {
			eventListeners.get(event)?.delete(callback);
		},
		emit: (event: string, ...args: unknown[]) => {
			if (event === "syncStatus") {
				client.syncStatus = args[0] as typeof client.syncStatus;
			}
			for (const callback of eventListeners.get(event) ?? []) {
				callback(...args);
			}
		},
	};

	return {
		client: client as unknown as ZyncBaseClient,
		querySubs,
		listenSubs,
		presenceListeners,
		presenceState,
		layers,
		actionCalls,
		eventListeners,
		getPresenceUnsubscribes: () => presenceUnsubscribes,
		setActionImpl: (impl: typeof actionImpl) => {
			actionImpl = impl;
		},
	};
}

function failure(code: string): ZyncBaseError {
	return new ZyncBaseError(code, {
		code,
		category: "authorization",
		retryable: false,
	});
}

// ─── Harness ─────────────────────────────────────────────────────────────────

const mounted: Array<() => void> = [];

function mount(
	client: ZyncBaseClient,
	probe: () => void,
	Provider: typeof ZyncBaseProvider = ZyncBaseProvider,
) {
	const host = document.createElement("div");
	document.body.appendChild(host);
	const dispose = render(
		() =>
			createComponent(Provider, {
				client,
				get children() {
					probe();
					return null;
				},
			}),
		host,
	);
	flush();
	mounted.push(() => {
		dispose();
		host.remove();
	});
	return dispose;
}

afterEach(() => {
	while (mounted.length > 0) mounted.pop()?.();
	flush();
});

afterAll(() => {
	GlobalRegistrator.unregister();
});

// ─── Provider ────────────────────────────────────────────────────────────────

describe("provider", () => {
	test("bindings throw a descriptive error outside the provider", () => {
		expect(() => {
			createRoot(() => {
				useClient();
			});
		}).toThrow(/inside <ZyncBaseProvider/);
	});

	test("factory returns the same binding names", () => {
		const bindings = createZyncBaseSolid();
		expect(Object.keys(bindings).sort()).toEqual([
			"ZyncBaseProvider",
			"createAction",
			"createListen",
			"createPresence",
			"createQuery",
			"createSyncStatus",
			"useClient",
		]);
	});

	test("factory provider shares context with the default bindings", () => {
		const fake = makeClient();
		const factory = createZyncBaseSolid();
		let seen: unknown;
		let viaDefault: unknown;
		mount(
			fake.client,
			() => {
				seen = factory.useClient();
				// The default `createSyncStatus` reads the same shared context:
				// it would throw here if the factory provider used its own.
				viaDefault = createSyncStatus()();
			},
			factory.ZyncBaseProvider,
		);
		expect(seen).toBe(fake.client);
		expect(viaDefault).toEqual({ status: "disconnected", synced: false });
	});

	test("onError forwards client errors while mounted, then stops", () => {
		const fake = makeClient();
		const errors: ZyncBaseError[] = [];
		const dispose = mount(fake.client, () => {}, ZyncBaseProvider);
		// Re-mount with an onError handler through props.
		dispose();
		mounted.pop();
		const host = document.createElement("div");
		document.body.appendChild(host);
		const dispose2 = render(
			() =>
				createComponent(ZyncBaseProvider, {
					client: fake.client,
					onError: (error: ZyncBaseError) => errors.push(error),
					children: null,
				}),
			host,
		);
		flush();
		mounted.push(() => {
			dispose2();
			host.remove();
		});
		const boom = failure("E_TEST");
		fake.client.emit("error", boom);
		expect(errors).toEqual([boom]);
		dispose2();
		fake.client.emit("error", boom);
		expect(errors).toEqual([boom]);
	});
});

// ─── createQuery ─────────────────────────────────────────────────────────────

describe("createQuery", () => {
	test("triad transitions from loading to snapshot", () => {
		const fake = makeClient();
		let query!: ReturnType<typeof createQuery>;
		mount(fake.client, () => {
			query = createQuery("pages" as never, () => ({}));
		});
		expect(query().isLoading).toBe(true);
		expect(query().data).toEqual([]);
		fake.querySubs[0]?.push([{ id: "1" }], new Set(["1"]));
		flush();
		expect(query().isLoading).toBe(false);
		expect(query().data).toEqual([{ id: "1" }]);
		expect(query().pending).toEqual(new Set(["1"]));
		expect(query().error).toBeNull();
	});

	test("undefined options register nothing; enabling loads; disabling resets", () => {
		const fake = makeClient();
		const [options, setOptions] = createSignal<unknown>(undefined);
		let query!: ReturnType<typeof createQuery>;
		mount(fake.client, () => {
			query = createQuery("pages" as never, () => options() as never);
		});
		expect(fake.querySubs.length).toBe(0);
		expect(query().isLoading).toBe(false);

		setOptions({});
		flush();
		expect(fake.querySubs.length).toBe(1);
		expect(query().isLoading).toBe(true);
		fake.querySubs[0]?.push([{ id: "1" }]);
		flush();
		expect(query().data).toEqual([{ id: "1" }]);

		setOptions(undefined);
		flush();
		expect(fake.querySubs[0]?.unsubscribed).toBe(1);
		expect(query()).toEqual({
			data: [],
			pending: new Set(),
			isLoading: false,
			error: null,
		});
	});

	test("changed options re-subscribe and reset to loading", () => {
		const fake = makeClient();
		const [limit, setLimit] = createSignal(10);
		let query!: ReturnType<typeof createQuery>;
		mount(fake.client, () => {
			query = createQuery("pages" as never, () => ({ limit: limit() }));
		});
		fake.querySubs[0]?.push([{ id: "1" }]);
		flush();
		expect(query().data).toEqual([{ id: "1" }]);

		setLimit(20);
		flush();
		expect(fake.querySubs.length).toBe(2);
		expect(fake.querySubs[0]?.unsubscribed).toBe(1);
		expect(query().isLoading).toBe(true);
		expect(query().data).toEqual([]);
	});

	test("structurally equal options keep the subscription and data", () => {
		const fake = makeClient();
		const [limit, setLimit] = createSignal(11);
		let query!: ReturnType<typeof createQuery>;
		mount(fake.client, () => {
			query = createQuery("pages" as never, () => ({
				limit: Math.min(limit(), 10),
			}));
		});
		fake.querySubs[0]?.push([{ id: "1" }]);
		flush();

		setLimit(12);
		flush();
		expect(fake.querySubs.length).toBe(1);
		expect(fake.querySubs[0]?.unsubscribed).toBe(0);
		expect(query().data).toEqual([{ id: "1" }]);
		expect(query().isLoading).toBe(false);

		setLimit(5);
		flush();
		expect(fake.querySubs.length).toBe(2);
		expect(fake.querySubs[0]?.unsubscribed).toBe(1);
	});

	test("store proxy option changes re-subscribe", () => {
		const fake = makeClient();
		const [options, setOptions] = createStore({ where: { done: false } });
		let query!: ReturnType<typeof createQuery>;
		mount(fake.client, () => {
			query = createQuery("pages" as never, () => options as never);
		});
		fake.querySubs[0]?.push([{ id: "1" }]);
		flush();

		setOptions((draft) => {
			draft.where.done = true;
		});
		flush();
		expect(fake.querySubs.length).toBe(2);
		expect(fake.querySubs[0]?.unsubscribed).toBe(1);
		expect(query().isLoading).toBe(true);
	});

	test("unmount unsubscribes the handle", () => {
		const fake = makeClient();
		const dispose = mount(fake.client, () => {
			createQuery("pages" as never, () => ({}));
		});
		dispose();
		expect(fake.querySubs[0]?.unsubscribed).toBe(1);
	});

	test("an error clears stale rows and lands in error without throwing", () => {
		const fake = makeClient();
		let query!: ReturnType<typeof createQuery>;
		mount(fake.client, () => {
			query = createQuery("pages" as never, () => ({}));
		});
		fake.querySubs[0]?.push([{ id: "1" }]);
		flush();
		const boom = failure("E_QUERY");
		fake.querySubs[0]?.fail(boom);
		flush();
		expect(query().data).toEqual([]);
		expect(query().isLoading).toBe(false);
		expect(query().error).toBe(boom);
	});
});

// ─── createListen ────────────────────────────────────────────────────────────

describe("createListen", () => {
	test("delivers the path value and follows pending", () => {
		const fake = makeClient();
		let listen!: ReturnType<typeof createListen>;
		mount(fake.client, () => {
			listen = createListen(() => "pages.1.title" as never);
		});
		expect(listen().isLoading).toBe(true);
		fake.listenSubs[0]?.listener.push("Hello", true);
		flush();
		expect(listen().value).toBe("Hello");
		expect(listen().isPending).toBe(true);
		expect(listen().isLoading).toBe(false);
	});

	test("path change re-binds and resets", () => {
		const fake = makeClient();
		const [path, setPath] = createSignal("pages.1.title");
		let listen!: ReturnType<typeof createListen>;
		mount(fake.client, () => {
			listen = createListen(() => path() as never);
		});
		fake.listenSubs[0]?.listener.push("One");
		flush();
		setPath("pages.2.title");
		flush();
		expect(fake.listenSubs.length).toBe(2);
		expect(fake.listenSubs[0]?.listener.unlistened).toBe(1);
		expect(listen().isLoading).toBe(true);
		expect(listen().value).toBeUndefined();
	});

	test("structurally equal path does not reset", () => {
		const fake = makeClient();
		const [path, setPath] = createSignal(["pages", "1", "title"]);
		let listen!: ReturnType<typeof createListen>;
		mount(fake.client, () => {
			listen = createListen(() => path() as never);
		});
		fake.listenSubs[0]?.listener.push("One");
		flush();

		setPath(["pages", "1", "title"]);
		flush();
		expect(fake.listenSubs.length).toBe(1);
		expect(fake.listenSubs[0]?.listener.unlistened).toBe(0);
		expect(listen().value).toBe("One");
	});

	test("an error clears the stale value and lands in error", () => {
		const fake = makeClient();
		let listen!: ReturnType<typeof createListen>;
		mount(fake.client, () => {
			listen = createListen(() => "pages.1.title" as never);
		});
		fake.listenSubs[0]?.listener.push("One");
		flush();
		const boom = failure("E_LISTEN");
		fake.listenSubs[0]?.listener.fail(boom);
		flush();
		expect(listen().value).toBeUndefined();
		expect(listen().error).toBe(boom);
	});

	test("unmount unlistens", () => {
		const fake = makeClient();
		const dispose = mount(fake.client, () => {
			createListen(() => "pages.1.title" as never);
		});
		dispose();
		expect(fake.listenSubs[0]?.listener.unlistened).toBe(1);
	});
});

// ─── createAction ────────────────────────────────────────────────────────────

describe("createAction", () => {
	test("bound caller uses hook options, call options win, receiver preserved", async () => {
		const fake = makeClient();
		let call!: ReturnType<typeof createAction>;
		mount(fake.client, () => {
			call = createAction("doThing" as never, { timeoutMs: 5 });
		});
		await call({ a: 1 } as never);
		expect(fake.actionCalls).toEqual([
			{
				name: "doThing",
				params: { a: 1 },
				options: { timeoutMs: 5 },
				receiver: "actions-receiver",
			},
		]);
		await call({ a: 2 } as never, { timeoutMs: 9 });
		expect(fake.actionCalls[1]?.options).toEqual({ timeoutMs: 9 });
	});

	test("accessor options are read at call time", async () => {
		const fake = makeClient();
		const [timeoutMs, setTimeoutMs] = createSignal(5);
		let call!: ReturnType<typeof createAction>;
		mount(fake.client, () => {
			call = createAction("doThing" as never, () => ({
				timeoutMs: timeoutMs(),
			}));
		});
		setTimeoutMs(7);
		flush();
		await call({} as never);
		expect(fake.actionCalls[0]?.options).toEqual({ timeoutMs: 7 });
	});

	test("rejections propagate to the caller", async () => {
		const fake = makeClient();
		const boom = new Error("action failed");
		fake.setActionImpl(async () => {
			throw boom;
		});
		let call!: ReturnType<typeof createAction>;
		mount(fake.client, () => {
			call = createAction("doThing" as never);
		});
		await expect(call({} as never)).rejects.toBe(boom);
	});
});

// ─── createPresence ──────────────────────────────────────────────────────────

describe("createPresence", () => {
	test("delivers peers and reads mine", async () => {
		const fake = makeClient();
		fake.presenceState.set("me", {
			userId: "me",
			data: { cursor: 3 },
			joinedAt: 1,
		});
		let presence!: ReturnType<typeof createPresence>;
		mount(fake.client, () => {
			presence = createPresence(() => ({ cursor: 3 }) as never);
		});
		await Promise.resolve();
		flush();
		expect(fake.layers.length).toBe(1);
		expect(fake.layers[0]?.initial).toEqual({ cursor: 3 });

		const peer = { userId: "other", data: { cursor: 1 }, joinedAt: 2 };
		for (const listener of fake.presenceListeners) listener([peer]);
		flush();
		expect(presence().peers).toEqual([peer]);
		expect(presence().mine).toEqual({
			userId: "me",
			data: { cursor: 3 },
			joinedAt: 1,
		});
	});

	test("state changes push layer.set without recreating the layer", async () => {
		const fake = makeClient();
		const [cursor, setCursor] = createSignal(1);
		mount(fake.client, () => {
			createPresence(() => ({ cursor: cursor() }) as never);
		});
		await Promise.resolve();
		flush();
		setCursor(2);
		flush();
		expect(fake.layers.length).toBe(1);
		// The set effect also fires once with the initial value (as in React).
		expect(fake.layers[0]?.sets).toEqual([{ cursor: 1 }, { cursor: 2 }]);
	});

	test("unmount disposes the layer and unsubscribes", async () => {
		const fake = makeClient();
		const dispose = mount(fake.client, () => {
			createPresence(() => ({ cursor: 1 }) as never);
		});
		await Promise.resolve();
		flush();
		dispose();
		await Promise.resolve();
		expect(fake.layers[0]?.disposed).toBe(true);
		expect(fake.getPresenceUnsubscribes()).toBe(1);
	});

	test("dispose before the subscribe ack still releases the subscription", async () => {
		const fake = makeClient();
		const dispose = mount(fake.client, () => {
			createPresence(() => ({ cursor: 1 }) as never);
		});
		dispose();
		await Promise.resolve();
		await Promise.resolve();
		expect(fake.getPresenceUnsubscribes()).toBe(1);
	});
});

// ─── createSyncStatus ────────────────────────────────────────────────────────

describe("createSyncStatus", () => {
	test("follows the syncStatus event", () => {
		const fake = makeClient();
		let status!: ReturnType<typeof createSyncStatus>;
		mount(fake.client, () => {
			status = createSyncStatus();
		});
		expect(status()).toEqual({ status: "disconnected", synced: false });
		fake.client.emit("syncStatus", { status: "connected", synced: true });
		flush();
		expect(status()).toEqual({ status: "connected", synced: true });
	});

	test("starts from an already-synced client", () => {
		const fake = makeClient({ status: "connected", synced: true });
		let status!: ReturnType<typeof createSyncStatus>;
		mount(fake.client, () => {
			status = createSyncStatus();
		});
		expect(status()).toEqual({ status: "connected", synced: true });
	});

	test("unmount stops listening", () => {
		const fake = makeClient();
		const dispose = mount(fake.client, () => {
			createSyncStatus();
		});
		expect(fake.eventListeners.get("syncStatus")?.size).toBe(1);
		dispose();
		expect(fake.eventListeners.get("syncStatus")?.size).toBe(0);
	});
});
