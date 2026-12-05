export interface TlsFiles {
	certFile: string;
	keyFile: string;
}

export interface ZyncBaseSecurityOptions {
	allowedOrigins?: string[];
	allowLocalhost?: boolean;
	maxConnections?: number;
	maxMessagesPerSecond?: number;
	maxMessageSize?: number;
	maxQueryResponseSize?: number;
	violationThreshold?: number;
}

export interface ZyncBaseRuntimeOptions {
	/** Used for the default data directory and log labels. */
	name?: string;
	schema: string | object;
	authorization?: string;
	claims?: Record<string, string>;
	security?: ZyncBaseSecurityOptions;
	tls?: TlsFiles;
	/** Application listener. ZyncBase does not start it. */
	port?: number;
	host?: string;
	origins?: string[];
	/** `0` lets the server pick a free port; `runtime.databasePort` reports it. */
	databasePort?: number;
	databaseHost?: string;
	/** Connect to an already running server instead of spawning one. */
	databaseUrl?: string;
	dataDir?: string;
	/** Use a new temporary data directory and delete it on `stop()`. */
	ephemeral?: boolean;
	/**
	 * `false` ignores `PORT`, `HOST`, `ORIGINS`, `ZYNCBASE_*` and `TLS_*`, so a
	 * test does not pick up the developer's shell.
	 */
	env?: boolean;
	serverBin?: string;
	/**
	 * Secret for `mintToken`. When connecting to an external server, pass its
	 * configured secret; generated defaults only work for a spawned server.
	 */
	jwtSecret?: string;
	/**
	 * Secret for `mintServiceToken`/`serviceAuth`. When connecting to an
	 * external server, pass its configured secret; generated defaults only
	 * work for a spawned server.
	 */
	serviceSecret?: string;
	idleTimeoutSeconds?: number;
	quiet?: boolean;
	reset?: boolean;
}

export interface ZyncBaseRuntime {
	readonly host: string;
	readonly port: number;
	readonly origins: readonly string[];
	readonly dataDir: string;
	readonly databaseHost: string;
	readonly databasePort: number;
	readonly databaseUrl: string;
	readonly jwtSecret: string;
	readonly serviceSecret: string;
	readonly tls: TlsFiles | undefined;
	readonly config: Readonly<Record<string, unknown>>;
	readonly external: boolean;
	/** Resolves when the spawned server exits. Never resolves for external URLs. */
	readonly exited: Promise<number>;
	/**
	 * Runs `callback` during `stop()`, before the database stops. Callbacks run
	 * newest first, so register resources in the order you create them.
	 */
	onStop(callback: () => void | Promise<void>): void;
	/**
	 * Runs the `onStop` callbacks, then stops the database. Every call returns
	 * the same shutdown, so a second call waits for the first.
	 */
	stop(): Promise<void>;
	/**
	 * On SIGINT or SIGTERM, `stop()` and exit with 0, or 1 if stopping failed.
	 * Call it on one runtime per process; runtimes do not coordinate their exit.
	 */
	stopOnSignals(): void;
}

/**
 * Starts a local ZyncBase process for development. Production runs the server
 * binary or container directly.
 */
export function startZyncBase(
	options: ZyncBaseRuntimeOptions,
): Promise<ZyncBaseRuntime>;

/** CLI entry for `zyncbase dev`; the launcher passes the resolved binary. */
export function runDevCli(
	args: string[],
	options?: { serverBin?: string },
): Promise<void>;
