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
	databasePort?: number;
	databaseHost?: string;
	/** Connect to an already running server instead of spawning one. */
	databaseUrl?: string;
	dataDir?: string;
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
	stop(): Promise<void>;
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
