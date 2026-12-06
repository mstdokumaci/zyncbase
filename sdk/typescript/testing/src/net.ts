import { createServer } from "node:net";

const sleep = (ms: number): Promise<void> =>
	new Promise((resolve) => setTimeout(resolve, ms));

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
	const timeoutMs = options.timeoutMs ?? 30_000;
	const deadline = Date.now() + timeoutMs;
	const interval = options.intervalMs ?? 100;
	let timer: ReturnType<typeof setTimeout> | undefined;
	// Settles at the deadline, so a server that accepts but never answers cannot
	// hold the wait past it. A race, not an AbortSignal: test DOMs such as
	// happy-dom replace the global AbortSignal, and the native fetch rejects it.
	const expired = new Promise<undefined>((resolve) => {
		timer = setTimeout(() => resolve(undefined), timeoutMs);
	});
	try {
		while (Date.now() < deadline) {
			try {
				const response = await Promise.race([fetch(url), expired]);
				if (response?.ok) return;
			} catch {
				// The server is not accepting connections yet.
			}
			await sleep(interval);
		}
	} finally {
		clearTimeout(timer);
	}
	throw new Error(`Timed out waiting for ${options.label ?? url} at ${url}`);
}

export interface WebSocketRecorder {
	readonly sockets: WebSocket[];
	restore(): void;
}

/**
 * Records every WebSocket opened until `restore()`, so a test can drop a
 * client's transport. The SDK opens sockets through the global constructor.
 */
export function recordWebSockets(): WebSocketRecorder {
	const Native = globalThis.WebSocket;
	if (typeof Native !== "function") {
		throw new Error(
			"recordWebSockets needs a global WebSocket (Bun or Node 22+)",
		);
	}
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

/** Closes every socket recorded so far. */
export function dropSockets(recorder: WebSocketRecorder): void {
	for (const socket of recorder.sockets) socket.close();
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
