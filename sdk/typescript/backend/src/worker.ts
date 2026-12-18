import {
	type ActionHandlers,
	type ActionRegisterOptions,
	type ClientOptions,
	createClient,
	type SchemaLike,
	type TypedActionHandler,
	type ZyncBaseClient,
} from "@zyncbase/client";

export type ActionWorkerHandler<A, K extends string> = TypedActionHandler<A, K>;

export type ActionWorkerHandlers<A> = ActionHandlers<A>;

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
	/**
	 * Stops new forwards, waits for in-flight handlers (up to the 10s action
	 * deadline), then disconnects.
	 */
	stop(): Promise<void>;
}

/**
 * Registers a handler map on a connected client with one `ActionRegister`,
 * without changing its connection lifecycle. Use this when the application
 * owns the client.
 */
export async function registerActionHandlers<
	S extends object = SchemaLike,
	A = never,
	P = never,
>(
	client: ZyncBaseClient<S, A, P>,
	handlers: ActionWorkerHandlers<A>,
	options?: ActionRegisterOptions,
): Promise<void> {
	await client.actions.handleAll(handlers, options);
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

	let stopping: Promise<void> | undefined;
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
		stop() {
			stopping ??= (async () => {
				try {
					await client.actions.drain();
				} finally {
					client.disconnect();
				}
			})();
			return stopping;
		},
	};
}
