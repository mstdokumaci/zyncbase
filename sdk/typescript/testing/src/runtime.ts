import { serviceAuth as mintServiceAuth, mintToken } from "@zyncbase/backend";
import {
	type AuthConfig,
	type ClientOptions,
	createClient,
	type SchemaLike,
	type ZyncBaseClient,
} from "@zyncbase/client";
import { startZyncBase, type ZyncBaseDevOverrides } from "zyncbase/dev";
import { eventually } from "./wait.js";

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

	/** A namespace unique to this call, such as `room:019...`. */
	uniqueNamespace(prefix: string): string;
	waitFor<T>(
		label: string,
		check: () => T | Promise<T>,
		timeoutMs?: number,
	): Promise<T>;
	onStop(callback: () => void | Promise<void>): void;
	/** Disconnects tracked clients, then stops the server. Idempotent. */
	stop(): Promise<void>;
	[Symbol.asyncDispose](): Promise<void>;
}

// One runtime owns signals per process; later runtimes skip the handler.
let signalsClaimed = false;

export async function createTestRuntime(
	options: TestRuntimeOptions,
): Promise<TestRuntime> {
	const inner = await startZyncBase({
		config: options.config,
		serverBin: options.serverBin,
		test: true,
		overrides: options.overrides,
	});

	const clients: ZyncBaseClient<any, any, any>[] = [];
	let stopping: Promise<void> | undefined;

	const stop = (): Promise<void> => {
		stopping ??= (async () => {
			for (const client of [...clients].reverse()) client.disconnect();
			await inner.stop();
		})();
		return stopping;
	};

	if (!signalsClaimed) {
		signalsClaimed = true;
		inner.stopOnSignals();
	}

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
		userAuth: (auth) => ({
			token: mintToken({ secret: inner.jwtSecret, ...auth }),
		}),
		serviceAuth: (auth) =>
			mintServiceAuth({ secret: inner.serviceSecret, ...auth }),
		anonymousAuth: () => ({ anonymous: true }),
		async connect<S extends object = SchemaLike, A = never, P = never>(
			connectOptions: TestConnectOptions,
		): Promise<ZyncBaseClient<S, A, P>> {
			const { auth, ...rest } = connectOptions;
			const client = createClient<S, A, P>({
				url: inner.databaseUrl,
				auth,
				...rest,
			});
			clients.push(client);
			try {
				await client.connect();
				return client;
			} catch (error) {
				client.disconnect();
				const index = clients.indexOf(client);
				if (index !== -1) clients.splice(index, 1);
				throw error;
			}
		},
		uniqueNamespace: (prefix) => `${prefix}:${crypto.randomUUID()}`,
		waitFor: (label, check, timeoutMs) => eventually(label, check, timeoutMs),
		onStop: (callback) => inner.onStop(callback),
		stop,
		[Symbol.asyncDispose]: stop,
	};
}
