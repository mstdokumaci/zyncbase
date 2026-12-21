import { serviceAuth as mintServiceAuth, mintToken } from "@zyncbase/backend";
import {
	type AuthConfig,
	type ClientOptions,
	createClient,
	type SchemaLike,
	type ZyncBaseClient,
} from "@zyncbase/client";
import { startZyncBase, type ZyncBaseDevOverrides } from "zyncbase/dev";

export interface TestRuntimeOptions {
	/** Path to `zyncbase-config.json`. Relative paths inside it resolve against its directory. */
	config: string;
	/**
	 * Passed through to the launcher. The harness always sets `databasePort: 0`
	 * and `ephemeral: true` (unless `dataDir` is given).
	 */
	overrides?: Omit<ZyncBaseDevOverrides, "databasePort" | "ephemeral">;
	/** Server executable; defaults to the launcher's resolution. */
	serverBin?: string;
}

export type TestConnectOptions = Omit<ClientOptions, "url" | "auth"> & {
	auth: AuthConfig;
};

export interface TestRuntime {
	/** WebSocket URL of the running server. */
	readonly url: string;
	readonly databasePort: number;
	readonly dataDir: string;
	readonly jwtSecret: string;
	readonly serviceSecret: string;
	readonly statsToken: string;

	/** A user token signed with this runtime's JWT secret. */
	userAuth(options: {
		sub: string;
		claims?: Record<string, unknown>;
		ttlSeconds?: number;
	}): AuthConfig;
	/** Service auth signed with this runtime's service secret. */
	serviceAuth(options: {
		sub: string;
		claims?: Record<string, unknown>;
		ttlSeconds?: number;
	}): AuthConfig;
	anonymousAuth(): AuthConfig;

	/** Creates a client against this runtime and tracks it for cleanup. */
	connect<S extends object = SchemaLike, A = never, P = never>(
		options: TestConnectOptions,
	): Promise<ZyncBaseClient<S, A, P>>;

	/** A namespace unique to this call: `room:<uuid>` for prefix `room`. */
	uniqueNamespace(prefix: string): string;
	onStop(callback: () => void | Promise<void>): void;
	/**
	 * Runs `onStop` callbacks, disconnects tracked clients, then stops the
	 * server. Idempotent; `connect()` rejects once the clients are disconnected.
	 */
	stop(): Promise<void>;
	[Symbol.asyncDispose](): Promise<void>;
}

export async function createTestRuntime(
	options: TestRuntimeOptions,
): Promise<TestRuntime> {
	const inner = await startZyncBase({
		config: options.config,
		serverBin: options.serverBin,
		test: true,
		overrides: options.overrides,
	});

	const clients = new Set<Pick<ZyncBaseClient, "disconnect">>();
	let closed = false;
	// Registered first, so it runs after the caller's onStop callbacks and right
	// before the database stops, on stop() and on a signal alike.
	inner.onStop(() => {
		closed = true;
		for (const client of [...clients].reverse()) client.disconnect();
	});
	inner.stopOnSignals();

	return {
		get url() {
			return inner.databaseUrl;
		},
		get databasePort() {
			return inner.databasePort;
		},
		get dataDir() {
			return inner.dataDir;
		},
		get jwtSecret() {
			return inner.jwtSecret;
		},
		get serviceSecret() {
			return inner.serviceSecret;
		},
		get statsToken() {
			return inner.statsToken;
		},
		userAuth: (auth) => ({
			token: mintToken({ secret: inner.jwtSecret, ...auth }),
		}),
		serviceAuth: (auth) =>
			mintServiceAuth({ secret: inner.serviceSecret, ...auth }),
		anonymousAuth: () => ({ anonymous: true }),
		async connect<S extends object = SchemaLike, A = never, P = never>(
			connectOptions: TestConnectOptions,
		): Promise<ZyncBaseClient<S, A, P>> {
			// A client created after the disconnect step would outlive stop().
			if (closed) throw new Error("createTestRuntime: connect() after stop()");
			const { auth, ...rest } = connectOptions;
			const client = createClient<S, A, P>({
				url: inner.databaseUrl,
				auth,
				...rest,
			});
			clients.add(client);
			try {
				await client.connect();
				return client;
			} catch (error) {
				client.disconnect();
				clients.delete(client);
				throw error;
			}
		},
		uniqueNamespace: (prefix) => `${prefix}:${crypto.randomUUID()}`,
		onStop: (callback) => inner.onStop(callback),
		stop: () => inner.stop(),
		[Symbol.asyncDispose]: () => inner.stop(),
	};
}
