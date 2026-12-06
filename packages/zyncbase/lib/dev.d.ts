export interface TlsFiles {
	certFile: string;
	keyFile: string;
}

/**
 * The only changes `startZyncBase` makes to the config file. It also sets
 * `security.allowLocalhost: true`, appends the app origins to
 * `security.allowedOrigins`, and generates unset `${ZYNCBASE_*}` secrets.
 * Every override is printed at startup unless `quiet`.
 */
export interface ZyncBaseDevOverrides {
	/** Data directory, relative to the working directory. Defaults to `ZYNCBASE_DATA_DIR`. */
	dataDir?: string;
	/** Use a new temporary data directory and delete it on `stop()`. */
	ephemeral?: boolean;
	/** Remove the data directory before starting. */
	reset?: boolean;
	/**
	 * `server.port`; defaults to `ZYNCBASE_PORT`. `0` lets the server pick a
	 * free port; `runtime.databasePort` reports it. With `0`, a `warn` or
	 * `error` log level is raised to `info`, whose log line reports the port.
	 */
	databasePort?: number;
	/**
	 * Bind address for ZyncBase and the app; defaults to `HOST`. A wildcard or
	 * LAN address adds the matching LAN origins.
	 */
	host?: string;
}

export interface ZyncBaseRuntimeOptions {
	/**
	 * Path to `zyncbase-config.json`. Relative paths inside it resolve against
	 * its directory, as the server resolves them.
	 */
	config: string;
	overrides?: ZyncBaseDevOverrides;
	/** Application listener. ZyncBase does not start it. */
	port?: number;
	/**
	 * Browser origins of the application listener, also allowed by the
	 * server; defaults to `ORIGINS`.
	 */
	origins?: string[];
	/** Connect to an already running server instead of spawning one. */
	databaseUrl?: string;
	/**
	 * `false` ignores `PORT`, `HOST`, `ORIGINS` and `ZYNCBASE_*` from the
	 * shell, so a test does not pick up the developer's environment. Other
	 * `${NAME}` placeholders in the config still resolve from the shell. The
	 * binary variables (`ZYNCBASE_SERVER_BIN`, `ZYNCBASE_BINARY`,
	 * `ZYNCBASE_RELEASE_BASE_URL`, `ZYNCBASE_CACHE_DIR`) still apply.
	 */
	env?: boolean;
	/**
	 * Server executable. Defaults to `ZYNCBASE_SERVER_BIN` or
	 * `ZYNCBASE_BINARY`, then `zig-out/bin/zyncbase` in the working directory,
	 * then the release binary for this package version, downloaded on first use.
	 */
	serverBin?: string;
	/**
	 * Silences the server log and the override report. A server that fails to
	 * start still reports its last log lines in the thrown error.
	 */
	quiet?: boolean;
	/**
	 * A throwaway runtime for tests. Fills in, unless set: `env: false`,
	 * `quiet: true`, `overrides.databasePort: 0`, and `overrides.ephemeral:
	 * true` when there is no `overrides.dataDir`. Rejects `databaseUrl`.
	 */
	test?: boolean;
}

export interface ZyncBaseRuntime {
	readonly host: string;
	readonly port: number;
	readonly origins: readonly string[];
	readonly dataDir: string;
	readonly databaseHost: string;
	readonly databasePort: number;
	readonly databaseUrl: string;
	/**
	 * `authentication.jwt.secret` with placeholders resolved; signs tokens for
	 * `mintToken`. Reading it throws when the config has none or its
	 * placeholder is unset in this process.
	 */
	readonly jwtSecret: string;
	/**
	 * `authentication.service.secret`, for `mintServiceToken`/`serviceAuth`.
	 * Throws on read like `jwtSecret`.
	 */
	readonly serviceSecret: string;
	/** The config's `server.tls`, resolved; an app listener can reuse it. */
	readonly tls: TlsFiles | undefined;
	/** Whether the runtime is quiet; an app can follow it for its own logs. */
	readonly quiet: boolean;
	/**
	 * The config ZyncBase started with: the file plus the dev overrides, with
	 * absolute paths and other placeholders unresolved. External runtimes
	 * return the file as read.
	 */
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
 * Starts a local ZyncBase from a config file for development and tests.
 * Production runs the server binary or container with the same file.
 */
export function startZyncBase(
	options: ZyncBaseRuntimeOptions,
): Promise<ZyncBaseRuntime>;

/** CLI entry for `zyncbase dev`; `serverBin` skips the binary lookup. */
export function runDevCli(
	args: string[],
	options?: { serverBin?: string },
): Promise<void>;
