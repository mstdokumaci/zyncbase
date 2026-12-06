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
	const deadline = Date.now() + (options.timeoutMs ?? 30_000);
	const interval = options.intervalMs ?? 100;
	while (Date.now() < deadline) {
		try {
			// Bounded by the deadline: a server that accepts but never answers
			// must not hold the wait past timeoutMs.
			const response = await fetch(url, {
				signal: AbortSignal.timeout(Math.max(1, deadline - Date.now())),
			});
			if (response.ok) return;
		} catch {
			// Not accepting connections yet, or the request hit the deadline.
		}
		await sleep(interval);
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
