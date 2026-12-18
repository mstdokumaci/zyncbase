import {
	type ActionContext,
	ActionError,
	type ActionHandler,
	type ActionName,
	type SchemaLike,
	type ZyncBaseClient,
} from "@zyncbase/client";
import type { ActionWorkerHandlers } from "./worker.js";
import { createActionWorkerPool } from "./worker-pool.js";

/** One namespace's handlers and the client they use for store and presence access. */
export interface DispatcherEntry<
	S extends object = SchemaLike,
	A = never,
	P = never,
> {
	/** Client bound to the namespace. A permanent disconnect drops and stops the entry. */
	client: ZyncBaseClient<S, A, P>;
	handlers: ActionWorkerHandlers<A>;
	/** Cleanup before the dispatcher disconnects `client`. */
	stop?: () => void | Promise<void>;
}

export interface ActionDispatcherOptions<
	S extends object = SchemaLike,
	A = never,
	P = never,
> {
	/** Connected service-session client; `storeNamespace: null` is enough. */
	client: ZyncBaseClient<S, A, P>;
	/** Namespace pattern the dispatcher serves, e.g. `room:*`. */
	pattern: string;
	/** Actions registered for the pattern. */
	actions: readonly ActionName<A>[];
	/**
	 * Start serving a namespace. The namespace comes from callers, so validate
	 * it before using it. Throwing fails the call with `NO_ACTION_WORKER`.
	 */
	start: (namespace: string) => Promise<DispatcherEntry<S, A, P>>;
	/** Maximum namespaces served at once. Defaults to unbounded. */
	maxWorkers?: number;
	/** Time without calls before an entry may be stopped. Defaults to 10 minutes. */
	idleMs?: number;
	/** Sweep interval; 0 sweeps only through `sweep()`. Defaults to 60 seconds. */
	sweepIntervalMs?: number;
	/** Checked for an idle entry with no calls in flight. Defaults to true. */
	canEvict?: (
		namespace: string,
		entry: DispatcherEntry<S, A, P>,
	) => boolean | Promise<boolean>;
	onError?: (error: unknown, namespace: string) => void;
}

export interface ActionDispatcher {
	/** Namespaces currently served. */
	readonly size: number;
	/** Stop idle entries that pass `canEvict`. */
	sweep(): Promise<void>;
	/**
	 * Stop new forwards, wait for in-flight calls, then stop every entry.
	 * The dispatcher's own `client` stays connected; the caller owns it.
	 */
	stop(): Promise<void>;
}

interface PooledEntry<S extends object, A, P> {
	entry: DispatcherEntry<S, A, P>;
	closed: Promise<void>;
	stop(): Promise<void>;
}

/**
 * Serve every namespace matching `pattern` from one service connection: the
 * dispatcher registers `actions` for the pattern, starts an entry the first
 * time a namespace is called, and routes each call to that entry's handler.
 */
export async function createActionDispatcher<
	S extends object = SchemaLike,
	A = never,
	P = never,
>(options: ActionDispatcherOptions<S, A, P>): Promise<ActionDispatcher> {
	const inFlight = new Map<string, number>();
	const pool = createActionWorkerPool<string, PooledEntry<S, A, P>>({
		start: async (namespace) => {
			const entry = await options.start(namespace);
			return {
				entry,
				closed: permanentDisconnect(entry.client),
				async stop() {
					try {
						await entry.stop?.();
					} finally {
						entry.client.disconnect();
					}
				},
			};
		},
		maxWorkers: options.maxWorkers,
		idleMs: options.idleMs,
		sweepIntervalMs: options.sweepIntervalMs,
		onError: options.onError,
		canEvict: async (namespace, pooled) => {
			if ((inFlight.get(namespace) ?? 0) > 0) return false;
			return options.canEvict
				? await options.canEvict(namespace, pooled.entry)
				: true;
		},
	});

	async function dispatch(
		name: string,
		ctx: ActionContext,
		params: Record<string, unknown>,
	): Promise<unknown> {
		const namespace = ctx.namespace;
		let pooled: PooledEntry<S, A, P>;
		try {
			pooled = await pool.acquire(namespace);
		} catch (error) {
			options.onError?.(error, namespace);
			throw new ActionError(
				"NO_ACTION_WORKER",
				"No worker could start for this namespace",
			);
		}
		const handler = (pooled.entry.handlers as Record<string, unknown>)[name];
		if (typeof handler !== "function") {
			throw new ActionError(
				"NO_ACTION_WORKER",
				`No handler for "${name}" in this namespace`,
			);
		}
		return await (handler as ActionHandler)(ctx, params);
	}

	const wrappers: Record<string, ActionHandler> = {};
	for (const name of options.actions) {
		wrappers[name] = async (ctx, params) => {
			const namespace = ctx.namespace;
			inFlight.set(namespace, (inFlight.get(namespace) ?? 0) + 1);
			try {
				return await dispatch(name, ctx, params);
			} finally {
				const left = (inFlight.get(namespace) ?? 1) - 1;
				if (left === 0) inFlight.delete(namespace);
				else inFlight.set(namespace, left);
			}
		};
	}

	try {
		await options.client.actions.handleAll(
			wrappers as ActionWorkerHandlers<A>,
			{ pattern: options.pattern },
		);
	} catch (error) {
		await pool.stop();
		throw error;
	}

	let stopping: Promise<void> | undefined;
	return {
		get size() {
			return pool.size;
		},
		sweep: () => pool.sweep(),
		stop() {
			stopping ??= (async () => {
				try {
					await options.client.actions.drain();
				} finally {
					await pool.stop();
				}
			})();
			return stopping;
		},
	};
}

/** Resolves when the client stops reconnecting. */
function permanentDisconnect<S extends object, A, P>(
	client: ZyncBaseClient<S, A, P>,
): Promise<void> {
	if (client.status === "disconnected") return Promise.resolve();
	return new Promise((resolve) => {
		client.on("disconnected", (detail) => {
			if (!detail.retryable) resolve();
		});
	});
}
