import {
	type ActionContext,
	type ActionHandler,
	type ActionName,
	type ActionParams,
	type ActionReturns,
	type ClientOptions,
	createClient,
	type SchemaLike,
	type ZyncBaseClient,
} from "@zyncbase/client";

export type ActionWorkerHandler<A, K extends string> = [A] extends [never]
	? ActionHandler
	: (
			ctx: ActionContext,
			params: ActionParams<A, K>,
			// biome-ignore lint/suspicious/noConfusingVoidType: async action handlers may return nothing.
		) => ActionReturns<A, K> | Promise<ActionReturns<A, K>> | void;

export type ActionWorkerHandlers<A> = {
	[K in ActionName<A>]?: ActionWorkerHandler<A, K>;
};

export interface ActionWorker<
	S extends object = SchemaLike,
	A = never,
	P = never,
> {
	/** Connected client. Store and presence calls use the configured namespaces. */
	readonly client: ZyncBaseClient<S, A, P>;
	/**
	 * Registers every handler and resolves when the server accepts them.
	 * On failure the worker disconnects so no partial registration is left
	 * behind.
	 */
	register(handlers: ActionWorkerHandlers<A>): Promise<void>;
	/** Disconnects the worker; registrations are removed with the connection. */
	stop(): Promise<void>;
}

/**
 * Registers a handler map on a connected client without changing its
 * connection lifecycle. Use this when the application owns the client.
 */
export async function registerActionHandlers<
	S extends object = SchemaLike,
	A = never,
	P = never,
>(
	client: ZyncBaseClient<S, A, P>,
	handlers: ActionWorkerHandlers<A>,
): Promise<void> {
	for (const [name, handler] of Object.entries(handlers)) {
		if (!handler) continue;
		await client.actions.handle(name as ActionName<A>, handler as never);
	}
}

/**
 * Creates and connects a single-namespace action worker. Use
 * `createActionWorkerPool` when one process serves many namespaces.
 */
export async function createActionWorker<
	S extends object = SchemaLike,
	A = never,
	P = never,
>(options: ClientOptions): Promise<ActionWorker<S, A, P>> {
	const client = createClient<S, A, P>(options);
	try {
		await client.connect();
	} catch (error) {
		client.disconnect();
		throw error;
	}

	let stopped = false;
	return {
		client,
		async register(handlers) {
			try {
				await registerActionHandlers(client, handlers);
			} catch (error) {
				client.disconnect();
				throw error;
			}
		},
		async stop() {
			if (stopped) return;
			stopped = true;
			client.disconnect();
		},
	};
}
