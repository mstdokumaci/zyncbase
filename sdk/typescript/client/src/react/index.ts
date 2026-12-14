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
	useRef,
	useState,
	useSyncExternalStore,
} from "react";

import type { ZyncBaseClient } from "../client.js";
import type { ZyncBaseError } from "../errors.js";
import { stableStringify } from "../stable_stringify.js";
import type {
	ActionCallOptions,
	ActionName,
	ActionParams,
	ActionReturns,
	ClientEvents,
	CollectionsOf,
	ListenHandle,
	Presence,
	PresenceEntry,
	PresenceLayer,
	QueryOptionsFor,
	SchemaLike,
	Store,
	SubscriptionHandle,
	SyncStatus,
} from "../types.js";

export type { SyncStatus } from "../types.js";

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

type QueryRows<S extends object, C extends string> = ReturnType<
	SubscriptionHandle<S, C>["getSnapshot"]
>;
type ListenValue<S extends object, P> = ReturnType<
	ListenHandle<S, P>["getSnapshot"]
>;
type SubscribeOptions<
	S extends object,
	C extends CollectionsOf<S>,
> = QueryOptionsFor<S, C>;
type PresenceData<P> = Parameters<Presence<P>["set"]>[0];

const EMPTY_ROWS: never[] = [];
const NO_PENDING: ReadonlySet<string> = new Set();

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
		const key =
			options === "skip" ? null : stableStringify([collection, options]);
		const [state, setState] = useState<{
			client: Client;
			key: string;
			data: QueryRows<S, C>;
			pending: ReadonlySet<string>;
			error: ZyncBaseError | null;
		} | null>(null);

		// biome-ignore lint/correctness/useExhaustiveDependencies: canonical key fully describes the subscription; object identity must not re-subscribe.
		useEffect(() => {
			if (key === null) return;
			const handle = client.store.subscribe(
				collection,
				options as SubscribeOptions<S, C>,
				(data, { pending }) =>
					setState({ client, key, data, pending, error: null }),
				{
					// Registration failure or a replay drop: stale rows must go.
					onError: (error) =>
						setState({
							client,
							key,
							data: EMPTY_ROWS,
							pending: NO_PENDING,
							error,
						}),
				},
			);
			return () => {
				handle.unsubscribe();
				// Results belong to this registration; a later one for the key starts loading.
				setState(null);
			};
		}, [client, key]);

		// Loading ends on the first delivery: the store delivers before `ready`.
		if (state?.client === client && state.key === key) {
			const { data, pending, error } = state;
			return { data, pending, isLoading: false, error };
		}
		return {
			data: EMPTY_ROWS,
			pending: NO_PENDING,
			isLoading: key !== null,
			error: null,
		};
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
			error: ZyncBaseError | null;
		} | null>(null);

		// biome-ignore lint/correctness/useExhaustiveDependencies: serialized path fully describes the registration.
		useEffect(() => {
			const handle = client.store.listen(
				path,
				(value, { pending }) =>
					setState({ client, key, value, isPending: pending, error: null }),
				{
					// Registration failure or a replay drop: the stale value must go.
					onError: (error) =>
						setState({
							client,
							key,
							value: undefined,
							isPending: false,
							error,
						}),
				},
			);
			return () => {
				handle.unlisten();
				setState(null);
			};
		}, [client, key]);

		if (state?.client === client && state.key === key) {
			const { value, isPending, error } = state;
			return { value, isPending, isLoading: false, error };
		}
		return { value: undefined, isPending: false, isLoading: true, error: null };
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

	function usePresence(state?: PresenceData<P>): {
		mine: PresenceEntry<P> | undefined;
		peers: PresenceEntry<P>[];
	} {
		const client = useClient();
		// Client-tagged, so a provider swap never shows the previous client's peers.
		const [snapshot, setSnapshot] = useState<{
			client: Client;
			peers: PresenceEntry<P>[];
		} | null>(null);
		const stateRef = useRef(state);
		stateRef.current = state;
		const stateKey = state === undefined ? null : stableStringify(state);
		const layerRef = useRef<PresenceLayer<P> | null>(null);

		useEffect(() => {
			let disposed = false;
			let unsubscribe: (() => Promise<void>) | null = null;
			client.presence
				.subscribe((peers) => {
					if (!disposed) setSnapshot({ client, peers });
				})
				.then(
					(stop) => {
						if (disposed) void stop().catch(() => {});
						else unsubscribe = stop;
					},
					// Already reported on the client's `error` event.
					() => {},
				);
			return () => {
				disposed = true;
				void unsubscribe?.().catch(() => {});
			};
		}, [client]);

		// Register once per client: value updates must not reorder layers.
		useEffect(() => {
			const layer = client.presence.layer(stateRef.current);
			layerRef.current = layer;
			return () => layer.dispose();
		}, [client]);

		// Value updates keep the layer's original precedence.
		useEffect(() => {
			layerRef.current?.set(stateKey === null ? undefined : stateRef.current);
		}, [stateKey]);

		const localUserId = client.presence.localUserId;
		const mine =
			localUserId === null ? undefined : client.presence.get(localUserId);
		const peers = snapshot?.client === client ? snapshot.peers : EMPTY_ROWS;

		return { mine, peers };
	}

	function useSyncStatus(): SyncStatus {
		const client = useClient();
		const subscribe = useCallback(
			(notify: () => void) => {
				client.on("syncStatus", notify);
				return () => client.off("syncStatus", notify);
			},
			[client],
		);
		const read = () => client.syncStatus;
		return useSyncExternalStore(subscribe, read, read);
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
