import { createServer } from "node:net";

/** Reserves and releases a free localhost port. */
export async function freePort(): Promise<number> {
	const probe = createServer();
	await new Promise<void>((resolve, reject) => {
		probe.once("error", reject);
		probe.listen(0, "127.0.0.1", resolve);
	});
	const address = probe.address();
	if (!address || typeof address === "string") throw new Error("No port");
	await new Promise<void>((resolve, reject) =>
		probe.close((error) => (error ? reject(error) : resolve())),
	);
	return address.port;
}

export interface WaitForHttpOptions {
	timeoutMs?: number;
	intervalMs?: number;
	label?: string;
}

/** Polls a URL until it answers 2xx. */
export async function waitForHttp(
	url: string,
	options: WaitForHttpOptions = {},
): Promise<void> {
	const deadline = Date.now() + (options.timeoutMs ?? 30_000);
	const interval = options.intervalMs ?? 100;
	while (Date.now() < deadline) {
		try {
			const response = await fetch(url);
			if (response.ok) return;
		} catch {}
		await Bun.sleep(interval);
	}
	throw new Error(`Timed out waiting for ${options.label ?? url} at ${url}`);
}

/** Polls a check until it returns a truthy value. */
export async function eventually<T>(
	label: string,
	check: () => T | Promise<T>,
	timeoutMs = 10_000,
): Promise<T> {
	const deadline = Date.now() + timeoutMs;
	while (Date.now() < deadline) {
		const value = await check();
		if (value) return value;
		await Bun.sleep(50);
	}
	throw new Error(`Timed out: ${label}`);
}

/**
 * Records every WebSocket opened until `restore()`, so a test can drop a
 * client's transport. The SDK opens sockets through the global constructor.
 */
export function recordWebSockets(): {
	sockets: WebSocket[];
	restore: () => void;
} {
	const Native = globalThis.WebSocket;
	const sockets: WebSocket[] = [];
	globalThis.WebSocket = class extends Native {
		constructor(url: string | URL, protocols?: string | string[]) {
			super(url, protocols);
			sockets.push(this);
		}
	} as typeof WebSocket;
	return {
		sockets,
		restore: () => {
			globalThis.WebSocket = Native;
		},
	};
}

/** Decodes a JWT payload without verifying it. Test diagnostics only. */
export function decodeJwt(token: string): Record<string, unknown> {
	const payload = token.split(".")[1];
	if (!payload) throw new Error("Not a JWT");
	return JSON.parse(Buffer.from(payload, "base64url").toString()) as Record<
		string,
		unknown
	>;
}

const INHERITED_RUNTIME_ENV = [
	"ZYNCBASE_URL",
	"ZYNCBASE_JWT_SECRET",
	"ZYNCBASE_SERVICE_SECRET",
	"ZYNCBASE_HOST",
	"ZYNCBASE_QUIET",
	"ZYNCBASE_SERVER_BIN",
	"ZYNCBASE_BINARY",
	"TLS_CERT",
	"TLS_KEY",
	"ORIGINS",
	"HOST",
] as const;

/** Removes runtime overrides inherited from the developer shell. */
export function clearInheritedRuntimeEnv(): void {
	for (const key of INHERITED_RUNTIME_ENV) delete process.env[key];
}

/** Builds a child environment with runtime overrides removed. */
export function isolatedRuntimeEnv(
	overrides: Record<string, string | undefined>,
): Record<string, string | undefined> {
	const env: Record<string, string | undefined> = { ...process.env };
	for (const key of INHERITED_RUNTIME_ENV) delete env[key];
	return { ...env, ...overrides };
}
