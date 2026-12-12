"use client";

// React bindings for @zyncbase/client. Every hook is a reactive view over an
// existing client primitive; see docs/reference/react.md for the contract.

import type { ReactNode } from "react";
import {
	type Context,
	createContext,
	createElement,
	useCallback,
	useContext,
	useEffect,
	useMemo,
	useRef,
	useState,
} from "react";

import type { ZyncBaseClient } from "../client.js";
import { ErrorCodes, type ZyncBaseError } from "../errors.js";
import type {
	ActionCallOptions,
	ActionName,
	ActionParams,
	ActionReturns,
	ClientEvents,
	CollectionsOf,
	ConnectionStatus,
	ListenHandle,
	Presence,
	PresenceEntry,
	QueryOptionsFor,
	SchemaLike,
	Store,
	SubscriptionHandle,
} from "../types.js";

// ─── Public types ────────────────────────────────────────────────────────────

/** State returned by `useQuery`. */
export interface QueryState<R> {
	data: R;
	/** Ids of rows in `data` that show a write not yet committed. */
	pending: ReadonlySet<string>;
	isLoading: boolean;
	error: ZyncBaseError | null;
}

/** State returned by `useListen`. */
export interface ListenState<V> {
	value: V;
	/** Whether `value` shows a write not yet committed. */
	isPending: boolean;
	isLoading: boolean;
	error: ZyncBaseError | null;
}

/** Bound, memoized action caller returned by `useAction`. */
export type BoundAction<A, K extends string> = [A] extends [never]
	? (
			params?: Record<string, unknown>,
			options?: ActionCallOptions,
		) => Promise<unknown>
	: (
			params: ActionParams<A, K>,
			options?: ActionCallOptions,
		) => Promise<ActionReturns<A, K>>;

/** Connection surface returned by `useSyncStatus`. */
export interface SyncStatus {
	status: ConnectionStatus;
	/** Restored and current; implies `status === "connected"`. */
	synced: boolean;
}

type QueryRows<S extends object, C extends string> = ReturnType<
	SubscriptionHandle<S, C>["getSnapshot"]
>;
type ListenValue<S extends object, P> =
	| ReturnType<ListenHandle<S, P>["getSnapshot"]>
	| undefined;
type SubscribeOptions<
	S extends object,
	C extends CollectionsOf<S>,
> = QueryOptionsFor<S, C>;
type PresenceData<P> = Parameters<Presence<P>["set"]>[0];

const EMPTY_ROWS: never[] = [];
const NO_PENDING: ReadonlySet<string> = new Set();

// ─── Canonical option keying ─────────────────────────────────────────────────

function stableStringify(value: unknown): string {
	if (value === null) return "null";
	if (typeof value !== "object") return String(JSON.stringify(value));
	if (Array.isArray(value)) {
		return `[${value.map(stableStringify).join(",")}]`;
	}
	const entries = Object.entries(value as Record<string, unknown>).sort(
		([a], [b]) => (a < b ? -1 : a > b ? 1 : 0),
	);
	return `{${entries
		.map(([key, entry]) => `${JSON.stringify(key)}:${stableStringify(entry)}`)
		.join(",")}}`;
}

function queryKey(collection: string, options: unknown): string {
	return `${collection}\u0000${stableStringify(options)}`;
}

// ─── Shared provider context ────────────────────────────────────────────────

/** The loose client type every factory's provider stores. */
type AnyClient = ZyncBaseClient<SchemaLike, unknown, unknown>;

// One context for every factory: generated bindings and the default hooks
// must resolve the same provider.
const SharedClientContext = createContext<AnyClient | null>(null);

/** Nearest ZyncBase client, or `null` outside `<ZyncBaseProvider>`. */
export function useOptionalClient(): AnyClient | null {
	return useContext(SharedClientContext);
}

// ─── Presence hub (one wire subscription per client, refcounted) ────────────

// Invariants: layers merge with later mounts winning; `appliedDesired` advances
// only when a write settles, so removed fields stay pending until delivered.
// Hub writes are single-flight: a change during a write reconciles after it,
// never as a racing patch. A failed write is healed by the next flush or by a
// forced reapply on reconnect/namespace switch, never by a retry loop.

interface PresenceHub {
	listeners: Set<(entries: readonly unknown[]) => void>;
	bumps: Set<() => void>;
	snapshot: readonly unknown[];
	unsubscribe: (() => Promise<void>) | null;
	refs: number;
	/** A subscribe attempt failed while consumers were still mounted. */
	failed: boolean;
	/** A subscribe attempt is in flight. */
	subscribing: boolean;
	/** Presence namespace seen at the last delivery. */
	lastNamespace: string | null;
	/** Declarative presence state, one layer per mounted hook. */
	layers: Map<symbol, Record<string, unknown> | undefined>;
	/** Last desired state delivered; removed keys stay until their clear settles. */
	appliedDesired: Record<string, unknown>;
	/** In-flight write; later flushes coalesce behind it. */
	writing: Promise<void> | null;
	/** A flush was requested while `writing` was set. */
	again: boolean;
	/** The next flush resends unchanged keys (reconnect/namespace switch). */
	reapply: boolean;
	flushScheduled: boolean;
}

const presenceHubs = new WeakMap<object, PresenceHub>();

function presenceHub(client: object): PresenceHub {
	let hub = presenceHubs.get(client);
	if (hub === undefined) {
		hub = {
			listeners: new Set(),
			bumps: new Set(),
			snapshot: [],
			unsubscribe: null,
			refs: 0,
			failed: false,
			subscribing: false,
			lastNamespace: null,
			layers: new Map(),
			appliedDesired: {},
			writing: null,
			again: false,
			reapply: false,
			flushScheduled: false,
		};
		presenceHubs.set(client, hub);
	}
	return hub;
}

/** Later-mounted layers win; a layer's keys override earlier ones. */
function mergeLayers(
	layers: Map<symbol, Record<string, unknown> | undefined>,
): Record<string, unknown> {
	const desired: Record<string, unknown> = {};
	for (const layer of layers.values()) {
		if (layer !== undefined) Object.assign(desired, layer);
	}
	return desired;
}

/** Turns a stored value into the leaf-null clear form presence requires. */
function nullifyLeaves(value: unknown): unknown {
	if (!isPresenceObject(value)) return null;
	const cleared: Record<string, unknown> = {};
	for (const [key, leaf] of Object.entries(value)) {
		const next = nullifyLeaves(leaf);
		// An empty container has no leaves to clear; a tombstone is invalid.
		if (next !== undefined) cleared[key] = next;
	}
	return Object.keys(cleared).length === 0 ? undefined : cleared;
}

/** A mergeable presence object (not an array or bytes). */
function isPresenceObject(value: unknown): value is Record<string, unknown> {
	return (
		value !== null &&
		typeof value === "object" &&
		!Array.isArray(value) &&
		!(value instanceof Uint8Array)
	);
}

/** Recursive object patch; removed leaves become nulls, never tombstones. */
function presenceObjectDiff(
	desired: Record<string, unknown>,
	applied: Record<string, unknown>,
): Record<string, unknown> {
	const patch: Record<string, unknown> = {};
	for (const [key, value] of Object.entries(desired)) {
		const diff = presenceValueDiff(value, applied[key]);
		if (diff.changed) patch[key] = diff.value;
	}
	for (const key of Object.keys(applied)) {
		if (key in desired) continue;
		const cleared = nullifyLeaves(applied[key]);
		if (cleared !== undefined) patch[key] = cleared;
	}
	return patch;
}

/**
 * Patch that turns `applied` into `desired`. Nested objects merge on the
 * server, so a removed leaf is sent as null instead of dropping its parent.
 */
function presenceValueDiff(
	desired: unknown,
	applied: unknown,
): { changed: boolean; value?: unknown } {
	if (isPresenceObject(desired) && isPresenceObject(applied)) {
		const patch = presenceObjectDiff(desired, applied);
		return Object.keys(patch).length === 0
			? { changed: false }
			: { changed: true, value: patch };
	}
	if (stableStringify(desired) === stableStringify(applied)) {
		return { changed: false };
	}
	return { changed: true, value: desired };
}

/** Difference between the desired presence and what the server holds. */
function presencePatch(
	desired: Record<string, unknown>,
	applied: Record<string, unknown>,
	force: boolean,
): Record<string, unknown> {
	const patch: Record<string, unknown> = {};
	for (const [key, value] of Object.entries(desired)) {
		const diff = force
			? { changed: true, value }
			: presenceValueDiff(value, applied[key]);
		if (diff.changed) patch[key] = diff.value;
	}
	for (const key of Object.keys(applied)) {
		if (key in desired) continue;
		const cleared = nullifyLeaves(applied[key]);
		if (cleared !== undefined) patch[key] = cleared;
	}
	return patch;
}

// ─── Factory ────────────────────────────────────────────────────────────────

/**
 * Creates a typed set of React bindings. Apps with a generated schema call this
 * once: `createZyncBaseReact<ZyncBaseSchema, ZyncBaseActions, ZyncBasePresence>()`.
 * The module-level exports are the same hooks with loose types.
 */
export function createZyncBaseReact<
	S extends object = SchemaLike,
	A = never,
	P = never,
>() {
	type Client = ZyncBaseClient<S, A, P>;
	const ClientContext =
		SharedClientContext as unknown as Context<Client | null>;

	function ZyncBaseProvider(props: {
		client: Client;
		onError?: (error: ZyncBaseError) => void;
		children?: ReactNode;
	}) {
		const onErrorRef = useRef(props.onError);
		onErrorRef.current = props.onError;
		const hasOnError = props.onError !== undefined;

		useEffect(() => {
			if (!hasOnError) return;
			const listener: ClientEvents["error"] = (error) => {
				onErrorRef.current?.(error);
			};
			props.client.on("error", listener);
			return () => {
				props.client.off("error", listener);
			};
		}, [props.client, hasOnError]);

		return createElement(
			ClientContext.Provider,
			{ value: props.client },
			props.children,
		);
	}

	function useClient(): Client {
		const client = useContext(ClientContext);
		if (client === null) {
			throw new Error(
				"ZyncBase React hooks must be used inside <ZyncBaseProvider client={...}> " +
					"from @zyncbase/client/react. See https://docs.zyncbase.dev/reference/react.",
			);
		}
		return client;
	}

	function useQuery<C extends CollectionsOf<S>>(
		collection: C,
		options: SubscribeOptions<S, C> | "skip",
	): QueryState<QueryRows<S, C>> {
		const client = useClient();
		const skipped = options === "skip";
		const key = skipped ? null : queryKey(collection, options);
		const [state, setState] = useState<{
			client: Client;
			key: string;
			data: QueryRows<S, C>;
			pending: ReadonlySet<string>;
			isLoading: boolean;
			error: ZyncBaseError | null;
		} | null>(null);
		const empty = useMemo(() => EMPTY_ROWS as unknown as QueryRows<S, C>, []);

		// biome-ignore lint/correctness/useExhaustiveDependencies: canonical key fully describes the subscription; object identity must not re-subscribe.
		useEffect(() => {
			if (key === null) return;
			let disposed = false;
			let handle: SubscriptionHandle<S, C> | null = null;
			client.store
				.subscribe(
					collection,
					options as SubscribeOptions<S, C>,
					(rows, { pending }) => {
						if (disposed) return;
						setState({
							client,
							key,
							data: rows,
							pending,
							isLoading: false,
							error: null,
						});
					},
				)
				.then((resolved) => {
					if (disposed) {
						void resolved.unsubscribe().catch(() => {});
						return;
					}
					handle = resolved;
					const seed = resolved.getSnapshot();
					if (seed.length > 0) {
						const pending = resolved.pendingIds;
						setState((prev) =>
							prev === null ||
							prev.client !== client ||
							prev.key !== key ||
							prev.isLoading
								? {
										client,
										key,
										data: seed,
										pending,
										isLoading: false,
										error: null,
									}
								: prev,
						);
					}
				})
				.catch((error: unknown) => {
					if (disposed) return;
					setState({
						client,
						key,
						data: empty,
						pending: NO_PENDING,
						isLoading: false,
						error: error as ZyncBaseError,
					});
				});
			return () => {
				disposed = true;
				if (handle !== null) {
					void handle.unsubscribe().catch(() => {});
				}
			};
			// The canonical key fully describes the subscription inputs.
		}, [client, key]);

		if (key === null) {
			return {
				data: empty,
				pending: NO_PENDING,
				isLoading: false,
				error: null,
			};
		}
		if (state !== null && state.client === client && state.key === key) {
			return {
				data: state.data,
				pending: state.pending,
				isLoading: state.isLoading,
				error: state.error,
			};
		}
		return { data: empty, pending: NO_PENDING, isLoading: true, error: null };
	}

	function useListen<const Pth extends Parameters<Store<S>["listen"]>[0]>(
		path: Pth,
	): ListenState<ListenValue<S, Pth>> {
		const client = useClient();
		const key = stableStringify(path);
		const [state, setState] = useState<{
			client: Client;
			key: string;
			value: ListenValue<S, Pth>;
			isPending: boolean;
			isLoading: boolean;
			error: ZyncBaseError | null;
		} | null>(null);

		// biome-ignore lint/correctness/useExhaustiveDependencies: serialized path fully describes the registration.
		useEffect(() => {
			let disposed = false;
			let handle: ListenHandle<S, Pth> | null = null;
			client.store
				.listen(path, (value, { pending }) => {
					if (disposed) return;
					setState({
						client,
						key,
						value,
						isPending: pending,
						isLoading: false,
						error: null,
					});
				})
				.then((resolved) => {
					if (disposed) {
						void resolved.unlisten().catch(() => {});
						return;
					}
					handle = resolved;
					const seed = resolved.getSnapshot();
					if (seed !== undefined) {
						const isPending = resolved.isPending;
						setState((prev) =>
							prev === null ||
							prev.client !== client ||
							prev.key !== key ||
							prev.isLoading
								? {
										client,
										key,
										value: seed,
										isPending,
										isLoading: false,
										error: null,
									}
								: prev,
						);
					}
				})
				.catch((error: unknown) => {
					if (disposed) return;
					setState({
						client,
						key,
						value: undefined as ListenValue<S, Pth>,
						isPending: false,
						isLoading: false,
						error: error as ZyncBaseError,
					});
				});
			return () => {
				disposed = true;
				if (handle !== null) {
					void handle.unlisten().catch(() => {});
				}
			};
			// The serialized path fully describes the registration inputs.
		}, [client, key]);

		if (state !== null && state.client === client && state.key === key) {
			return {
				value: state.value,
				isPending: state.isPending,
				isLoading: state.isLoading,
				error: state.error,
			};
		}
		return {
			value: undefined as ListenValue<S, Pth>,
			isPending: false,
			isLoading: true,
			error: null,
		};
	}

	function useAction<K extends ActionName<A>>(
		name: K,
		options?: ActionCallOptions,
	): BoundAction<A, K> {
		const client = useClient();
		const optionsRef = useRef(options);
		useEffect(() => {
			optionsRef.current = options;
		});
		const call = client.actions.call.bind(client.actions) as unknown as (
			action: string,
			params?: Record<string, unknown>,
			callOptions?: ActionCallOptions,
		) => Promise<unknown>;
		// biome-ignore lint/correctness/useExhaustiveDependencies: callback identity must stay stable; `call` is rebound each render.
		return useCallback(
			((params?: Record<string, unknown>, callOptions?: ActionCallOptions) =>
				call(
					name,
					params,
					callOptions ?? optionsRef.current,
				)) as unknown as BoundAction<A, K>,
			[client, name],
		);
	}

	function scheduleFlush(client: Client, hub: PresenceHub): void {
		if (hub.flushScheduled) return;
		hub.flushScheduled = true;
		queueMicrotask(() => {
			hub.flushScheduled = false;
			flushLayers(client, hub);
		});
	}

	/**
	 * Sends the difference from the delivered baseline. `reapply` also resends
	 * unchanged keys; it is used after a reconnect or namespace switch, where
	 * the server may have lost presence or kept stale fields.
	 */
	function flushLayers(
		client: Client,
		hub: PresenceHub,
		reapply = false,
	): void {
		if (reapply) hub.reapply = true;
		// One write at a time: an older patch's retry must not overwrite a newer
		// one, so later flushes reconcile after it settles.
		// shortcut: a rate-limited retry blocks newer state until it settles;
		// supersede when presence latency matters.
		if (hub.writing !== null) {
			hub.again = true;
			return;
		}
		// Nobody left and no live connection: nothing can be delivered. Keep the
		// baseline so the next connected flush clears fields removed meanwhile.
		if (hub.refs === 0 && client.status !== "connected") {
			hub.reapply = true;
			return;
		}
		const desired = mergeLayers(hub.layers);
		const force = hub.reapply;
		hub.reapply = false;
		const patch = presencePatch(desired, hub.appliedDesired, force);
		if (Object.keys(patch).length === 0) return;
		hub.writing = client.presence
			.set(patch as PresenceData<P>)
			.then(
				() => {
					hub.appliedDesired = desired;
					for (const listener of hub.bumps) listener();
				},
				() => {
					// PresenceImpl already reported it through client.on("error").
					// A lost connection also loses server presence: resend next flush.
					if (force || client.status !== "connected") hub.reapply = true;
				},
			)
			.finally(() => {
				hub.writing = null;
				if (hub.again) {
					hub.again = false;
					flushLayers(client, hub);
				}
			});
	}

	/** Re-sends everything after a namespace switch or reconnect. */
	function noteNamespace(client: Client, hub: PresenceHub): void {
		const namespace = client.presenceNamespace;
		if (namespace === hub.lastNamespace) return;
		// The first mount just records the namespace; a real switch reapplies.
		const changed = hub.lastNamespace !== null;
		hub.lastNamespace = namespace;
		if (changed && hub.layers.size > 0) flushLayers(client, hub, true);
	}

	function usePresence(state?: PresenceData<P>): {
		mine: PresenceEntry<P> | undefined;
		peers: PresenceEntry<P>[];
		publish: (data: PresenceData<P>) => Promise<void>;
	} {
		const client = useClient();
		const [snapshot, setSnapshot] = useState<readonly unknown[]>([]);
		const [, bump] = useState(0);
		const layerKey = useRef<symbol | null>(null);
		if (layerKey.current === null) layerKey.current = Symbol();
		const stateRef = useRef(state);
		stateRef.current = state;
		const stateKey = state === undefined ? null : stableStringify(state);

		useEffect(() => {
			const existing = presenceHubs.get(client);
			const hub = existing ?? presenceHub(client);
			const start = (target: PresenceHub) => {
				if (target.subscribing) return;
				target.subscribing = true;
				target.failed = false;
				client.presence
					.subscribe((users) => {
						target.snapshot = users;
						noteNamespace(client, target);
						for (const listener of target.listeners) listener(users);
					})
					.then((unsubscribe) => {
						target.subscribing = false;
						// Ack arrived after the last consumer unmounted (StrictMode
						// double-invoke or a fast unmount): release the wire sub now.
						if (target.refs === 0) {
							void unsubscribe().catch(() => {});
							return;
						}
						target.unsubscribe = unsubscribe;
					})
					.catch(() => {
						target.subscribing = false;
						// Keep the hub and its listeners; the next mount or "synced"
						// retries so already-mounted consumers recover too.
						target.failed = true;
					});
			};
			if (
				existing === undefined ||
				hub.failed ||
				(hub.unsubscribe === null && !hub.subscribing)
			) {
				start(hub);
			}
			const active = hub;
			const onBump = () => bump((count) => count + 1);
			active.refs += 1;
			active.listeners.add(setSnapshot);
			active.bumps.add(onBump);
			noteNamespace(client, active);
			setSnapshot(active.snapshot);
			// A mount before client.connect() fails with SESSION_NOT_READY, and
			// the client drops the callback. Re-subscribe once the session is
			// live so the already-mounted consumer recovers without a remount.
			const retry = () => {
				if (active.failed) start(active);
				// Presence is ephemeral per connection: re-send it after a reconnect.
				if (active.layers.size > 0) flushLayers(client, active, true);
			};
			client.on("synced", retry);
			return () => {
				client.off("synced", retry);
				active.listeners.delete(setSnapshot);
				active.bumps.delete(onBump);
				active.refs -= 1;
				if (active.refs === 0) {
					void active.unsubscribe?.().catch(() => {});
					active.unsubscribe = null;
				}
			};
		}, [client]);

		// Register once: value updates must not reorder layers (later mounts win).
		useEffect(() => {
			const hub = presenceHub(client);
			const key = layerKey.current as symbol;
			hub.layers.set(
				key,
				stateRef.current as Record<string, unknown> | undefined,
			);
			scheduleFlush(client, hub);
			return () => {
				hub.layers.delete(key);
				scheduleFlush(client, hub);
			};
		}, [client]);

		// Value updates keep the layer's original position in the map.
		useEffect(() => {
			const hub = presenceHub(client);
			hub.layers.set(
				layerKey.current as symbol,
				stateKey === null
					? undefined
					: (stateRef.current as Record<string, unknown>),
			);
			scheduleFlush(client, hub);
		}, [client, stateKey]);

		const publish = useCallback(
			async (data: PresenceData<P>) => {
				try {
					await client.presence.set(data);
					// Self broadcasts do not fire the wire subscription; re-render
					// so `mine` reflects the publish.
					bump((count) => count + 1);
				} catch (error) {
					// Scope changes reject without emitting; every other failure is
					// already reported by PresenceImpl/dispatchAccepted.
					if (
						typeof error === "object" &&
						error !== null &&
						"code" in error &&
						error.code === ErrorCodes.REQUEST_SUPERSEDED
					) {
						throw error;
					}
				}
			},
			[client],
		);

		const localUserId = client.presence.localUserId;
		const mine =
			localUserId === null
				? undefined
				: (client.presence.get(localUserId) as PresenceEntry<P> | undefined);
		const peers = useMemo(
			() =>
				snapshot.filter(
					(entry) => (entry as PresenceEntry<P>).userId !== localUserId,
				) as PresenceEntry<P>[],
			[snapshot, localUserId],
		);

		return { mine, peers, publish };
	}

	function useSyncStatus(): SyncStatus {
		const client = useClient();
		const [state, setState] = useState<SyncStatus>(() => ({
			status: client.status,
			synced: client.synced,
		}));

		useEffect(() => {
			const onStatus: ClientEvents["statusChange"] = (status) => {
				// `synced` implies connected; some failure paths report only a
				// status change, so leaving connected clears it.
				setState((previous) => ({
					status,
					synced: status === "connected" && previous.synced,
				}));
			};
			const onSynced: ClientEvents["synced"] = () => {
				setState((previous) =>
					previous.synced ? previous : { ...previous, synced: true },
				);
			};
			const onDown: ClientEvents["disconnected"] = () => {
				setState((previous) =>
					previous.synced ? { ...previous, synced: false } : previous,
				);
			};
			const onReconnecting: ClientEvents["reconnecting"] = () => {
				setState((previous) =>
					previous.synced ? { ...previous, synced: false } : previous,
				);
			};
			client.on("statusChange", onStatus);
			client.on("synced", onSynced);
			client.on("disconnected", onDown);
			client.on("reconnecting", onReconnecting);
			// State may have moved between render and subscription, or the
			// provider may have switched clients: re-read the getters.
			const current: SyncStatus = {
				status: client.status,
				synced: client.synced,
			};
			setState((previous) =>
				previous.status === current.status && previous.synced === current.synced
					? previous
					: current,
			);
			return () => {
				client.off("statusChange", onStatus);
				client.off("synced", onSynced);
				client.off("disconnected", onDown);
				client.off("reconnecting", onReconnecting);
			};
		}, [client]);

		return state;
	}

	return {
		ZyncBaseProvider,
		useClient,
		useQuery,
		useListen,
		useAction,
		usePresence,
		useSyncStatus,
	};
}

// ─── Loose defaults (no generated schema) ───────────────────────────────────

const defaultBindings = createZyncBaseReact();

export const ZyncBaseProvider = defaultBindings.ZyncBaseProvider;
export const useClient = defaultBindings.useClient;
export const useQuery = defaultBindings.useQuery;
export const useListen = defaultBindings.useListen;
export const useAction = defaultBindings.useAction;
export const usePresence = defaultBindings.usePresence;
export const useSyncStatus = defaultBindings.useSyncStatus;
