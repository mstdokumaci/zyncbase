import { GlobalRegistrator } from "@happy-dom/global-registrator";

if (!GlobalRegistrator.isRegistered) {
	GlobalRegistrator.register();
}

import { afterEach, describe, expect, test } from "bun:test";
import type { ReactNode } from "react";
import { Activity, createElement, StrictMode } from "react";
import type { ZyncBaseClient } from "../client.js";
import { ZyncBaseError } from "../errors.js";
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

/** A store handle: deliveries stop at detach, `fail` disposes with an error. */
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

/** What `usePresence` did with one `presence.layer()` call. */
type FakeLayer = { initial: unknown; sets: unknown[]; disposed: boolean };

function makeClient(initial: { status?: string; synced?: boolean } = {}) {
	const querySubs: FakeSubscription[] = [];
	const listenSubs: Array<{ path: string; listener: FakeListener }> = [];
	const presenceListeners: Array<(entries: unknown[]) => void> = [];
	const presenceState = new Map<string, { userId: string; data: unknown }>();
	const layers: FakeLayer[] = [];
	const actionCalls: Array<{
		name: string;
		params?: unknown;
		options?: unknown;
	}> = [];
	const eventListeners = new Map<string, Set<(...args: unknown[]) => void>>();
	const listenerAttachCounts = new Map<string, number>();

	let presenceUnsubscribes = 0;
	let actionImpl: (name: string, params?: unknown) => Promise<unknown> =
		async () => ({
			ok: true,
		});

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
			listenerAttachCounts.set(
				event,
				(listenerAttachCounts.get(event) ?? 0) + 1,
			);
		},
		off: (event: string, callback: (...args: unknown[]) => void) => {
			eventListeners.get(event)?.delete(callback);
		},
		emit: (event: string, ...args: unknown[]) => {
			// Like the real client, the getter already holds the emitted value.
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
		getListenerAttachCount: (event: string) =>
			listenerAttachCounts.get(event) ?? 0,
		getListenerCount: (event: string) => eventListeners.get(event)?.size ?? 0,
		getPresenceUnsubscribes: () => presenceUnsubscribes,
		setActionImpl: (impl: typeof actionImpl) => {
			actionImpl = impl;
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

	test("updating onError routes errors to the latest callback without re-attaching", () => {
		const { client, getListenerAttachCount } = makeClient();
		const seen: string[] = [];
		const emitter = client as unknown as {
			emit: (event: string, ...args: unknown[]) => void;
		};
		const { rerender, unmount } = render(
			createElement(
				ZyncBaseProvider,
				{ client, onError: (error) => seen.push(`first:${error.message}`) },
				createElement("div"),
			),
		);
		expect(getListenerAttachCount("error")).toBe(1);

		rerender(
			createElement(
				ZyncBaseProvider,
				{ client, onError: (error) => seen.push(`second:${error.message}`) },
				createElement("div"),
			),
		);
		expect(getListenerAttachCount("error")).toBe(1);

		act(() => emitter.emit("error", new Error("boom")));
		expect(seen).toEqual(["second:boom"]);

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

	test("re-enabling after skip loads instead of showing the old rows", async () => {
		const { client, querySubs } = makeClient();
		const { result, rerender } = renderHook(
			({ skip }: { skip: boolean }) => useQuery("tasks", skip ? "skip" : {}),
			{ wrapper: wrapperFor(client), initialProps: { skip: false } },
		);
		await waitFor(() => expect(querySubs.length).toBe(1));
		act(() => {
			querySubs[0].push([{ id: "a" }]);
		});

		rerender({ skip: true });
		rerender({ skip: false });
		expect(result.current).toMatchObject({ data: [], isLoading: true });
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

	test("an error clears stale rows and lands in error without throwing", async () => {
		const { client, querySubs } = makeClient();
		const { result } = renderHook(() => useQuery("tasks", {}), {
			wrapper: wrapperFor(client),
		});
		await waitFor(() => expect(querySubs.length).toBe(1));
		act(() => {
			querySubs[0].push([{ id: "a" }], new Set(["a"]));
		});
		expect(result.current.data).toEqual([{ id: "a" }]);

		act(() => {
			querySubs[0].fail(failure("PERMISSION_DENIED"));
		});

		expect(result.current).toMatchObject({ data: [], isLoading: false });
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

	test("Activity hidden unsubscribes and visible re-subscribes", async () => {
		const { client, querySubs } = makeClient();
		const seen: Array<{ data: unknown[]; isLoading: boolean }> = [];

		function Probe() {
			const query = useQuery("tasks", {});
			seen.push({ data: query.data, isLoading: query.isLoading });
			return null;
		}

		const tree = render(
			createElement(
				ZyncBaseProvider,
				{ client },
				createElement(Activity, { mode: "visible" }, createElement(Probe)),
			),
		);
		await waitFor(() => expect(querySubs.length).toBe(1));
		act(() => {
			querySubs[0].push([{ id: "a" }]);
		});
		expect(seen.at(-1)).toEqual({ data: [{ id: "a" }], isLoading: false });

		tree.rerender(
			createElement(
				ZyncBaseProvider,
				{ client },
				createElement(Activity, { mode: "hidden" }, createElement(Probe)),
			),
		);
		await waitFor(() => expect(querySubs[0].unsubscribed).toBe(1));

		tree.rerender(
			createElement(
				ZyncBaseProvider,
				{ client },
				createElement(Activity, { mode: "visible" }, createElement(Probe)),
			),
		);
		await waitFor(() => expect(querySubs.length).toBe(2));
		act(() => {
			querySubs[1].push([{ id: "b" }]);
		});
		expect(seen.at(-1)).toEqual({ data: [{ id: "b" }], isLoading: false });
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

	test("an error clears the stale value and lands in error", async () => {
		const { client, listenSubs } = makeClient();
		const { result } = renderHook(() => useListen("users.alice.status"), {
			wrapper: wrapperFor(client),
		});
		await waitFor(() => expect(listenSubs.length).toBe(1));
		act(() => {
			listenSubs[0].listener.push("online", true);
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

	test("path change re-binds", async () => {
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
			listenSubs[1].listener.push("new-value");
		});
		expect(result.current.value).toBe("new-value");
	});

	test("switching back to a path loads instead of showing its old value", async () => {
		const { client, listenSubs } = makeClient();
		const { result, rerender } = renderHook(
			({ path }: { path: string }) => useListen(path),
			{ wrapper: wrapperFor(client), initialProps: { path: "a" } },
		);
		await waitFor(() => expect(listenSubs.length).toBe(1));
		act(() => {
			listenSubs[0].listener.push("old-value");
		});

		rerender({ path: "b" });
		rerender({ path: "a" });
		expect(result.current).toMatchObject({
			value: undefined,
			isLoading: true,
		});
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

	test("Activity hidden unlistens and visible re-listens", async () => {
		const { client, listenSubs } = makeClient();
		const seen: Array<{ value: unknown; isLoading: boolean }> = [];

		function Probe() {
			const listen = useListen("tasks.t1.title");
			seen.push({ value: listen.value, isLoading: listen.isLoading });
			return null;
		}

		const tree = render(
			createElement(
				ZyncBaseProvider,
				{ client },
				createElement(Activity, { mode: "visible" }, createElement(Probe)),
			),
		);
		await waitFor(() => expect(listenSubs.length).toBe(1));
		act(() => {
			listenSubs[0].listener.push("first");
		});
		expect(seen.at(-1)).toEqual({ value: "first", isLoading: false });

		tree.rerender(
			createElement(
				ZyncBaseProvider,
				{ client },
				createElement(Activity, { mode: "hidden" }, createElement(Probe)),
			),
		);
		await waitFor(() => expect(listenSubs[0].listener.unlistened).toBe(1));

		tree.rerender(
			createElement(
				ZyncBaseProvider,
				{ client },
				createElement(Activity, { mode: "visible" }, createElement(Probe)),
			),
		);
		await waitFor(() => expect(listenSubs.length).toBe(2));
		act(() => {
			listenSubs[1].listener.push("second");
		});
		expect(seen.at(-1)).toEqual({ value: "second", isLoading: false });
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

	test("keeps callback identity stable and uses latest hook-level options", async () => {
		const { client, actionCalls } = makeClient();
		const { result, rerender } = renderHook(
			({ timeoutMs }: { timeoutMs: number }) =>
				useAction("player_join", { timeoutMs }),
			{ initialProps: { timeoutMs: 100 }, wrapper: wrapperFor(client) },
		);

		const first = result.current;
		rerender({ timeoutMs: 250 });
		expect(result.current).toBe(first);

		await act(async () => {
			await result.current({ name: "Alice" });
		});
		expect(actionCalls[0].options).toEqual({ timeoutMs: 250 });
	});
});

// ─── usePresence ────────────────────────────────────────────────────────────

describe("usePresence", () => {
	test("delivers peers and reads mine", async () => {
		const { client, presenceListeners, presenceState } = makeClient();
		const { result } = renderHook(() => usePresence(), {
			wrapper: wrapperFor(client),
		});
		await waitFor(() => expect(presenceListeners.length).toBe(1));

		presenceState.set("me", { userId: "me", data: { status: "idle" } });
		act(() => {
			presenceListeners[0]([
				{ userId: "other", data: { status: "typing" }, joinedAt: 0 },
			]);
		});
		expect(result.current.peers.map((peer) => peer.userId)).toEqual(["other"]);
		expect(result.current.mine?.data).toEqual({ status: "idle" });
	});

	test("unmount unsubscribes", async () => {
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

		// Unmount while the subscribe acks are still pending: each handle must
		// release itself when its ack lands.
		const subscribeCalls = presenceListeners.length;
		expect(subscribeCalls).toBeGreaterThan(0);
		unmount();
		await waitFor(() => expect(getPresenceUnsubscribes()).toBe(subscribeCalls));
	});

	test("a client swap resets peers and mine", async () => {
		const a = makeClient();
		const b = makeClient();
		a.presenceState.set("me", { userId: "me", data: { status: "active" } });
		let active = a.client;
		const { result, rerender } = renderHook(() => usePresence(), {
			wrapper: ({ children }: { children?: ReactNode }) =>
				createElement(ZyncBaseProvider, { client: active }, children),
		});
		await waitFor(() => expect(a.presenceListeners.length).toBe(1));
		act(() => {
			a.presenceListeners[0]([{ userId: "other", data: {}, joinedAt: 0 }]);
		});
		expect(result.current.peers).toHaveLength(1);
		expect(result.current.mine?.data).toEqual({ status: "active" });

		active = b.client;
		rerender();
		expect(result.current.peers).toEqual([]);
		expect(result.current.mine).toBeUndefined();
	});

	test("each mount owns one layer: no redundant initial set, set on change, disposed on unmount", async () => {
		const { client, layers } = makeClient();
		const { rerender, unmount } = renderHook(
			({ value }: { value: Parameters<typeof usePresence>[0] }) =>
				usePresence(value),
			{ initialProps: { value: { mode: "a" } }, wrapper: wrapperFor(client) },
		);
		expect(layers).toHaveLength(1);
		expect(layers[0].initial).toEqual({ mode: "a" });
		expect(layers[0].sets).toEqual([]);

		rerender({ value: { mode: "b" } });
		rerender({ value: undefined });
		expect(layers).toHaveLength(1);
		expect(layers[0].sets).toEqual([{ mode: "b" }, undefined]);

		unmount();
		expect(layers[0].disposed).toBe(true);
	});

	test("disconnect clears mine while preserving peers and unmounts listener", async () => {
		const { client, presenceListeners, presenceState, getListenerCount } =
			makeClient();
		const emitter = client as unknown as {
			emit: (event: string, ...args: unknown[]) => void;
		};
		const { result, unmount } = renderHook(() => usePresence(), {
			wrapper: wrapperFor(client),
		});
		await waitFor(() => expect(presenceListeners.length).toBe(1));
		expect(getListenerCount("disconnected")).toBe(1);

		presenceState.set("me", { userId: "me", data: { status: "active" } });
		act(() => {
			presenceListeners[0]([
				{ userId: "other", data: { status: "typing" }, joinedAt: 0 },
			]);
		});
		expect(result.current.mine?.data).toEqual({ status: "active" });
		expect(result.current.peers.map((peer) => peer.userId)).toEqual(["other"]);

		act(() => {
			emitter.emit("disconnected", { code: "CONNECTION_FAILED" });
		});
		expect(result.current.mine).toBeUndefined();
		expect(result.current.peers.map((peer) => peer.userId)).toEqual(["other"]);

		unmount();
		expect(getListenerCount("disconnected")).toBe(0);
	});
});

// ─── useSyncStatus ──────────────────────────────────────────────────────────

describe("useSyncStatus", () => {
	test("follows the syncStatus event", async () => {
		const { client } = makeClient();
		const emitter = client as unknown as {
			emit: (event: string, ...args: unknown[]) => void;
		};
		const { result } = renderHook(() => useSyncStatus(), {
			wrapper: wrapperFor(client),
		});

		expect(result.current).toEqual({ status: "disconnected", synced: false });

		act(() =>
			emitter.emit("syncStatus", { status: "connected", synced: false }),
		);
		expect(result.current).toEqual({ status: "connected", synced: false });

		act(() =>
			emitter.emit("syncStatus", { status: "connected", synced: true }),
		);
		expect(result.current).toEqual({ status: "connected", synced: true });

		act(() =>
			emitter.emit("syncStatus", { status: "reconnecting", synced: false }),
		);
		expect(result.current).toEqual({ status: "reconnecting", synced: false });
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
