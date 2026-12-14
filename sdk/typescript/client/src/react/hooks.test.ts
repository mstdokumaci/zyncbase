import { GlobalRegistrator } from "@happy-dom/global-registrator";

GlobalRegistrator.register();

import { afterEach, describe, expect, test } from "bun:test";
import type { ReactNode } from "react";
import { createElement, StrictMode } from "react";
import type { ZyncBaseClient } from "../client.js";
import { ErrorCodes, ZyncBaseError } from "../errors.js";
import {
	createZyncBaseReact,
	useAction,
	useClient,
	useListen,
	usePresence,
	useQuery,
	useSyncStatus,
	ZyncBaseProvider,
} from "./index.js";

// Dynamic imports run after happy-dom globals exist.
const { act, cleanup, render, renderHook, waitFor } = await import(
	"@testing-library/react"
);

afterEach(() => {
	cleanup();
});

// ─── Mocks ──────────────────────────────────────────────────────────────────

type QueryCallback = (
	rows: unknown[],
	meta: { pending: ReadonlySet<string> },
) => void;
type ListenCallback = (value: unknown, meta: { pending: boolean }) => void;

type HandleControls = { onError?: (error: ZyncBaseError) => void };

/** Synchronous store handle lifecycle, modeled on the real `StoreImpl`. */
class FakeHandle {
	disposed = false;
	error: ZyncBaseError | null = null;
	readonly ready: Promise<void>;
	private resolveReady!: () => void;
	private rejectReady!: (error: ZyncBaseError) => void;
	constructor(private readonly controls: HandleControls | undefined) {
		this.ready = new Promise<void>((resolve, reject) => {
			this.resolveReady = resolve;
			this.rejectReady = reject;
		});
		this.ready.catch(() => {});
	}
	/** Server ack: `ready` resolves. */
	ack() {
		this.resolveReady();
	}
	/** Registration failure or replay drop: the handle disposes with `error`. */
	fail(error: ZyncBaseError) {
		if (this.disposed) return;
		this.disposed = true;
		this.error = error;
		this.controls?.onError?.(error);
		this.rejectReady(error);
	}
	protected detach() {
		this.disposed = true;
		this.resolveReady();
	}
}

class FakeSubscription extends FakeHandle {
	unsubscribed = 0;
	snapshot: unknown[] = [];
	pendingIds: ReadonlySet<string> = new Set();
	loadMore = async () => {};
	hasMore = false;
	constructor(
		private readonly callback: QueryCallback,
		controls?: HandleControls,
	) {
		super(controls);
	}
	getSnapshot = () => this.snapshot;
	unsubscribe = () => {
		this.unsubscribed += 1;
		this.detach();
	};
	push(rows: unknown[], pending: ReadonlySet<string> = new Set()) {
		if (this.disposed) return;
		this.snapshot = rows;
		this.pendingIds = pending;
		this.callback(rows, { pending });
	}
}

class FakeListener extends FakeHandle {
	unlistened = 0;
	snapshot: unknown = undefined;
	isPending = false;
	constructor(
		private readonly callback: ListenCallback,
		controls?: HandleControls,
	) {
		super(controls);
	}
	getSnapshot = () => this.snapshot;
	unlisten = () => {
		this.unlistened += 1;
		this.detach();
	};
	push(value: unknown, pending = false) {
		if (this.disposed) return;
		this.snapshot = value;
		this.isPending = pending;
		this.callback(value, { pending });
	}
}

function makeClient(initial: { status?: string; synced?: boolean } = {}) {
	const querySubs: FakeSubscription[] = [];
	const listenSubs: Array<{ path: string; listener: FakeListener }> = [];
	const presenceListeners: Array<(entries: unknown[]) => void> = [];
	const presenceState = new Map<string, { userId: string; data: unknown }>();
	const presenceSets: unknown[] = [];
	const actionCalls: Array<{
		name: string;
		params?: unknown;
		options?: unknown;
	}> = [];
	const eventListeners = new Map<string, Set<(...args: unknown[]) => void>>();

	let presenceUnsubscribes = 0;
	let actionImpl: (name: string, params?: unknown) => Promise<unknown> =
		async () => ({
			ok: true,
		});

	const client = {
		status: initial.status ?? "disconnected",
		synced: initial.synced ?? false,
		presenceNamespace: "public",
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
			set: async (data: unknown) => {
				presenceSets.push(data);
				presenceState.set("me", { userId: "me", data });
			},
			subscribe: async (callback: (entries: unknown[]) => void) => {
				presenceListeners.push(callback);
				return async () => {
					presenceUnsubscribes += 1;
				};
			},
		},
		actions: {
			call: (name: string, params?: unknown, options?: unknown) => {
				actionCalls.push({ name, params, options });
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
		presenceSets,
		actionCalls,
		getPresenceUnsubscribes: () => presenceUnsubscribes,
		setActionImpl: (impl: typeof actionImpl) => {
			actionImpl = impl;
		},
		setStatus: (status: string) => {
			client.status = status;
		},
	};
}

function wrapperFor(client: ZyncBaseClient) {
	return ({ children }: { children?: ReactNode }) =>
		createElement(ZyncBaseProvider, { client }, children);
}

function failure(code: string): ZyncBaseError {
	return new ZyncBaseError(code, {
		code,
		category: "authorization",
		retryable: false,
	});
}

// ─── Provider ───────────────────────────────────────────────────────────────

describe("provider", () => {
	test("hooks throw a descriptive error outside the provider", () => {
		expect(() => renderHook(() => useQuery("tasks", {}))).toThrow(
			/ZyncBaseProvider/,
		);
		expect(() => renderHook(() => useClient())).toThrow(/ZyncBaseProvider/);
	});

	test("factory returns the same binding names", () => {
		const bindings = createZyncBaseReact();
		for (const name of [
			"ZyncBaseProvider",
			"useClient",
			"useQuery",
			"useListen",
			"useAction",
			"usePresence",
			"useSyncStatus",
		] as const) {
			expect(typeof bindings[name]).toBe("function");
		}
	});

	test("factory provider shares context with the default hooks", () => {
		const { client } = makeClient();
		const bindings = createZyncBaseReact();
		const seen: unknown[] = [];
		function Reader() {
			seen.push(useClient());
			return null;
		}

		render(
			createElement(
				bindings.ZyncBaseProvider,
				{ client },
				createElement(Reader),
			),
		);

		expect(seen.at(-1)).toBe(client);
	});

	test("onError forwards client errors while mounted", () => {
		const { client } = makeClient();
		const errors: unknown[] = [];
		const emitter = client as unknown as {
			emit: (event: string, ...args: unknown[]) => void;
		};
		const { rerender, unmount } = render(
			createElement(
				ZyncBaseProvider,
				{ client, onError: (error) => errors.push(error) },
				createElement("div"),
			),
		);
		const error = new Error("boom");
		act(() => emitter.emit("error", error));
		expect(errors).toEqual([error]);

		const other = makeClient().client;
		rerender(
			createElement(
				ZyncBaseProvider,
				{ client: other, onError: (caught) => errors.push(caught) },
				createElement("div"),
			),
		);
		act(() => emitter.emit("error", new Error("detached")));
		expect(errors).toEqual([error]);

		unmount();
	});
});

// ─── useQuery ───────────────────────────────────────────────────────────────

describe("useQuery", () => {
	test("triad transitions from loading to snapshot", async () => {
		const { client, querySubs } = makeClient();
		const { result } = renderHook(
			() => useQuery("tasks", { where: { done: false } }),
			{ wrapper: wrapperFor(client) },
		);

		expect(result.current.isLoading).toBe(true);
		expect(result.current.data).toEqual([]);

		await waitFor(() => expect(querySubs.length).toBe(1));
		act(() => {
			querySubs[0].push([{ id: "a" }]);
		});

		expect(result.current.isLoading).toBe(false);
		expect(result.current.data).toEqual([{ id: "a" }]);
		expect(result.current.error).toBeNull();
	});

	test("skip registers nothing and resets the triad", async () => {
		const { client, querySubs } = makeClient();
		const { result } = renderHook(() => useQuery("tasks", "skip"), {
			wrapper: wrapperFor(client),
		});

		expect(result.current).toEqual({
			data: [],
			pending: new Set(),
			isLoading: false,
			error: null,
		});
		expect(querySubs.length).toBe(0);
	});

	test("pending follows the delivered rows", async () => {
		const { client, querySubs } = makeClient();
		const { result } = renderHook(() => useQuery("tasks", {}), {
			wrapper: wrapperFor(client),
		});
		await waitFor(() => expect(querySubs.length).toBe(1));

		act(() => {
			querySubs[0].push([{ id: "a", title: "local" }], new Set(["a"]));
		});
		expect([...result.current.pending]).toEqual(["a"]);

		act(() => {
			querySubs[0].push([{ id: "a", title: "local" }]);
		});
		expect(result.current.pending.size).toBe(0);
	});

	test("inline option literals do not re-subscribe", async () => {
		const { client, querySubs } = makeClient();
		const { rerender } = renderHook(
			() => useQuery("tasks", { where: { done: false } }),
			{ wrapper: wrapperFor(client) },
		);

		await waitFor(() => expect(querySubs.length).toBe(1));
		rerender();
		rerender();

		expect(querySubs.length).toBe(1);
	});

	test("changed options re-subscribe and reset to loading", async () => {
		const { client, querySubs } = makeClient();
		const { result, rerender } = renderHook(
			({ done }: { done: boolean }) => useQuery("tasks", { where: { done } }),
			{ wrapper: wrapperFor(client), initialProps: { done: false } },
		);

		await waitFor(() => expect(querySubs.length).toBe(1));
		act(() => {
			querySubs[0].push([{ id: "a" }]);
		});

		rerender({ done: true });
		expect(result.current.isLoading).toBe(true);
		expect(result.current.data).toEqual([]);

		await waitFor(() => expect(querySubs.length).toBe(2));
		await waitFor(() => expect(querySubs[0].unsubscribed).toBe(1));
	});

	test("unmount unsubscribes the handle", async () => {
		const { client, querySubs } = makeClient();
		const { unmount } = renderHook(() => useQuery("tasks", {}), {
			wrapper: wrapperFor(client),
		});

		await waitFor(() => expect(querySubs.length).toBe(1));
		unmount();
		await waitFor(() => expect(querySubs[0].unsubscribed).toBe(1));
	});

	test("registration failure lands in error without throwing", async () => {
		const { client, querySubs } = makeClient();
		const { result } = renderHook(() => useQuery("tasks", {}), {
			wrapper: wrapperFor(client),
		});
		await waitFor(() => expect(querySubs.length).toBe(1));

		act(() => {
			querySubs[0].fail(failure("PERMISSION_DENIED"));
		});

		await waitFor(() => expect(result.current.error).not.toBeNull());
		expect(result.current.error?.code).toBe("PERMISSION_DENIED");
		expect(result.current.isLoading).toBe(false);
		expect(result.current.data).toEqual([]);
	});

	test("an empty ack ends loading", async () => {
		const { client, querySubs } = makeClient();
		const { result } = renderHook(() => useQuery("tasks", {}), {
			wrapper: wrapperFor(client),
		});
		await waitFor(() => expect(querySubs.length).toBe(1));
		expect(result.current.isLoading).toBe(true);

		await act(async () => {
			querySubs[0].ack();
			await querySubs[0].ready;
		});

		expect(result.current).toMatchObject({
			data: [],
			isLoading: false,
			error: null,
		});
	});

	test("a replay drop clears stale rows and reports the error", async () => {
		const { client, querySubs } = makeClient();
		const { result } = renderHook(() => useQuery("tasks", {}), {
			wrapper: wrapperFor(client),
		});
		await waitFor(() => expect(querySubs.length).toBe(1));
		act(() => {
			querySubs[0].push([{ id: "a" }], new Set(["a"]));
			querySubs[0].ack();
		});
		expect(result.current.data).toEqual([{ id: "a" }]);

		act(() => {
			querySubs[0].fail(failure("PERMISSION_DENIED"));
		});

		expect(result.current.data).toEqual([]);
		expect(result.current.pending.size).toBe(0);
		expect(result.current.error?.code).toBe("PERMISSION_DENIED");
	});

	test("client swap resets cached data", async () => {
		const a = makeClient();
		const b = makeClient();
		const seen: Array<{ data: unknown[]; isLoading: boolean }> = [];

		function Probe() {
			const query = useQuery("tasks", {});
			seen.push({ data: query.data, isLoading: query.isLoading });
			return null;
		}

		const tree = render(
			createElement(
				ZyncBaseProvider,
				{ client: a.client },
				createElement(Probe),
			),
		);
		await waitFor(() => expect(a.querySubs.length).toBe(1));
		act(() => {
			a.querySubs[0].push([{ id: "a" }]);
		});
		expect(seen[seen.length - 1]?.data).toEqual([{ id: "a" }]);

		tree.rerender(
			createElement(
				ZyncBaseProvider,
				{ client: b.client },
				createElement(Probe),
			),
		);

		const latest = seen[seen.length - 1];
		expect(latest?.isLoading).toBe(true);
		expect(latest?.data).toEqual([]);
		await waitFor(() => expect(a.querySubs[0].unsubscribed).toBe(1));
		await waitFor(() => expect(b.querySubs.length).toBe(1));
	});
});

// ─── useListen ──────────────────────────────────────────────────────────────

describe("useListen", () => {
	test("delivers the path value", async () => {
		const { client, listenSubs } = makeClient();
		const { result } = renderHook(() => useListen("users.alice.status"), {
			wrapper: wrapperFor(client),
		});

		expect(result.current.isLoading).toBe(true);
		await waitFor(() => expect(listenSubs.length).toBe(1));
		act(() => {
			listenSubs[0].listener.push("online");
		});

		expect(result.current.value).toBe("online");
		expect(result.current.isLoading).toBe(false);
	});

	test("an ack without a delivery ends loading", async () => {
		const { client, listenSubs } = makeClient();
		const { result } = renderHook(() => useListen("users.alice.status"), {
			wrapper: wrapperFor(client),
		});
		await waitFor(() => expect(listenSubs.length).toBe(1));

		await act(async () => {
			listenSubs[0].listener.ack();
			await listenSubs[0].listener.ready;
		});

		expect(result.current).toMatchObject({
			value: undefined,
			isLoading: false,
			error: null,
		});
	});

	test("a replay drop clears the stale value and reports the error", async () => {
		const { client, listenSubs } = makeClient();
		const { result } = renderHook(() => useListen("users.alice.status"), {
			wrapper: wrapperFor(client),
		});
		await waitFor(() => expect(listenSubs.length).toBe(1));
		act(() => {
			listenSubs[0].listener.push("online", true);
			listenSubs[0].listener.ack();
		});
		expect(result.current.value).toBe("online");

		act(() => {
			listenSubs[0].listener.fail(failure("PERMISSION_DENIED"));
		});

		expect(result.current).toMatchObject({
			value: undefined,
			isPending: false,
			isLoading: false,
		});
		expect(result.current.error?.code).toBe("PERMISSION_DENIED");
	});

	test("isPending follows the delivered value", async () => {
		const { client, listenSubs } = makeClient();
		const { result } = renderHook(() => useListen("users.alice.status"), {
			wrapper: wrapperFor(client),
		});
		await waitFor(() => expect(listenSubs.length).toBe(1));

		act(() => {
			listenSubs[0].listener.push("away", true);
		});
		expect(result.current).toMatchObject({ value: "away", isPending: true });

		act(() => {
			listenSubs[0].listener.push("away");
		});
		expect(result.current.isPending).toBe(false);
	});

	test("path change re-binds and ignores late deliveries", async () => {
		const { client, listenSubs } = makeClient();
		const { result, rerender } = renderHook(
			({ path }: { path: string }) => useListen(path),
			{ wrapper: wrapperFor(client), initialProps: { path: "a" } },
		);

		await waitFor(() => expect(listenSubs.length).toBe(1));
		act(() => {
			listenSubs[0].listener.push("old-value");
		});
		expect(result.current.value).toBe("old-value");

		rerender({ path: "b" });
		expect(result.current.isLoading).toBe(true);

		await waitFor(() => expect(listenSubs.length).toBe(2));
		await waitFor(() => expect(listenSubs[0].listener.unlistened).toBe(1));

		act(() => {
			listenSubs[0].listener.push("late-old");
		});
		expect(result.current.value).toBeUndefined();

		act(() => {
			listenSubs[1].listener.push("new-value");
		});
		expect(result.current.value).toBe("new-value");
	});

	test("client swap resets the value", async () => {
		const a = makeClient();
		const b = makeClient();
		const seen: Array<{ value: unknown; isLoading: boolean }> = [];

		function Probe() {
			const listen = useListen("tasks.t1.title");
			seen.push({ value: listen.value, isLoading: listen.isLoading });
			return null;
		}

		const tree = render(
			createElement(
				ZyncBaseProvider,
				{ client: a.client },
				createElement(Probe),
			),
		);
		await waitFor(() => expect(a.listenSubs.length).toBe(1));
		act(() => {
			a.listenSubs[0].listener.push("a-title");
		});
		expect(seen[seen.length - 1]?.value).toBe("a-title");

		tree.rerender(
			createElement(
				ZyncBaseProvider,
				{ client: b.client },
				createElement(Probe),
			),
		);

		const latest = seen[seen.length - 1];
		expect(latest?.isLoading).toBe(true);
		expect(latest?.value).toBeUndefined();
		await waitFor(() => expect(a.listenSubs[0].listener.unlistened).toBe(1));
		await waitFor(() => expect(b.listenSubs.length).toBe(1));
	});
});

// ─── useAction ──────────────────────────────────────────────────────────────

describe("useAction", () => {
	test("returns a stable bound caller (options from hook or call)", async () => {
		const { client, actionCalls } = makeClient();
		const { result, rerender } = renderHook(
			() => useAction("player_join", { timeoutMs: 500 }),
			{ wrapper: wrapperFor(client) },
		);

		const first = result.current;
		rerender();
		expect(result.current).toBe(first);

		await act(async () => {
			await result.current({ name: "Alice" });
		});
		expect(actionCalls[0]).toEqual({
			name: "player_join",
			params: { name: "Alice" },
			options: { timeoutMs: 500 },
		});

		await act(async () => {
			await result.current({ name: "Bob" }, { timeoutMs: 10 });
		});
		expect(actionCalls[1].options).toEqual({ timeoutMs: 10 });
	});

	test("rejections propagate to the caller", async () => {
		const { client, setActionImpl } = makeClient();
		setActionImpl(async () => {
			throw new Error("action failed");
		});
		const { result } = renderHook(() => useAction("explode"), {
			wrapper: wrapperFor(client),
		});

		await act(async () => {
			await expect(result.current()).rejects.toThrow("action failed");
		});
	});

	test("binds the actions receiver", async () => {
		const { client } = makeClient();
		const actions = client.actions as unknown as {
			call: (this: { marker: string }) => Promise<unknown>;
			marker: string;
		};
		actions.marker = "receiver";
		actions.call = function (this: { marker: string }) {
			return Promise.resolve(this.marker);
		};

		const { result } = renderHook(() => useAction("player_join"), {
			wrapper: wrapperFor(client),
		});

		await act(async () => {
			await expect(result.current({})).resolves.toBe("receiver");
		});
	});
});

// ─── usePresence ────────────────────────────────────────────────────────────

describe("usePresence", () => {
	test("shares one wire subscription, filters self, publishes", async () => {
		const {
			client,
			presenceListeners,
			presenceState,
			getPresenceUnsubscribes,
		} = makeClient();
		const seen: Array<{ tag: string; peers: unknown[]; mine: unknown }> = [];
		let publish: ((data: unknown) => Promise<void>) | undefined;

		function Consumer({ tag }: { tag: string }) {
			const presence = usePresence();
			seen.push({ tag, peers: presence.peers, mine: presence.mine });
			publish = presence.publish;
			return null;
		}

		const { unmount } = render(
			createElement(
				ZyncBaseProvider,
				{ client },
				createElement("div", null, [
					createElement(Consumer, { key: "a", tag: "a" }),
					createElement(Consumer, { key: "b", tag: "b" }),
				]),
			),
		);

		await waitFor(() => expect(presenceListeners.length).toBe(1));

		presenceState.set("me", {
			userId: "me",
			data: { status: "idle" },
		});
		presenceState.set("other", {
			userId: "other",
			data: { status: "typing" },
		});
		act(() => {
			presenceListeners[0]([
				{ userId: "me", data: { status: "idle" }, joinedAt: 0 },
				{ userId: "other", data: { status: "typing" }, joinedAt: 0 },
			]);
		});

		const latest = seen[seen.length - 1];
		expect(latest.peers).toHaveLength(1);
		expect((latest.peers[0] as { userId: string }).userId).toBe("other");
		expect((latest.mine as { userId: string }).userId).toBe("me");

		await act(async () => {
			await publish?.({ status: "typing" });
		});
		const afterPublish = seen[seen.length - 1];
		expect(
			(afterPublish.mine as { data: { status: string } }).data.status,
		).toBe("typing");

		unmount();
		await waitFor(() => expect(getPresenceUnsubscribes()).toBe(1));
	});

	test("unsubscribes after the last consumer unmounts", async () => {
		const { client, presenceListeners, getPresenceUnsubscribes } = makeClient();
		const { unmount } = renderHook(() => usePresence(), {
			wrapper: wrapperFor(client),
		});

		await waitFor(() => expect(presenceListeners.length).toBe(1));
		unmount();
		await waitFor(() => expect(getPresenceUnsubscribes()).toBe(1));
	});

	test("StrictMode unmount before ack releases every wire subscription", async () => {
		const { client, presenceListeners, getPresenceUnsubscribes } = makeClient();
		const { unmount } = renderHook(() => usePresence(), {
			wrapper: ({ children }: { children?: ReactNode }) =>
				createElement(
					StrictMode,
					null,
					createElement(ZyncBaseProvider, { client }, children),
				),
		});

		// Unmount while the subscribe acks are still pending: they resolve after
		// refs already dropped to zero, so each handle must release itself.
		const subscribeCalls = presenceListeners.length;
		expect(subscribeCalls).toBeGreaterThan(0);
		unmount();
		await waitFor(() => expect(getPresenceUnsubscribes()).toBe(subscribeCalls));
	});

	test("a failed subscribe retries on the shared hub", async () => {
		const { client, presenceListeners, getPresenceUnsubscribes } = makeClient();
		const presence = client.presence as unknown as {
			subscribe: (
				callback: (entries: unknown[]) => void,
			) => Promise<() => Promise<void>>;
		};
		const originalSubscribe = presence.subscribe.bind(presence);
		let subscribeCalls = 0;
		presence.subscribe = (callback) => {
			subscribeCalls += 1;
			if (subscribeCalls === 1) return Promise.reject(new Error("boom"));
			return originalSubscribe(callback);
		};

		const seen = new Map<string, unknown[]>();
		function Consumer({ tag }: { tag: string }) {
			const { peers } = usePresence();
			seen.set(tag, peers);
			return null;
		}

		const first = render(
			createElement(
				ZyncBaseProvider,
				{ client },
				createElement(Consumer, { tag: "first" }),
			),
		);
		await waitFor(() => expect(subscribeCalls).toBe(1));

		// A second consumer mounts while the first is still alive. The retry
		// reuses the hub, so the first consumer's listener recovers too.
		const second = render(
			createElement(
				ZyncBaseProvider,
				{ client },
				createElement(Consumer, { tag: "second" }),
			),
		);
		await waitFor(() => expect(subscribeCalls).toBe(2));
		await waitFor(() => expect(presenceListeners.length).toBe(1));

		act(() => {
			presenceListeners[0]([{ userId: "other", data: {}, joinedAt: 0 }]);
		});
		expect(seen.get("first")).toHaveLength(1);
		expect(seen.get("second")).toHaveLength(1);

		second.unmount();
		first.unmount();
		await waitFor(() => expect(getPresenceUnsubscribes()).toBe(1));
	});

	test("retries a pre-connect registration once the session is synced", async () => {
		const { client, presenceListeners, getPresenceUnsubscribes } = makeClient();
		const emitter = client as unknown as {
			emit: (event: string, ...args: unknown[]) => void;
		};
		const presence = client.presence as unknown as {
			subscribe: (
				callback: (entries: unknown[]) => void,
			) => Promise<() => Promise<void>>;
		};
		const originalSubscribe = presence.subscribe.bind(presence);
		let subscribeCalls = 0;
		presence.subscribe = (callback) => {
			subscribeCalls += 1;
			if (subscribeCalls === 1) {
				return Promise.reject(new Error("Session is not ready"));
			}
			return originalSubscribe(callback);
		};

		const { result, unmount } = renderHook(() => usePresence(), {
			wrapper: wrapperFor(client),
		});
		await waitFor(() => expect(subscribeCalls).toBe(1));
		expect(result.current.peers).toEqual([]);

		act(() => emitter.emit("synced"));
		await waitFor(() => expect(subscribeCalls).toBe(2));
		await waitFor(() => expect(presenceListeners.length).toBe(1));

		act(() => {
			presenceListeners[0]([{ userId: "other", data: {}, joinedAt: 0 }]);
		});
		expect(result.current.peers).toHaveLength(1);

		// A healthy hub ignores later synced events.
		act(() => emitter.emit("synced"));
		expect(subscribeCalls).toBe(2);

		unmount();
		await waitFor(() => expect(getPresenceUnsubscribes()).toBe(1));
	});

	test("declarative layers merge, with later mounts winning", async () => {
		const { client, presenceSets } = makeClient({ status: "connected" });
		function Layer({ data }: { data: Parameters<typeof usePresence>[0] }) {
			usePresence(data);
			return null;
		}

		render(
			createElement(
				ZyncBaseProvider,
				{ client },
				createElement(Layer, {
					key: "a",
					data: { cursor: { x: 1 }, mode: "edit" },
				}),
				createElement(Layer, { key: "b", data: { status: "typing" } }),
			),
		);

		await waitFor(() => expect(presenceSets).toHaveLength(1));
		expect(presenceSets[0]).toEqual({
			cursor: { x: 1 },
			mode: "edit",
			status: "typing",
		});
	});

	test("unmounting a layer clears its leaves", async () => {
		const { client, presenceSets } = makeClient({ status: "connected" });
		const { unmount } = renderHook(
			() => usePresence({ cursor: { x: 1, y: 2 }, label: "a" }),
			{ wrapper: wrapperFor(client) },
		);
		await waitFor(() => expect(presenceSets).toHaveLength(1));

		unmount();
		await waitFor(() => expect(presenceSets).toHaveLength(2));
		expect(presenceSets[1]).toEqual({
			cursor: { x: null, y: null },
			label: null,
		});
	});

	test("reapplies the layer after reconnect and namespace switches", async () => {
		const { client, presenceListeners, presenceSets } = makeClient({
			status: "connected",
		});
		const emitter = client as unknown as {
			emit: (event: string, ...args: unknown[]) => void;
			presenceNamespace: string;
		};
		renderHook(() => usePresence({ mode: "edit" }), {
			wrapper: wrapperFor(client),
		});
		await waitFor(() => expect(presenceSets).toHaveLength(1));

		act(() => emitter.emit("synced"));
		await waitFor(() => expect(presenceSets).toHaveLength(2));
		expect(presenceSets[1]).toEqual({ mode: "edit" });

		emitter.presenceNamespace = "room";
		act(() => presenceListeners[0]([]));
		await waitFor(() => expect(presenceSets).toHaveLength(3));
		expect(presenceSets[2]).toEqual({ mode: "edit" });
	});

	test("publish does not reject when the write fails", async () => {
		const { client } = makeClient({ status: "connected" });
		const presence = client.presence as unknown as {
			set: (data: unknown) => Promise<void>;
		};
		presence.set = async () => {
			throw new Error("denied");
		};
		const { result } = renderHook(() => usePresence(), {
			wrapper: wrapperFor(client),
		});

		await act(async () => {
			await expect(
				result.current.publish({ mode: "edit" }),
			).resolves.toBeUndefined();
		});
	});

	test("publish rethrows superseded writes", async () => {
		const { client } = makeClient({ status: "connected" });
		const presence = client.presence as unknown as {
			set: (data: unknown) => Promise<void>;
		};
		presence.set = async () => {
			throw new ZyncBaseError("superseded", {
				code: ErrorCodes.REQUEST_SUPERSEDED,
				category: "state",
				retryable: false,
			});
		};
		const { result } = renderHook(() => usePresence(), {
			wrapper: wrapperFor(client),
		});

		await expect(
			result.current.publish({ mode: "edit" }),
		).rejects.toMatchObject({ code: "REQUEST_SUPERSEDED" });
	});

	test("clears removed nested leaves instead of dropping the parent", async () => {
		const { client, presenceSets } = makeClient({ status: "connected" });
		const { rerender } = renderHook(
			({ value }: { value: Parameters<typeof usePresence>[0] }) =>
				usePresence(value),
			{
				initialProps: { value: { cursor: { x: 1, y: 2 } } },
				wrapper: wrapperFor(client),
			},
		);
		await waitFor(() => expect(presenceSets).toHaveLength(1));

		rerender({ value: { cursor: { x: 1 } } });
		await waitFor(() => expect(presenceSets).toHaveLength(2));
		expect(presenceSets[1]).toEqual({ cursor: { y: null } });
	});

	test("a change during a pending write is sent after it settles", async () => {
		const { client } = makeClient({ status: "connected" });
		const writes: unknown[] = [];
		let release!: () => void;
		const gate = new Promise<void>((resolve) => {
			release = resolve;
		});
		const presence = client.presence as unknown as {
			set: (data: unknown) => Promise<void>;
		};
		presence.set = (data) => {
			writes.push(data);
			return gate;
		};

		const { rerender } = renderHook(
			({ value }: { value: Parameters<typeof usePresence>[0] }) =>
				usePresence(value),
			{
				initialProps: { value: { mode: "a" } },
				wrapper: wrapperFor(client),
			},
		);
		await waitFor(() => expect(writes).toHaveLength(1));

		// One write at a time: the latest state waits for the first to settle.
		rerender({ value: { mode: "b" } });
		await act(async () => {});
		expect(writes).toHaveLength(1);

		await act(async () => {
			release();
		});
		await waitFor(() => expect(writes).toHaveLength(2));
		expect(writes[1]).toEqual({ mode: "b" });
	});

	test("a reapply during a pending write survives settlement", async () => {
		const { client } = makeClient({ status: "connected" });
		const writes: unknown[] = [];
		let release!: () => void;
		const gate = new Promise<void>((resolve) => {
			release = resolve;
		});
		const presence = client.presence as unknown as {
			set: (data: unknown) => Promise<void>;
		};
		presence.set = (data) => {
			writes.push(data);
			return gate;
		};
		const emitter = client as unknown as {
			emit: (event: string, ...args: unknown[]) => void;
		};
		renderHook(() => usePresence({ mode: "edit" }), {
			wrapper: wrapperFor(client),
		});
		await waitFor(() => expect(writes).toHaveLength(1));

		// A reapply requested while the first write is pending must survive it.
		act(() => emitter.emit("synced"));
		await act(async () => {});
		expect(writes).toHaveLength(1);

		await act(async () => {
			release();
		});
		await waitFor(() => expect(writes).toHaveLength(2));
		expect(writes[1]).toEqual({ mode: "edit" });
	});

	test("a failed forced write is re-sent by the next flush", async () => {
		const { client } = makeClient({ status: "connected" });
		const writes: unknown[] = [];
		let calls = 0;
		const presence = client.presence as unknown as {
			set: (data: unknown) => Promise<void>;
		};
		presence.set = async (data) => {
			writes.push(data);
			calls += 1;
			if (calls === 2) throw new Error("write failed");
		};
		const emitter = client as unknown as {
			emit: (event: string, ...args: unknown[]) => void;
		};
		renderHook(() => usePresence({ mode: "edit" }), {
			wrapper: wrapperFor(client),
		});
		await waitFor(() => expect(writes).toHaveLength(1));

		// The reconnect reapply fails; a later flush must send it again.
		act(() => emitter.emit("synced"));
		await waitFor(() => expect(writes).toHaveLength(2));

		renderHook(() => usePresence(), { wrapper: wrapperFor(client) });
		await waitFor(() => expect(writes).toHaveLength(3));
		expect(writes[2]).toEqual({ mode: "edit" });
	});

	test("a rejected clear stays pending for the next flush", async () => {
		const { client, presenceSets } = makeClient({ status: "connected" });
		const presence = client.presence as unknown as {
			set: (data: unknown) => Promise<void>;
		};
		let fail = false;
		presence.set = async (data) => {
			presenceSets.push(data);
			if (fail) throw new Error("write failed");
		};
		const { rerender } = renderHook(
			({ value }: { value: Parameters<typeof usePresence>[0] }) =>
				usePresence(value),
			{
				initialProps: { value: { mode: "edit" } },
				wrapper: wrapperFor(client),
			},
		);
		await waitFor(() => expect(presenceSets).toHaveLength(1));

		fail = true;
		rerender({ value: undefined });
		await waitFor(() => expect(presenceSets).toHaveLength(2));
		expect(presenceSets[1]).toEqual({ mode: null });

		// The clear never advanced the baseline, so the next flush sends it again.
		fail = false;
		rerender({ value: { status: "idle" } });
		await waitFor(() => expect(presenceSets).toHaveLength(3));
		expect(presenceSets[2]).toEqual({ mode: null, status: "idle" });
	});

	test("a failed clear survives the last unmount and an idle mount", async () => {
		const { client, presenceSets } = makeClient({ status: "connected" });
		const presence = client.presence as unknown as {
			set: (data: unknown) => Promise<void>;
		};
		let calls = 0;
		presence.set = async (data) => {
			presenceSets.push(data);
			calls += 1;
			if (calls === 2) throw new Error("write failed");
		};
		const first = renderHook(() => usePresence({ mode: "edit" }), {
			wrapper: wrapperFor(client),
		});
		await waitFor(() => expect(presenceSets).toHaveLength(1));

		// The unmount clear fails; the baseline still holds the delivered state.
		first.unmount();
		await waitFor(() => expect(presenceSets).toHaveLength(2));
		expect(presenceSets[1]).toEqual({ mode: null });

		// An idle mount re-emits the failed clear.
		renderHook(() => usePresence(), { wrapper: wrapperFor(client) });
		await waitFor(() => expect(presenceSets).toHaveLength(3));
		expect(presenceSets[2]).toEqual({ mode: null });
	});

	test("the last unmount while disconnected re-applies on the next mount", async () => {
		const { client, presenceSets, setStatus } = makeClient({
			status: "connected",
		});
		const first = renderHook(() => usePresence({ mode: "edit", label: "a" }), {
			wrapper: wrapperFor(client),
		});
		await waitFor(() => expect(presenceSets).toHaveLength(1));

		setStatus("disconnected");
		first.unmount();
		await act(async () => {});
		expect(presenceSets).toHaveLength(1);

		// Server presence is per connection: the next mount must resend unchanged
		// keys and clear the fields removed while disconnected.
		setStatus("connected");
		renderHook(() => usePresence({ mode: "edit", status: "idle" }), {
			wrapper: wrapperFor(client),
		});
		await waitFor(() => expect(presenceSets).toHaveLength(2));
		expect(presenceSets[1]).toEqual({
			mode: "edit",
			status: "idle",
			label: null,
		});
	});

	test("unmounting the winning layer reverts to the earlier one", async () => {
		const { client, presenceSets } = makeClient({ status: "connected" });
		function Layer({ value }: { value: Parameters<typeof usePresence>[0] }) {
			usePresence(value);
			return null;
		}
		function App({ showB }: { showB: boolean }) {
			return createElement(
				"div",
				null,
				createElement(Layer, { key: "a", value: { mode: "a" } }),
				showB ? createElement(Layer, { key: "b", value: { mode: "b" } }) : null,
			);
		}

		const { rerender } = render(
			createElement(
				ZyncBaseProvider,
				{ client },
				createElement(App, { showB: true }),
			),
		);
		await waitFor(() => expect(presenceSets).toHaveLength(1));
		expect(presenceSets[0]).toEqual({ mode: "b" });

		rerender(
			createElement(
				ZyncBaseProvider,
				{ client },
				createElement(App, { showB: false }),
			),
		);
		await waitFor(() => expect(presenceSets).toHaveLength(2));
		expect(presenceSets[1]).toEqual({ mode: "a" });
	});

	test("a layer removed without unmount clears its leaves", async () => {
		const { client, presenceSets } = makeClient({ status: "connected" });
		const { rerender } = renderHook(
			({ value }: { value: Parameters<typeof usePresence>[0] }) =>
				usePresence(value),
			{
				initialProps: { value: { mode: "a" } },
				wrapper: wrapperFor(client),
			},
		);
		await waitFor(() => expect(presenceSets).toHaveLength(1));

		rerender({ value: undefined });
		await waitFor(() => expect(presenceSets).toHaveLength(2));
		expect(presenceSets[1]).toEqual({ mode: null });
	});

	test("a failed write is healed by a reconnect", async () => {
		const { client } = makeClient({ status: "connected" });
		const writes: unknown[] = [];
		let calls = 0;
		const presence = client.presence as unknown as {
			set: (data: unknown) => Promise<void>;
		};
		presence.set = async (data) => {
			writes.push(data);
			calls++;
			if (calls === 1) throw new Error("write failed");
		};
		const emitter = client as unknown as {
			emit: (event: string, ...args: unknown[]) => void;
		};
		function Layer() {
			usePresence({ mode: "edit" });
			return null;
		}

		render(createElement(ZyncBaseProvider, { client }, createElement(Layer)));
		await waitFor(() => expect(writes).toHaveLength(1));

		// A reconnect re-applies even though the baseline is optimistic.
		act(() => emitter.emit("synced"));
		await waitFor(() => expect(writes).toHaveLength(2));
		expect(writes[1]).toEqual({ mode: "edit" });
	});

	test("updating a layer's value does not change its precedence", async () => {
		const { client, presenceSets } = makeClient({ status: "connected" });
		function Layer({ value }: { value: Parameters<typeof usePresence>[0] }) {
			usePresence(value);
			return null;
		}
		function App({ first }: { first: string }) {
			return createElement(
				"div",
				null,
				createElement(Layer, { key: "a", value: { mode: first } }),
				createElement(Layer, { key: "b", value: { mode: "b" } }),
			);
		}

		const { rerender } = render(
			createElement(
				ZyncBaseProvider,
				{ client },
				createElement(App, { first: "a1" }),
			),
		);
		await waitFor(() => expect(presenceSets).toHaveLength(1));
		expect(presenceSets[0]).toEqual({ mode: "b" });

		rerender(
			createElement(
				ZyncBaseProvider,
				{ client },
				createElement(App, { first: "a2" }),
			),
		);
		await Bun.sleep(10);
		// The later-mounted layer still wins, so there is nothing to send.
		expect(presenceSets).toHaveLength(1);
	});
});

// ─── useSyncStatus ──────────────────────────────────────────────────────────

describe("useSyncStatus", () => {
	test("maps status and synced events", async () => {
		const { client } = makeClient();
		const emitter = client as unknown as {
			emit: (event: string, ...args: unknown[]) => void;
		};
		const { result } = renderHook(() => useSyncStatus(), {
			wrapper: wrapperFor(client),
		});

		expect(result.current).toEqual({ status: "disconnected", synced: false });

		act(() => emitter.emit("statusChange", "connecting"));
		expect(result.current.status).toBe("connecting");

		act(() => emitter.emit("statusChange", "connected"));
		act(() => emitter.emit("synced"));
		expect(result.current).toEqual({ status: "connected", synced: true });

		act(() => emitter.emit("reconnecting", 1, 1000));
		expect(result.current.synced).toBe(false);

		act(() => emitter.emit("reconnected"));
		expect(result.current.synced).toBe(false);

		act(() => emitter.emit("synced"));
		expect(result.current.synced).toBe(true);

		act(() => emitter.emit("disconnected", { code: "gone" }));
		expect(result.current.synced).toBe(false);
	});

	test("starts from an already-synced client", () => {
		const { client } = makeClient({ status: "connected", synced: true });
		const { result } = renderHook(() => useSyncStatus(), {
			wrapper: wrapperFor(client),
		});
		expect(result.current).toEqual({ status: "connected", synced: true });
	});

	test("adopts the current status when the provider switches clients", () => {
		const first = makeClient();
		const second = makeClient({ status: "connected", synced: true });
		let active = first.client;
		const { result, rerender } = renderHook(() => useSyncStatus(), {
			wrapper: ({ children }: { children?: ReactNode }) =>
				createElement(ZyncBaseProvider, { client: active }, children),
		});
		expect(result.current).toEqual({ status: "disconnected", synced: false });

		active = second.client;
		rerender();
		expect(result.current).toEqual({ status: "connected", synced: true });
	});

	test("a status change away from connected clears synced", () => {
		const { client } = makeClient({ status: "connected", synced: true });
		const emitter = client as unknown as {
			emit: (event: string, ...args: unknown[]) => void;
		};
		const { result } = renderHook(() => useSyncStatus(), {
			wrapper: wrapperFor(client),
		});
		expect(result.current).toEqual({ status: "connected", synced: true });

		// Handshake/ticket failures report only a status change.
		act(() => emitter.emit("statusChange", "disconnected"));
		expect(result.current).toEqual({ status: "disconnected", synced: false });
	});

	test("server render uses the disconnected default", async () => {
		const { client } = makeClient();
		const { renderToString } = await import("react-dom/server");

		function Reader() {
			const status = useSyncStatus();
			return createElement("span", null, `${status.status}:${status.synced}`);
		}

		const html = renderToString(
			createElement(ZyncBaseProvider, { client }, createElement(Reader)),
		);
		expect(html).toContain("disconnected:false");
	});
});
