// Solid 2 bindings for @zyncbase/client. Every binding is a reactive view
// over an existing client primitive; see docs/reference/solid.md for the
// contract. Reactive inputs are accessors: a binding re-subscribes when the
// signals an accessor reads change, and disposes when its owner does.

import {
	type Accessor,
	type Context,
	createComponent,
	createContext,
	createEffect,
	createMemo,
	createSignal,
	type Element as SolidElement,
	untrack,
	useContext,
} from "solid-js";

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

/** State held by the accessor returned by `createQuery`. */
export interface QueryState<R> {
	data: R;
	/** Ids of rows in `data` that show a write not yet committed. */
	pending: ReadonlySet<string>;
	isLoading: boolean;
	error: ZyncBaseError | null;
}

/** State held by the accessor returned by `createListen`. */
export interface ListenState<V> {
	value: V;
	/** Whether `value` shows a write not yet committed. */
	isPending: boolean;
	isLoading: boolean;
	error: ZyncBaseError | null;
}

/** State held by the accessor returned by `createPresence`. */
export interface PresenceState<P> {
	mine: PresenceEntry<P> | undefined;
	peers: PresenceEntry<P>[];
}

/** Bound action caller returned by `createAction`. */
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
const EMPTY_PEERS: never[] = [];

// ─── Shared provider context ─────────────────────────────────────────────────

/** The loose client type every factory's provider stores. */
type AnyClient = ZyncBaseClient<SchemaLike, unknown, unknown>;

// One context for every factory: generated bindings and the default bindings
// must resolve the same provider.
const SharedClientContext = createContext<AnyClient | null>(null);

/** Nearest ZyncBase client, or `null` outside `<ZyncBaseProvider>`. */
export function useOptionalClient(): AnyClient | null {
	return useContext(SharedClientContext);
}

const PROVIDER_HELP =
	"from @zyncbase/client/solid. See https://docs.zyncbase.dev/reference/solid.";

// ─── Factory ─────────────────────────────────────────────────────────────────

/**
 * Creates a typed set of Solid bindings. Apps with a generated schema call
 * this once: `createZyncBaseSolid<ZyncBaseSchema, ZyncBaseActions, ZyncBasePresence>()`.
 * The module-level exports are the same bindings with loose types.
 *
 * Unlike the React bindings there is no client-swap semantics: a context
 * value is read once when a binding is created, so the client is fixed for
 * the subtree's lifetime. Swap clients by remounting the provider subtree.
 */
export function createZyncBaseSolid<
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
		children?: SolidElement;
	}) {
		createEffect(
			() => [props.client, props.onError] as const,
			([client, onError]) => {
				if (onError === undefined) return;
				const listener: ClientEvents["error"] = (error) => {
					onError(error);
				};
				client.on("error", listener);
				return () => {
					client.off("error", listener);
				};
			},
			{ ssrSource: "client" },
		);
		return createComponent(ClientContext, {
			get value() {
				return props.client;
			},
			get children() {
				return props.children;
			},
		});
	}

	function useClient(): Client {
		const client = useContext(ClientContext);
		if (client === null) {
			throw new Error(
				`ZyncBase Solid bindings must be used inside <ZyncBaseProvider client={...}> ${PROVIDER_HELP}`,
			);
		}
		return client;
	}

	function createQuery<C extends CollectionsOf<S>>(
		collection: C,
		options: () => SubscribeOptions<S, C> | undefined,
	): Accessor<QueryState<QueryRows<S, C>>> {
		const client = useClient();
		const [state, setState] = createSignal<QueryState<QueryRows<S, C>>>(
			untrack(() => options()) === undefined
				? {
						data: EMPTY_ROWS,
						pending: NO_PENDING,
						isLoading: false,
						error: null,
					}
				: {
						data: EMPTY_ROWS,
						pending: NO_PENDING,
						isLoading: true,
						error: null,
					},
		);
		const queryKey = createMemo(() => {
			const opts = options();
			return opts === undefined ? null : stableStringify([collection, opts]);
		});
		createEffect(
			() => queryKey(),
			(key) => {
				const subscribedOptions = untrack(options);
				if (key === null || subscribedOptions === undefined) {
					setState({
						data: EMPTY_ROWS,
						pending: NO_PENDING,
						isLoading: false,
						error: null,
					});
					return;
				}
				// A new registration starts loading; stale rows belong to the old one.
				setState({
					data: EMPTY_ROWS,
					pending: NO_PENDING,
					isLoading: true,
					error: null,
				});
				const handle = client.store.subscribe(
					collection,
					subscribedOptions,
					(data, { pending }) =>
						setState({ data, pending, isLoading: false, error: null }),
					{
						// Registration failure or a replay drop: stale rows must go.
						onError: (error) =>
							setState({
								data: EMPTY_ROWS,
								pending: NO_PENDING,
								isLoading: false,
								error,
							}),
					},
				);
				return () => {
					handle.unsubscribe();
				};
			},
			{ ssrSource: "client" },
		);
		return state;
	}

	function createListen<const Pth extends Parameters<Store<S>["listen"]>[0]>(
		path: () => Pth,
	): Accessor<ListenState<ListenValue<S, Pth>>> {
		const client = useClient();
		const [state, setState] = createSignal<ListenState<ListenValue<S, Pth>>>({
			value: undefined,
			isPending: false,
			isLoading: true,
			error: null,
		});
		const listenKey = createMemo(() => stableStringify(path()));
		createEffect(
			() => listenKey(),
			() => {
				const listenedPath = untrack(path);
				setState({
					value: undefined,
					isPending: false,
					isLoading: true,
					error: null,
				});
				const handle = client.store.listen(
					listenedPath,
					(value, { pending }) =>
						setState({
							value,
							isPending: pending,
							isLoading: false,
							error: null,
						}),
					{
						// Registration failure or a replay drop: the stale value must go.
						onError: (error) =>
							setState({
								value: undefined,
								isPending: false,
								isLoading: false,
								error,
							}),
					},
				);
				return () => {
					handle.unlisten();
				};
			},
			{ ssrSource: "client" },
		);
		return state;
	}

	function createAction<K extends ActionName<A>>(
		name: K,
		options?: ActionCallOptions | (() => ActionCallOptions | undefined),
	): BoundAction<A, K> {
		const client = useClient();
		const call = client.actions.call.bind(client.actions) as unknown as (
			action: string,
			params?: Record<string, unknown>,
			callOptions?: ActionCallOptions,
		) => Promise<unknown>;
		return ((
			params?: Record<string, unknown>,
			callOptions?: ActionCallOptions,
		) =>
			call(
				name,
				params,
				callOptions ??
					(typeof options === "function"
						? untrack(() => (options as () => ActionCallOptions | undefined)())
						: options),
			)) as unknown as BoundAction<A, K>;
	}

	function createPresence(
		state?: () => PresenceData<P> | undefined,
	): Accessor<PresenceState<P>> {
		const client = useClient();
		const [peers, setPeers] = createSignal<PresenceEntry<P>[]>(EMPTY_PEERS);

		createEffect(
			() => client,
			(presenceClient) => {
				let disposed = false;
				let unsubscribe: (() => Promise<void>) | null = null;
				presenceClient.presence
					.subscribe((entries) => {
						if (!disposed) setPeers(entries);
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
			},
			{ ssrSource: "client" },
		);

		// One layer per binding: value updates keep the layer's precedence.
		let layer: PresenceLayer<P> | null = null;
		createEffect(
			() => client,
			(presenceClient) => {
				const created = presenceClient.presence.layer(
					state === undefined ? undefined : untrack(() => state()),
				);
				layer = created;
				return () => {
					created.dispose();
					if (layer === created) layer = null;
				};
			},
			{ ssrSource: "client" },
		);
		if (state !== undefined) {
			const readState = state;
			createEffect(
				() => readState(),
				(data) => {
					layer?.set(data);
				},
				{ ssrSource: "client" },
			);
		}

		return createMemo(() => {
			const localUserId = client.presence.localUserId;
			const mine =
				localUserId === null ? undefined : client.presence.get(localUserId);
			return { mine, peers: peers() };
		});
	}

	function createSyncStatus(): Accessor<SyncStatus> {
		const client = useClient();
		// Seeded synchronously so server rendering reads the current status.
		const [status, setStatus] = createSignal<SyncStatus>(client.syncStatus);
		createEffect(
			() => client,
			(statusClient) => {
				setStatus(statusClient.syncStatus);
				const listener: ClientEvents["syncStatus"] = (next) => {
					setStatus(next);
				};
				statusClient.on("syncStatus", listener);
				return () => {
					statusClient.off("syncStatus", listener);
				};
			},
			{ ssrSource: "client" },
		);
		return status;
	}

	return {
		ZyncBaseProvider,
		useClient,
		createQuery,
		createListen,
		createAction,
		createPresence,
		createSyncStatus,
	};
}

// ─── Loose defaults (no generated schema) ────────────────────────────────────

const defaultBindings = createZyncBaseSolid();

export const ZyncBaseProvider = defaultBindings.ZyncBaseProvider;
export const useClient = defaultBindings.useClient;
export const createQuery = defaultBindings.createQuery;
export const createListen = defaultBindings.createListen;
export const createAction = defaultBindings.createAction;
export const createPresence = defaultBindings.createPresence;
export const createSyncStatus = defaultBindings.createSyncStatus;
