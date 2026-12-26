import { afterEach, beforeEach, describe, expect, test } from "bun:test";
import { getOrCreateAnonymousSubject, resetInMemorySubject } from "./anonymous";
import { createClient, ZyncBaseClient } from "./client";
import { WireMessageType } from "./connection_wire";
import { packDocId, unpackDocId } from "./doc_id";
import { ErrorCodes, ZyncBaseError } from "./errors";
import {
	decodeSent,
	encodeToBuffer,
	installMockFetchTicket,
	installMockWs,
	MockWebSocket,
	restoreFetch,
	TEST_USER_ID,
	triggerNamespaceOk,
	triggerSchemaSync,
} from "./test-helpers";
import type { ClientOptions, JsonValue } from "./types";

let mockWs: MockWebSocket;
const OriginalWebSocket = globalThis.WebSocket;

function installMockWebSocket() {
	mockWs = new MockWebSocket();
	installMockWs(mockWs);
}

function restoreWebSocket() {
	(globalThis as unknown as { WebSocket: unknown }).WebSocket =
		OriginalWebSocket;
}

const defaultOptions: ClientOptions = {
	url: "ws://localhost:3000",
	auth: { anonymous: true },
	reconnect: false,
	liveness: { enabled: false },
};

beforeEach(() => {
	installMockFetchTicket();
});

afterEach(() => {
	restoreFetch();
});

describe("createClient", () => {
	test("returns a ZyncBaseClient instance without connecting", () => {
		const client = createClient(defaultOptions);
		expect(client).toBeInstanceOf(ZyncBaseClient);
		expect(client.store).toBeDefined();
		expect(client.utils).toBeDefined();
		expect(typeof client.utils.id).toBe("function");
	});

	test("does not open a WebSocket before connect() is called", () => {
		let wsCreated = false;
		(globalThis as unknown as { WebSocket: unknown }).WebSocket = class {
			static OPEN = 1;
			constructor() {
				wsCreated = true;
			}
		};
		createClient(defaultOptions);
		expect(wsCreated).toBe(false);
		restoreWebSocket();
	});
});

describe("ZyncBaseClient", () => {
	test("connect() returns a Promise<void> that resolves on SchemaSync", async () => {
		installMockWebSocket();
		const client = createClient(defaultOptions);
		const p = client.connect();
		await new Promise((r) => setTimeout(r, 0));
		mockWs.triggerOpen();
		triggerNamespaceOk(mockWs);
		triggerSchemaSync(mockWs);
		await expect(p).resolves.toBeUndefined();
		client.disconnect();
		restoreWebSocket();
	});

	test("storeNamespace null skips the store scope handshake", async () => {
		installMockWebSocket();
		const client = createClient({ ...defaultOptions, storeNamespace: null });
		const p = client.connect();
		await new Promise((r) => setTimeout(r, 0));
		mockWs.triggerOpen();
		await new Promise((r) => setTimeout(r, 0));
		expect(mockWs.sentMessages).toHaveLength(0);
		triggerSchemaSync(mockWs);
		await p;
		expect(client.synced).toBe(true);
		expect(client.status).toBe("connected");
		expect(client.presenceNamespace).toBeNull();
		client.disconnect();
		restoreWebSocket();
	});

	test("disconnect() closes the socket", async () => {
		installMockWebSocket();
		const client = createClient(defaultOptions);
		const p = client.connect();
		await new Promise((r) => setTimeout(r, 0));
		mockWs.triggerOpen();
		triggerNamespaceOk(mockWs);
		triggerSchemaSync(mockWs);
		await p;
		client.disconnect();
		expect(mockWs.readyState).toBe(MockWebSocket.CLOSED);
		restoreWebSocket();
	});

	test("disconnect() while idle is a no-op", () => {
		const client = createClient(defaultOptions);
		const events: string[] = [];
		client.on("disconnected", () => events.push("disconnected"));
		client.disconnect();
		expect(events).toHaveLength(0);
		expect(client.status).toBe("disconnected");
	});

	test("signOut() disconnects and the next connect uses a new anonymous subject", async () => {
		resetInMemorySubject();
		if (typeof localStorage !== "undefined") localStorage.clear();
		const subjects: string[] = [];
		installMockFetchTicket({
			onRequest: (init) => {
				subjects.push(
					(JSON.parse(init.body as string) as { anonymousSubject: string })
						.anonymousSubject,
				);
			},
		});
		installMockWebSocket();
		const client = createClient(defaultOptions);
		const disconnected: string[] = [];
		client.on("disconnected", (detail) => disconnected.push(detail.code));

		const p = client.connect();
		await new Promise((r) => setTimeout(r, 0));
		mockWs.triggerOpen();
		triggerNamespaceOk(mockWs);
		triggerSchemaSync(mockWs);
		await p;
		expect(subjects).toHaveLength(1);

		client.signOut();
		expect(disconnected).toContain("CLIENT_DISCONNECT");
		if (typeof localStorage !== "undefined") {
			expect(localStorage.getItem("zyncbase_anon_subject")).toBeNull();
		}

		const p2 = client.connect();
		await new Promise((r) => setTimeout(r, 0));
		mockWs.triggerOpen();
		await handshakeNamespaces(mockWs);
		triggerSchemaSync(mockWs);
		await p2;
		expect(subjects).toHaveLength(2);
		expect(subjects[1]).not.toBe(subjects[0]);

		client.disconnect();
		restoreWebSocket();
	});

	test("signOut() while idle still clears the anonymous subject", () => {
		resetInMemorySubject();
		if (typeof localStorage !== "undefined") localStorage.clear();
		const first = getOrCreateAnonymousSubject();
		const client = createClient(defaultOptions);
		client.signOut();
		expect(client.status).toBe("disconnected");
		if (typeof localStorage !== "undefined") {
			expect(localStorage.getItem("zyncbase_anon_subject")).toBeNull();
		}
		expect(getOrCreateAnonymousSubject()).not.toBe(first);
	});

	test("on(event, cb) delegates to ConnectionManager: 'connected' fires", async () => {
		installMockWebSocket();
		const client = createClient(defaultOptions);
		const events: string[] = [];
		client.on("connected", () => events.push("connected"));
		const p = client.connect();
		await new Promise((r) => setTimeout(r, 0));
		mockWs.triggerOpen();
		triggerNamespaceOk(mockWs);
		triggerSchemaSync(mockWs);
		await p;
		expect(events).toContain("connected");
		client.disconnect();
		restoreWebSocket();
	});

	/** Poll until `cond` holds: inbound processing is a chained async pipeline. */
	async function waitFor(cond: () => boolean, timeoutMs = 500): Promise<void> {
		const start = Date.now();
		while (!cond()) {
			if (Date.now() - start > timeoutMs) {
				throw new Error("waitFor: condition not met in time");
			}
			await new Promise((r) => setTimeout(r, 5));
		}
	}

	/**
	 * Reply to the namespace handshake with whatever id the connection actually
	 * used (reconnects continue the id sequence, so it is not always 1).
	 */
	async function handshakeNamespaces(ws: MockWebSocket): Promise<void> {
		const handshake = decodeSent(ws.sentMessages.at(-1) as Uint8Array) as {
			id: number;
			type: number;
		};
		expect(handshake.type).toBe(WireMessageType.StoreSetNamespace);
		ws.triggerMessage(
			encodeToBuffer({
				type: "ok",
				id: handshake.id,
				userId: packDocId(TEST_USER_ID),
			}),
		);
		await new Promise((r) => setTimeout(r, 0));
	}

	test("lifecycle: first connect emits connected + synced, a reconnect adds reconnected", async () => {
		installMockWebSocket();
		const client = createClient({
			...defaultOptions,
			reconnect: true,
			reconnectDelay: 10,
		});
		const events: string[] = [];
		client.on("connected", () => events.push("connected"));
		client.on("reconnected", () => events.push("reconnected"));
		client.on("synced", () => events.push("synced"));

		expect(client.status).toBe("disconnected");
		const p = client.connect();
		await new Promise((r) => setTimeout(r, 0));
		expect(client.status).toBe("connecting");
		mockWs.triggerOpen();
		await handshakeNamespaces(mockWs);
		triggerSchemaSync(mockWs);
		await p;
		expect(client.status).toBe("connected");
		expect(events).toEqual(["connected", "synced"]);

		// Drop the socket: the SDK reconnects on the configured backoff.
		mockWs.triggerClose(1006, "Abnormal closure");
		expect(client.status).not.toBe("connected");
		// Wait for the reconnect to acquire its ticket and wire up the socket.
		await waitFor(() => client.status === "connecting");
		await new Promise((r) => setTimeout(r, 10));
		mockWs.triggerOpen();
		await handshakeNamespaces(mockWs);
		triggerSchemaSync(mockWs);
		await waitFor(() => events.length === 5);

		expect(client.status).toBe("connected");
		expect(events).toEqual([
			"connected",
			"synced",
			"connected",
			"reconnected",
			"synced",
		]);
		client.disconnect();
		restoreWebSocket();
	});

	test("syncStatus follows status and restore completion without repeats", async () => {
		installMockWebSocket();
		const client = createClient({
			...defaultOptions,
			reconnect: true,
			reconnectDelay: 10,
		});
		const seen: string[] = [];
		client.on("syncStatus", ({ status, synced }) =>
			seen.push(`${status}${synced ? "+synced" : ""}`),
		);

		const p = client.connect();
		await new Promise((r) => setTimeout(r, 0));
		mockWs.triggerOpen();
		await handshakeNamespaces(mockWs);
		triggerSchemaSync(mockWs);
		await p;
		expect(seen).toEqual(["connecting", "connected", "connected+synced"]);

		mockWs.triggerClose(1006, "Abnormal closure");
		await waitFor(() => client.status === "connecting");
		await new Promise((r) => setTimeout(r, 10));
		mockWs.triggerOpen();
		await handshakeNamespaces(mockWs);
		triggerSchemaSync(mockWs);
		await waitFor(() => seen.at(-1) === "connected+synced" && seen.length > 3);

		client.disconnect();
		expect(seen).toEqual([
			"connecting",
			"connected",
			"connected+synced",
			"disconnected",
			"reconnecting",
			"connecting",
			"connected",
			"connected+synced",
			"disconnected",
		]);
		restoreWebSocket();
	});

	test("a non-retryable replay failure drops only that subscription", async () => {
		installMockWebSocket();
		const client = createClient(defaultOptions);
		const errors: Array<{ code: string; retryable: boolean }> = [];
		const alive: JsonValue[] = [];
		client.on("error", (err) => errors.push(err));

		const subscribes = () =>
			mockWs.sentMessages
				.map((message) => decodeSent(message) as { id: number; type: number })
				.filter((message) => message.type === WireMessageType.StoreSubscribe);

		const connected = client.connect();
		await new Promise((r) => setTimeout(r, 0));
		mockWs.triggerOpen();
		triggerNamespaceOk(mockWs);
		triggerSchemaSync(mockWs);
		await connected;

		const droppedErrors: unknown[] = [];
		const aliveErrors: unknown[] = [];
		const handleA = client.store.listen(["users", "u1"], () => {}, {
			onError: (error) => droppedErrors.push(error),
		});
		const handleB = client.store.listen(
			["users", "u2"],
			(value) => alive.push(value),
			{ onError: (error) => aliveErrors.push(error) },
		);
		await waitFor(() => subscribes().length === 2);
		const [initialA, initialB] = subscribes();
		mockWs.triggerMessage(
			encodeToBuffer({ type: "ok", id: initialA.id, subId: 7, value: [] }),
		);
		mockWs.triggerMessage(
			encodeToBuffer({ type: "ok", id: initialB.id, subId: 8, value: [] }),
		);
		await Promise.all([handleA.ready, handleB.ready]);
		client.disconnect();

		const reconnecting = client.connect();
		await new Promise((r) => setTimeout(r, 0));
		mockWs.triggerOpen();
		await handshakeNamespaces(mockWs);
		triggerSchemaSync(mockWs);

		await waitFor(() => subscribes().length === 4);
		const replay = subscribes().slice(2);
		mockWs.triggerMessage(
			encodeToBuffer({
				type: "error",
				id: replay[0].id,
				code: "PERMISSION_DENIED",
				message: "replay denied",
			}),
		);
		mockWs.triggerMessage(
			encodeToBuffer({ type: "ok", id: replay[1].id, subId: 9, value: [] }),
		);

		// The restore completes: only the denied registration is gone.
		await expect(reconnecting).resolves.toBeUndefined();
		await waitFor(() => errors.length === 1);
		expect(errors[0]).toMatchObject({
			code: "PERMISSION_DENIED",
			retryable: false,
		});
		// The dropped handle hears the same error once; the survivor is untouched.
		expect(handleA.disposed).toBe(true);
		expect(handleA.error).toMatchObject({ code: "PERMISSION_DENIED" });
		expect(droppedErrors).toEqual([handleA.error]);
		expect(droppedErrors[0]).toBe(errors[0]);
		expect(handleB.disposed).toBe(false);
		expect(handleB.error).toBeNull();
		expect(aliveErrors).toEqual([]);

		// The surviving subscription still receives deltas.
		mockWs.triggerMessage(
			encodeToBuffer({
				type: "StoreDelta",
				subId: 9,
				ops: [
					{
						op: "set",
						path: [0, "u2"],
						value: [packDocId("u2"), 1, "Ada", 0, 0],
					},
				],
			}),
		);
		await waitFor(() => alive.length > 0);
		expect(alive.at(-1)).toMatchObject({ name: "Ada" });

		// No retry of the denied replay.
		const sentAfterError = subscribes().length;
		await new Promise((r) => setTimeout(r, 350));
		expect(subscribes()).toHaveLength(sentAfterError);
		client.disconnect();
		restoreWebSocket();
	});

	test("a replay cancelled by disconnect keeps its registration", async () => {
		installMockWebSocket();
		const client = createClient(defaultOptions);
		const errors: unknown[] = [];
		client.on("error", (err) => errors.push(err));

		const subscribes = () =>
			mockWs.sentMessages
				.map((message) => decodeSent(message) as { id: number; type: number })
				.filter((message) => message.type === WireMessageType.StoreSubscribe);

		const connected = client.connect();
		await new Promise((r) => setTimeout(r, 0));
		mockWs.triggerOpen();
		triggerNamespaceOk(mockWs);
		triggerSchemaSync(mockWs);
		await connected;

		const pending = client.store.listen(["users", "u1"], () => {});
		await waitFor(() => subscribes().length === 1);
		mockWs.triggerMessage(
			encodeToBuffer({
				type: "ok",
				id: subscribes()[0].id,
				subId: 7,
				value: [],
			}),
		);
		await pending.ready;

		// The second connection starts a replay; cancel it before it is answered.
		client.disconnect();
		const reconnecting = client.connect();
		reconnecting.catch(() => {});
		await new Promise((r) => setTimeout(r, 0));
		mockWs.triggerOpen();
		await handshakeNamespaces(mockWs);
		triggerSchemaSync(mockWs);
		await waitFor(() => subscribes().length === 2);

		client.disconnect();
		await expect(reconnecting).rejects.toMatchObject({
			code: "CLIENT_DISCONNECT",
		});
		await new Promise((r) => setTimeout(r, 20));
		// Cancellation is not a server rejection: no error, subscription kept.
		expect(errors).toHaveLength(0);

		const again = client.connect();
		await new Promise((r) => setTimeout(r, 0));
		mockWs.triggerOpen();
		await handshakeNamespaces(mockWs);
		triggerSchemaSync(mockWs);
		await waitFor(() => subscribes().length === 3);
		const replay = subscribes()[2];
		mockWs.triggerMessage(
			encodeToBuffer({ type: "ok", id: replay.id, subId: 9, value: [] }),
		);
		await again;

		client.disconnect();
		restoreWebSocket();
	});

	test("connect() rejects when a terminal disconnect precedes synced", async () => {
		installMockWebSocket();
		const client = createClient(defaultOptions);
		const p = client.connect();
		await new Promise((r) => setTimeout(r, 0));
		mockWs.triggerOpen();
		triggerNamespaceOk(mockWs);

		// Tear the connection down before SchemaSync: recovery cannot complete.
		client.disconnect();
		await expect(p).rejects.toMatchObject({ code: "CLIENT_DISCONNECT" });
		restoreWebSocket();
	});

	test("a disconnect during the ticket request opens no socket", async () => {
		let release: (() => void) | undefined;
		const ticketHeld = new Promise<void>((resolve) => {
			release = resolve;
		});
		(globalThis as Record<string, unknown>).fetch = async () => {
			await ticketHeld;
			return Response.json({ ticket: "zyc_tk_held", expiresAt: 0 });
		};
		let sockets = 0;
		(globalThis as unknown as { WebSocket: unknown }).WebSocket = class {
			static OPEN = 1;
			constructor() {
				sockets++;
			}
			close() {}
		};
		const client = createClient(defaultOptions);
		const p = client.connect();
		client.disconnect();
		await expect(p).rejects.toMatchObject({ code: "CLIENT_DISCONNECT" });
		release?.();
		await new Promise((r) => setTimeout(r, 10));
		expect(sockets).toBe(0);
		restoreWebSocket();
	});

	test("a stale ticket failure does not disturb the next attempt", async () => {
		// The first ticket request outlives its attempt and fails late.
		let failFirst: (() => void) | undefined;
		let calls = 0;
		(globalThis as Record<string, unknown>).fetch = async () => {
			calls++;
			if (calls === 1) {
				await new Promise<void>((resolve) => {
					failFirst = resolve;
				});
				throw new TypeError("network down");
			}
			return Response.json({ ticket: "zyc_tk_second", expiresAt: 0 });
		};
		installMockWebSocket();
		const client = createClient({ ...defaultOptions, reconnect: true });
		await expect(client.connect({ timeoutMs: 20 })).rejects.toMatchObject({
			code: "TIMEOUT",
		});

		const statuses: string[] = [];
		const errors: unknown[] = [];
		client.on("statusChange", (status) => statuses.push(status));
		client.on("error", (error) => errors.push(error));
		const retry = client.connect();
		await new Promise((r) => setTimeout(r, 0));
		failFirst?.();
		await new Promise((r) => setTimeout(r, 0));
		mockWs.triggerOpen();
		triggerNamespaceOk(mockWs);
		triggerSchemaSync(mockWs);
		await retry;
		expect(statuses).toEqual(["connecting", "connected"]);
		expect(errors).toEqual([]);
		client.disconnect();
		restoreWebSocket();
	});

	test("a terminal ticket failure on a retry rejects the initial connect", async () => {
		// The first attempt keeps the caller pending; the retry ends recovery.
		let calls = 0;
		(globalThis as Record<string, unknown>).fetch = async () => {
			calls++;
			if (calls === 1) throw new TypeError("network down");
			return Response.json(
				{ code: "AUTH_FAILED", message: "bad credentials" },
				{ status: 401 },
			);
		};
		const client = createClient({
			...defaultOptions,
			reconnect: true,
			reconnectDelay: 1,
		});
		await expect(client.connect()).rejects.toMatchObject({
			code: "AUTH_FAILED",
		});
		expect(calls).toBe(2);
		client.disconnect();
	});

	test("a terminal handshake failure on a retry rejects the initial connect", async () => {
		let calls = 0;
		(globalThis as Record<string, unknown>).fetch = async () => {
			calls++;
			if (calls === 1) throw new TypeError("network down");
			return Response.json({ ticket: "zyc_tk_retry", expiresAt: 0 });
		};
		installMockWebSocket();
		try {
			const client = createClient({
				...defaultOptions,
				reconnect: true,
				reconnectDelay: 1,
			});
			const p = client.connect();
			await waitFor(() => calls === 2);
			mockWs.triggerOpen();
			await waitFor(() => mockWs.sentMessages.length > 0);
			const handshake = decodeSent(
				mockWs.sentMessages.at(-1) as Uint8Array,
			) as {
				id: number;
			};
			mockWs.triggerMessage(
				encodeToBuffer({
					type: "error",
					id: handshake.id,
					code: "PERMISSION_DENIED",
					message: "namespace denied",
				}),
			);
			await expect(p).rejects.toMatchObject({ code: "PERMISSION_DENIED" });
			client.disconnect();
		} finally {
			restoreWebSocket();
		}
	});

	test("a second connect() while connecting shares the attempt", async () => {
		const sockets: MockWebSocket[] = [];
		function wsFactory(url: string) {
			const ws = new MockWebSocket(url);
			sockets.push(ws);
			return ws;
		}
		(globalThis as unknown as { WebSocket: unknown }).WebSocket = Object.assign(
			wsFactory,
			{ OPEN: MockWebSocket.OPEN },
		);
		try {
			const client = createClient(defaultOptions);
			const first = client.connect();
			const second = client.connect();
			expect(second).toBe(first);

			await waitFor(() => sockets.length === 1);
			const ws = sockets[0] as MockWebSocket;
			ws.triggerOpen();
			await handshakeNamespaces(ws);
			triggerSchemaSync(ws);
			await Promise.all([first, second]);
			expect(sockets).toHaveLength(1);
			client.disconnect();
		} finally {
			restoreWebSocket();
		}
	});

	test("connect() while synced resolves immediately", async () => {
		installMockWebSocket();
		try {
			const client = createClient(defaultOptions);
			const p = client.connect();
			await new Promise((r) => setTimeout(r, 0));
			mockWs.triggerOpen();
			await handshakeNamespaces(mockWs);
			triggerSchemaSync(mockWs);
			await p;

			const sent = mockWs.sentMessages.length;
			await expect(client.connect()).resolves.toBeUndefined();
			expect(mockWs.sentMessages).toHaveLength(sent);
			client.disconnect();
		} finally {
			restoreWebSocket();
		}
	});

	test("connect() while reconnecting waits for the recovery", async () => {
		const sockets: MockWebSocket[] = [];
		function wsFactory(url: string) {
			const ws = new MockWebSocket(url);
			sockets.push(ws);
			return ws;
		}
		(globalThis as unknown as { WebSocket: unknown }).WebSocket = Object.assign(
			wsFactory,
			{ OPEN: MockWebSocket.OPEN },
		);
		try {
			const client = createClient({
				...defaultOptions,
				reconnect: true,
				reconnectDelay: 5,
			});
			const initial = client.connect();
			await waitFor(() => sockets.length === 1);
			const firstSocket = sockets[0] as MockWebSocket;
			firstSocket.triggerOpen();
			await handshakeNamespaces(firstSocket);
			triggerSchemaSync(firstSocket);
			await initial;

			firstSocket.triggerClose(1006, "dropped");
			expect(client.status).toBe("reconnecting");
			const duringRecovery = client.connect();
			expect(sockets).toHaveLength(1);

			await waitFor(() => sockets.length === 2);
			const secondSocket = sockets[1] as MockWebSocket;
			secondSocket.triggerOpen();
			await handshakeNamespaces(secondSocket);
			triggerSchemaSync(secondSocket);
			await duringRecovery;
			expect(sockets).toHaveLength(2);
			client.disconnect();
		} finally {
			restoreWebSocket();
		}
	});

	test("a reconnect is not synced until its restore completes", async () => {
		const sockets: MockWebSocket[] = [];
		function wsFactory() {
			const ws = new MockWebSocket("");
			sockets.push(ws);
			return ws;
		}
		(globalThis as unknown as { WebSocket: unknown }).WebSocket = Object.assign(
			wsFactory,
			{ OPEN: MockWebSocket.OPEN },
		);
		try {
			const client = createClient({
				...defaultOptions,
				reconnect: true,
				reconnectDelay: 5,
			});
			const initial = client.connect();
			await waitFor(() => sockets.length === 1);
			const firstSocket = sockets[0] as MockWebSocket;
			firstSocket.triggerOpen();
			await handshakeNamespaces(firstSocket);
			triggerSchemaSync(firstSocket);
			await initial;

			const readiness: boolean[] = [];
			let fromStatus: Promise<void> | null = null;
			client.on("statusChange", (status) => {
				if (status !== "connected") return;
				readiness.push(client.synced);
				fromStatus ??= client.connect();
			});

			firstSocket.triggerClose(1006, "dropped");
			await waitFor(() => sockets.length === 2);
			const secondSocket = sockets[1] as MockWebSocket;
			secondSocket.triggerOpen();
			await handshakeNamespaces(secondSocket);

			expect(readiness).toEqual([false]);
			expect(client.synced).toBe(false);
			const outcome = await Promise.race([
				fromStatus.then(
					() => "settled",
					() => "settled",
				),
				new Promise<string>((resolve) =>
					setTimeout(() => resolve("pending"), 20),
				),
			]);
			expect(outcome).toBe("pending");

			triggerSchemaSync(secondSocket);
			await expect(fromStatus).resolves.toBeUndefined();
			expect(client.synced).toBe(true);
			client.disconnect();
		} finally {
			restoreWebSocket();
		}
	});

	test("a new connected session clears the previous restore retry timer", async () => {
		const sockets: MockWebSocket[] = [];
		function wsFactory() {
			const ws = new MockWebSocket("");
			sockets.push(ws);
			return ws;
		}
		(globalThis as unknown as { WebSocket: unknown }).WebSocket = Object.assign(
			wsFactory,
			{ OPEN: MockWebSocket.OPEN },
		);
		const client = createClient({
			...defaultOptions,
			reconnect: true,
			reconnectDelay: 5,
		});
		const internals = client as unknown as {
			restoreTimer: ReturnType<typeof setTimeout> | null;
			restoreAttempt: number;
		};
		try {
			const initial = client.connect();
			await waitFor(() => sockets.length === 1);
			const firstSocket = sockets[0] as MockWebSocket;
			firstSocket.triggerOpen();
			await handshakeNamespaces(firstSocket);
			triggerSchemaSync(firstSocket);
			await initial;

			internals.restoreTimer = setTimeout(() => {}, 60_000);
			internals.restoreAttempt = 3;

			firstSocket.triggerClose(1006, "dropped");
			await waitFor(() => sockets.length === 2);
			const secondSocket = sockets[1] as MockWebSocket;
			secondSocket.triggerOpen();
			await handshakeNamespaces(secondSocket);
			expect(internals.restoreTimer).toBeNull();
			expect(internals.restoreAttempt).toBe(0);

			triggerSchemaSync(secondSocket);
			await waitFor(() => client.synced);
			client.disconnect();
		} finally {
			if (internals.restoreTimer !== null) {
				clearTimeout(internals.restoreTimer);
				internals.restoreTimer = null;
			}
			restoreWebSocket();
		}
	});

	test("disconnect() from a retryable disconnected callback stops reconnecting", async () => {
		const sockets: MockWebSocket[] = [];
		function wsFactory() {
			const ws = new MockWebSocket("");
			sockets.push(ws);
			return ws;
		}
		(globalThis as unknown as { WebSocket: unknown }).WebSocket = Object.assign(
			wsFactory,
			{ OPEN: MockWebSocket.OPEN },
		);
		try {
			const client = createClient({
				...defaultOptions,
				reconnect: true,
				reconnectDelay: 5,
			});
			const initial = client.connect();
			await waitFor(() => sockets.length === 1);
			const firstSocket = sockets[0] as MockWebSocket;
			firstSocket.triggerOpen();
			await handshakeNamespaces(firstSocket);
			triggerSchemaSync(firstSocket);
			await initial;

			client.on("disconnected", (detail) => {
				if (detail.retryable) client.disconnect();
			});
			firstSocket.triggerClose(1006, "dropped");
			await new Promise((r) => setTimeout(r, 40));
			expect(sockets).toHaveLength(1);
			expect(client.status).toBe("disconnected");
		} finally {
			restoreWebSocket();
		}
	});

	test("disconnect() from a reconnecting callback stops the armed retry", async () => {
		const sockets: MockWebSocket[] = [];
		function wsFactory() {
			const ws = new MockWebSocket("");
			sockets.push(ws);
			return ws;
		}
		(globalThis as unknown as { WebSocket: unknown }).WebSocket = Object.assign(
			wsFactory,
			{ OPEN: MockWebSocket.OPEN },
		);
		try {
			const client = createClient({
				...defaultOptions,
				reconnect: true,
				reconnectDelay: 5,
			});
			const initial = client.connect();
			await waitFor(() => sockets.length === 1);
			const firstSocket = sockets[0] as MockWebSocket;
			firstSocket.triggerOpen();
			await handshakeNamespaces(firstSocket);
			triggerSchemaSync(firstSocket);
			await initial;

			client.on("reconnecting", () => client.disconnect());
			firstSocket.triggerClose(1006, "dropped");
			await new Promise((r) => setTimeout(r, 40));
			expect(sockets).toHaveLength(1);
			expect(client.status).toBe("disconnected");
		} finally {
			restoreWebSocket();
		}
	});

	test("a throwing statusChange handler does not break the connection", async () => {
		installMockWebSocket();
		const originalError = console.error;
		console.error = () => {};
		try {
			const client = createClient(defaultOptions);
			client.on("statusChange", () => {
				throw new Error("status boom");
			});
			const p = client.connect();
			await new Promise((r) => setTimeout(r, 0));
			mockWs.triggerOpen();
			await handshakeNamespaces(mockWs);
			triggerSchemaSync(mockWs);
			await expect(p).resolves.toBeUndefined();
			expect(client.status).toBe("connected");
			client.disconnect();
		} finally {
			console.error = originalError;
			restoreWebSocket();
		}
	});

	test("disconnecting from a connected status callback prevents the connected event", async () => {
		installMockWebSocket();
		try {
			const client = createClient(defaultOptions);
			const events: string[] = [];
			client.on("connected", () => events.push("connected"));
			client.on("statusChange", (status) => {
				if (status === "connected") client.disconnect();
			});
			const p = client.connect();
			p.catch(() => {});
			await new Promise((r) => setTimeout(r, 0));
			mockWs.triggerOpen();
			await handshakeNamespaces(mockWs);
			await new Promise((r) => setTimeout(r, 0));
			expect(events).toHaveLength(0);
			expect(client.status).toBe("disconnected");
			await expect(p).rejects.toMatchObject({ code: "CLIENT_DISCONNECT" });
		} finally {
			restoreWebSocket();
		}
	});

	test("restarting from a connecting status callback starts one attempt", async () => {
		const sockets: MockWebSocket[] = [];
		function wsFactory() {
			const ws = new MockWebSocket("");
			sockets.push(ws);
			return ws;
		}
		(globalThis as unknown as { WebSocket: unknown }).WebSocket = Object.assign(
			wsFactory,
			{ OPEN: MockWebSocket.OPEN },
		);
		let tickets = 0;
		installMockFetchTicket({
			onRequest: () => {
				tickets++;
			},
		});
		const client = createClient(defaultOptions);
		let replacement: Promise<void> | null = null;
		let restarted = false;
		client.on("statusChange", (status) => {
			if (status !== "connecting" || restarted) return;
			restarted = true;
			client.disconnect();
			replacement = client.connect();
			replacement.catch(() => {});
		});

		try {
			const initial = client.connect();
			initial.catch(() => {});
			await waitFor(() => sockets.length >= 1);
			expect(sockets).toHaveLength(1);
			expect(tickets).toBe(1);

			const socket = sockets[0] as MockWebSocket;
			socket.triggerOpen();
			await handshakeNamespaces(socket);
			triggerSchemaSync(socket);
			if (replacement === null) throw new Error("restart did not start");
			await replacement;
			expect(client.status).toBe("connected");
		} finally {
			client.disconnect();
			restoreWebSocket();
		}
	});

	test("a throwing synced handler does not prevent connect", async () => {
		installMockWebSocket();
		const originalError = console.error;
		console.error = () => {};
		try {
			const client = createClient(defaultOptions);
			client.on("synced", () => {
				throw new Error("synced boom");
			});
			const p = client.connect();
			await new Promise((r) => setTimeout(r, 0));
			mockWs.triggerOpen();
			await handshakeNamespaces(mockWs);
			triggerSchemaSync(mockWs);
			await expect(p).resolves.toBeUndefined();
			expect(client.status).toBe("connected");
			expect(client.synced).toBe(true);
			client.disconnect();
		} finally {
			console.error = originalError;
			restoreWebSocket();
		}
	});

	test("a throwing error handler does not prevent terminal connect failure", async () => {
		(globalThis as Record<string, unknown>).fetch = async () =>
			Response.json(
				{ code: "AUTH_FAILED", message: "bad credentials" },
				{ status: 401 },
			);
		const originalError = console.error;
		console.error = () => {};
		try {
			const client = createClient(defaultOptions);
			const disconnected: string[] = [];
			client.on("error", () => {
				throw new Error("error boom");
			});
			client.on("disconnected", (detail) => disconnected.push(detail.code));
			await expect(client.connect()).rejects.toMatchObject({
				code: "AUTH_FAILED",
			});
			expect(disconnected).toContain("AUTH_FAILED");
			expect(client.status).toBe("disconnected");
			client.disconnect();
		} finally {
			console.error = originalError;
		}
	});

	test("restarting from a reconnecting callback does not arm the old retry", async () => {
		const sockets: MockWebSocket[] = [];
		function wsFactory() {
			const ws = new MockWebSocket("");
			sockets.push(ws);
			return ws;
		}
		(globalThis as unknown as { WebSocket: unknown }).WebSocket = Object.assign(
			wsFactory,
			{ OPEN: MockWebSocket.OPEN },
		);
		try {
			const client = createClient({
				...defaultOptions,
				reconnect: true,
				reconnectDelay: 5,
			});
			const initial = client.connect();
			await waitFor(() => sockets.length === 1);
			const firstSocket = sockets[0] as MockWebSocket;
			firstSocket.triggerOpen();
			await handshakeNamespaces(firstSocket);
			triggerSchemaSync(firstSocket);
			await initial;

			let manual: Promise<void> | null = null;
			client.on("reconnecting", () => {
				if (manual) return;
				client.disconnect();
				manual = client.connect();
				manual.catch(() => {});
			});
			firstSocket.triggerClose(1006, "dropped");
			await waitFor(() => sockets.length === 2);
			await new Promise((r) => setTimeout(r, 30));
			expect(sockets).toHaveLength(2);
			const secondSocket = sockets[1] as MockWebSocket;
			secondSocket.triggerOpen();
			await handshakeNamespaces(secondSocket);
			triggerSchemaSync(secondSocket);
			await expect(manual).resolves.toBeUndefined();
			expect(client.status).toBe("connected");
			client.disconnect();
		} finally {
			restoreWebSocket();
		}
	});

	test("restarting from an error callback does not arm the failed attempt's retry", async () => {
		let tickets = 0;
		(globalThis as Record<string, unknown>).fetch = async () => {
			tickets++;
			if (tickets === 1) throw new TypeError("network down");
			return Response.json({ ticket: "zyc_tk_manual", expiresAt: 0 });
		};
		const ws = new MockWebSocket("");
		let sockets = 0;
		function wsFactory() {
			sockets++;
			return ws;
		}
		(globalThis as unknown as { WebSocket: unknown }).WebSocket = Object.assign(
			wsFactory,
			{ OPEN: MockWebSocket.OPEN },
		);
		try {
			const client = createClient({
				...defaultOptions,
				reconnect: true,
				reconnectDelay: 5,
			});
			let manual: Promise<void> | null = null;
			client.on("error", () => {
				if (manual) return;
				client.disconnect();
				manual = client.connect();
				manual.catch(() => {});
			});
			const first = client.connect();
			first.catch(() => {});
			await waitFor(() => manual !== null && sockets === 1);
			ws.triggerOpen();
			await handshakeNamespaces(ws);
			triggerSchemaSync(ws);
			await expect(manual).resolves.toBeUndefined();
			await new Promise((r) => setTimeout(r, 30));
			expect(tickets).toBe(2);
			expect(sockets).toBe(1);
			expect(client.status).toBe("connected");
			client.disconnect();
		} finally {
			restoreWebSocket();
		}
	});

	test("a WebSocket constructor failure rejects connect and resets status", async () => {
		(globalThis as unknown as { WebSocket: unknown }).WebSocket = class {
			static OPEN = 1;
			constructor() {
				throw new TypeError("mixed content blocked");
			}
		};
		try {
			const client = createClient(defaultOptions);
			await expect(client.connect()).rejects.toThrow("mixed content blocked");
			expect(client.status).toBe("disconnected");
		} finally {
			restoreWebSocket();
		}
	});

	test("a retryable WebSocket constructor failure retries", async () => {
		const ws = new MockWebSocket("");
		let attempts = 0;
		function wsFactory() {
			attempts++;
			if (attempts === 1) throw new TypeError("temporary failure");
			return ws;
		}
		(globalThis as unknown as { WebSocket: unknown }).WebSocket = Object.assign(
			wsFactory,
			{ OPEN: MockWebSocket.OPEN },
		);
		try {
			const client = createClient({
				...defaultOptions,
				reconnect: true,
				reconnectDelay: 1,
			});
			const p = client.connect();
			await waitFor(() => attempts === 2);
			ws.triggerOpen();
			await handshakeNamespaces(ws);
			triggerSchemaSync(ws);
			await expect(p).resolves.toBeUndefined();
			expect(attempts).toBe(2);
			client.disconnect();
		} finally {
			restoreWebSocket();
		}
	});

	test("a non-retryable constructor failure on a retry rejects the initial connect", async () => {
		let tickets = 0;
		(globalThis as Record<string, unknown>).fetch = async () => {
			tickets++;
			if (tickets === 1) throw new TypeError("network down");
			return Response.json({ ticket: "zyc_tk_retry", expiresAt: 0 });
		};
		function wsFactory() {
			throw new ZyncBaseError("websocket blocked", {
				code: ErrorCodes.AUTH_FAILED,
				category: "network",
				retryable: false,
			});
		}
		(globalThis as unknown as { WebSocket: unknown }).WebSocket = Object.assign(
			wsFactory,
			{ OPEN: MockWebSocket.OPEN },
		);
		try {
			const client = createClient({
				...defaultOptions,
				reconnect: true,
				reconnectDelay: 1,
			});
			await expect(client.connect()).rejects.toMatchObject({
				code: "AUTH_FAILED",
			});
			expect(tickets).toBe(2);
			client.disconnect();
		} finally {
			restoreWebSocket();
		}
	});

	test("connect() from a terminal disconnected callback starts a new connection", async () => {
		let tickets = 0;
		(globalThis as Record<string, unknown>).fetch = async (input) => {
			if (!String(input).endsWith("/auth/ticket")) {
				return new Response("unexpected", { status: 500 });
			}
			tickets++;
			if (tickets === 1) {
				return Response.json(
					{ code: "AUTH_FAILED", message: "bad credentials" },
					{ status: 401 },
				);
			}
			return Response.json({ ticket: "zyc_tk_second", expiresAt: 0 });
		};
		const ws = new MockWebSocket("");
		let sockets = 0;
		function wsFactory() {
			sockets++;
			return ws;
		}
		(globalThis as unknown as { WebSocket: unknown }).WebSocket = Object.assign(
			wsFactory,
			{ OPEN: MockWebSocket.OPEN },
		);
		try {
			const client = createClient(defaultOptions);
			let retry: Promise<void> | null = null;
			client.on("disconnected", () => {
				if (retry) return;
				retry = client.connect();
				retry.catch(() => {});
			});
			await expect(client.connect()).rejects.toMatchObject({
				code: "AUTH_FAILED",
			});
			await waitFor(() => retry !== null && sockets === 1);
			ws.triggerOpen();
			await handshakeNamespaces(ws);
			triggerSchemaSync(ws);
			await expect(retry).resolves.toBeUndefined();
			expect(tickets).toBe(2);
			client.disconnect();
		} finally {
			restoreWebSocket();
		}
	});

	test("connect() from a retryable disconnected callback joins the recovery", async () => {
		const sockets: MockWebSocket[] = [];
		function wsFactory() {
			const ws = new MockWebSocket("");
			sockets.push(ws);
			return ws;
		}
		(globalThis as unknown as { WebSocket: unknown }).WebSocket = Object.assign(
			wsFactory,
			{ OPEN: MockWebSocket.OPEN },
		);
		try {
			const client = createClient({
				...defaultOptions,
				reconnect: true,
				reconnectDelay: 5,
			});
			const initial = client.connect();
			await waitFor(() => sockets.length === 1);
			const firstSocket = sockets[0] as MockWebSocket;
			firstSocket.triggerOpen();
			await handshakeNamespaces(firstSocket);
			triggerSchemaSync(firstSocket);
			await initial;

			let fromHandler: Promise<void> | null = null;
			client.on("disconnected", (detail) => {
				if (!detail.retryable || fromHandler) return;
				fromHandler = client.connect();
				fromHandler.catch(() => {});
			});
			firstSocket.triggerClose(1006, "dropped");
			await waitFor(() => sockets.length === 2);
			// The automatic retry owns the second socket; no competing attempt.
			await new Promise((r) => setTimeout(r, 30));
			expect(sockets).toHaveLength(2);
			const secondSocket = sockets[1] as MockWebSocket;
			secondSocket.triggerOpen();
			await handshakeNamespaces(secondSocket);
			triggerSchemaSync(secondSocket);
			await expect(fromHandler).resolves.toBeUndefined();
			client.disconnect();
		} finally {
			restoreWebSocket();
		}
	});

	test("connect({ timeoutMs }) rejects and disconnects when the server never syncs", async () => {
		installMockWebSocket();
		const client = createClient({ ...defaultOptions, reconnect: true });
		const p = client.connect({ timeoutMs: 20 });
		await expect(p).rejects.toMatchObject({ code: "TIMEOUT" });
		expect(client.status).toBe("disconnected");
		expect(mockWs.readyState).toBe(MockWebSocket.CLOSED);
		restoreWebSocket();
	});

	test("connect({ signal }) rejects with the abort reason and disconnects", async () => {
		installMockWebSocket();
		const client = createClient(defaultOptions);
		const controller = new AbortController();
		const p = client.connect({ signal: controller.signal });
		await new Promise((r) => setTimeout(r, 0));
		mockWs.triggerOpen();
		const reason = new Error("user left");
		controller.abort(reason);
		await expect(p).rejects.toBe(reason);
		expect(client.status).toBe("disconnected");

		// An already-aborted signal never starts connecting.
		const aborted = createClient(defaultOptions);
		await expect(
			aborted.connect({ signal: AbortSignal.abort(reason) }),
		).rejects.toBe(reason);
		expect(aborted.status).toBe("disconnected");
		restoreWebSocket();
	});

	test("connect({ signal }) rechecks an abort that lands during setup", async () => {
		const reason = new Error("aborted during setup");
		const controller = new AbortController();
		let sockets = 0;
		(globalThis as Record<string, unknown>).fetch = async () => {
			controller.abort(reason);
			return Response.json({ ticket: "zyc_tk_aborted", expiresAt: 0 });
		};
		(globalThis as unknown as { WebSocket: unknown }).WebSocket = class {
			static OPEN = 1;
			constructor() {
				sockets++;
			}
			close() {}
		};
		try {
			const client = createClient(defaultOptions);
			await expect(client.connect({ signal: controller.signal })).rejects.toBe(
				reason,
			);
			expect(client.status).toBe("disconnected");
			expect(sockets).toBe(0);
		} finally {
			restoreWebSocket();
		}
	});

	test("an already-aborted signal does not disturb an existing connection", async () => {
		installMockWebSocket();
		try {
			const client = createClient(defaultOptions);
			const p = client.connect();
			await new Promise((r) => setTimeout(r, 0));
			mockWs.triggerOpen();
			triggerNamespaceOk(mockWs);
			triggerSchemaSync(mockWs);
			await p;

			const reason = new Error("stale abort");
			await expect(
				client.connect({ signal: AbortSignal.abort(reason) }),
			).rejects.toBe(reason);
			expect(client.status).toBe("connected");
			expect(client.synced).toBe(true);
			client.disconnect();
		} finally {
			restoreWebSocket();
		}
	});

	test("connect options do not outlive a successful connect", async () => {
		installMockWebSocket();
		const client = createClient(defaultOptions);
		const controller = new AbortController();
		const p = client.connect({ timeoutMs: 50, signal: controller.signal });
		await new Promise((r) => setTimeout(r, 0));
		mockWs.triggerOpen();
		triggerNamespaceOk(mockWs);
		triggerSchemaSync(mockWs);
		await p;
		controller.abort();
		await new Promise((r) => setTimeout(r, 80));
		expect(client.status).toBe("connected");
		client.disconnect();
		restoreWebSocket();
	});

	test("a relative url resolves against the page location", async () => {
		const location = { href: "https://app.example.test/rooms/42" };
		(globalThis as Record<string, unknown>).location = location;
		const tickets: string[] = [];
		installMockFetchTicket({
			onRequest: () => {},
		});
		const fetchWithTicket = globalThis.fetch;
		(globalThis as Record<string, unknown>).fetch = (
			input: RequestInfo | URL,
			init?: RequestInit,
		) => {
			tickets.push(String(input));
			return fetchWithTicket(input, init);
		};
		installMockWebSocket();
		try {
			const client = createClient({ ...defaultOptions, url: "/ws" });
			const p = client.connect();
			await new Promise((r) => setTimeout(r, 0));
			expect(tickets).toEqual(["https://app.example.test/auth/ticket"]);
			expect(mockWs.url).toStartWith("wss://app.example.test/ws?ticket=");
			mockWs.triggerOpen();
			triggerNamespaceOk(mockWs);
			triggerSchemaSync(mockWs);
			await p;
			client.disconnect();
		} finally {
			delete (globalThis as Record<string, unknown>).location;
			restoreWebSocket();
		}
	});

	test("a relative url outside a browser fails at connect, not at import", async () => {
		// Server-side rendering may create the client without ever connecting.
		const client = createClient({ ...defaultOptions, url: "/ws" });
		await expect(client.connect()).rejects.toThrow("absolute");
		expect(client.status).toBe("disconnected");
	});

	test("a registration issued before the session is ready queues until synced", async () => {
		installMockWebSocket();
		const client = createClient(defaultOptions);
		const subscribes = () =>
			mockWs.sentMessages.filter((message) => {
				const msg = decodeSent(message) as { type: number };
				return msg.type === WireMessageType.StoreSubscribe;
			});

		const p = client.connect();
		await new Promise((r) => setTimeout(r, 0));
		mockWs.triggerOpen();
		await handshakeNamespaces(mockWs);

		// Schema not yet delivered: the registration must not dispatch.
		const pending = client.store.listen(["users", "u1"], () => {});
		await new Promise((r) => setTimeout(r, 10));
		expect(subscribes()).toHaveLength(0);

		triggerSchemaSync(mockWs);
		await waitFor(() => subscribes().length === 1);
		const sub = decodeSent(subscribes()[0]) as { id: number };
		mockWs.triggerMessage(
			encodeToBuffer({ type: "ok", id: sub.id, subId: 7, value: [] }),
		);

		await p;
		await pending.ready;
		pending.unlisten();
		client.disconnect();
		restoreWebSocket();
	});

	test("subscription replay re-delivers document listen snapshots", async () => {
		const userId = "019c1e50-7d11-7000-8000-000000000001";
		installMockWebSocket();
		const client = createClient(defaultOptions);
		const values: JsonValue[] = [];
		const connected = client.connect();
		await new Promise((r) => setTimeout(r, 0));
		mockWs.triggerOpen();
		triggerNamespaceOk(mockWs);
		triggerSchemaSync(mockWs);
		await connected;

		const handle = client.store.listen(["users", userId], (value) =>
			values.push(value),
		);
		await new Promise((r) => setTimeout(r, 0));
		const initial = decodeSent(mockWs.sentMessages.at(-1) as Uint8Array) as {
			id: number;
		};
		mockWs.triggerMessage(
			encodeToBuffer({ type: "ok", id: initial.id, subId: 7, value: [] }),
		);
		await handle.ready;
		expect(values).toEqual([null]);

		// A namespace switch re-runs the replay path without dropping the socket.
		const switching = client.setStoreNamespace("other");
		await new Promise((r) => setTimeout(r, 0));
		const namespace = decodeSent(mockWs.sentMessages.at(-1) as Uint8Array) as {
			id: number;
		};
		mockWs.triggerMessage(
			encodeToBuffer({
				type: "ok",
				id: namespace.id,
				userId: packDocId(TEST_USER_ID),
			}),
		);
		await new Promise((r) => setTimeout(r, 0));

		const replay = decodeSent(mockWs.sentMessages.at(-1) as Uint8Array) as {
			id: number;
			conditions?: unknown;
		};
		const condition = (replay.conditions as [number, number, Uint8Array][])[0];
		expect(condition[0]).toBe(0);
		expect(condition[1]).toBe(0);
		expect(unpackDocId(condition[2])).toBe(userId);
		mockWs.triggerMessage(
			encodeToBuffer({
				type: "ok",
				id: replay.id,
				subId: 11,
				value: [[packDocId(userId), 1, "Ada", 0, 0]],
			}),
		);
		await switching;

		// The remapped document listen receives its snapshot again.
		expect(values).toEqual([
			null,
			{
				id: userId,
				namespace_id: 1,
				name: "Ada",
				created_at: 0,
				updated_at: 0,
			},
		]);
		handle.unlisten();
		await new Promise((r) => setTimeout(r, 350));
		const unsubscribe = decodeSent(
			mockWs.sentMessages.at(-1) as Uint8Array,
		) as {
			id: number;
		};
		mockWs.triggerMessage(encodeToBuffer({ type: "ok", id: unsubscribe.id }));
		client.disconnect();
		restoreWebSocket();
	});

	test("a listener reconnect drops the rest of the old frame", async () => {
		const userId = "019c1e50-7d11-7000-8000-000000000001";
		installMockWebSocket();
		const client = createClient(defaultOptions);
		const values: JsonValue[] = [];
		let reconnecting: Promise<void> | null = null;

		const subscribes = () =>
			mockWs.sentMessages
				.map((message) => decodeSent(message) as { id: number; type: number })
				.filter((message) => message.type === WireMessageType.StoreSubscribe);

		const connected = client.connect();
		await new Promise((r) => setTimeout(r, 0));
		mockWs.triggerOpen();
		triggerNamespaceOk(mockWs);
		triggerSchemaSync(mockWs);
		await connected;

		const handle = client.store.listen(["users", userId], (value) => {
			values.push(value);
			const record = value as { name?: JsonValue } | null;
			if (record?.name === "A1") {
				client.disconnect();
				reconnecting = client.connect();
				reconnecting.catch(() => {});
			}
		});
		await waitFor(() => subscribes().length === 1);
		const initial = subscribes()[0] as { id: number };
		mockWs.triggerMessage(
			encodeToBuffer({ type: "ok", id: initial.id, subId: 1, value: [] }),
		);
		await handle.ready;
		expect(values).toEqual([null]);

		const delta = (name: string) =>
			encodeToBuffer({
				type: "StoreDelta",
				subId: 1,
				ops: [
					{
						op: "set",
						path: [0, userId],
						value: [packDocId(userId), 1, name, 0, 0],
					},
				],
			});
		const first = delta("A1");
		const second = delta("A2");
		const frame = new Uint8Array(first.byteLength + second.byteLength);
		frame.set(new Uint8Array(first), 0);
		frame.set(new Uint8Array(second), first.byteLength);
		mockWs.triggerMessage(frame.buffer as ArrayBuffer);
		await new Promise((r) => setTimeout(r, 0));

		if (reconnecting === null) throw new Error("reconnect did not start");
		mockWs.triggerOpen();
		await handshakeNamespaces(mockWs);
		triggerSchemaSync(mockWs);
		await waitFor(() => subscribes().length === 2);
		const replay = subscribes()[1] as { id: number };
		mockWs.triggerMessage(
			encodeToBuffer({ type: "ok", id: replay.id, subId: 1, value: [] }),
		);
		await reconnecting;

		// The fresh snapshot says the document is gone; A2 must not resurrect it.
		expect(values.at(-1)).toBeNull();
		expect(
			values.some(
				(value) => (value as { name?: JsonValue } | null)?.name === "A2",
			),
		).toBe(false);
		handle.unlisten();
		client.disconnect();
		restoreWebSocket();
	});

	test("a reconnect without store subscriptions re-enables delta delivery", async () => {
		const userId = "019c1e50-7d11-7000-8000-000000000001";
		installMockWebSocket();
		const client = createClient(defaultOptions);
		const values: JsonValue[] = [];

		const connected = client.connect();
		await new Promise((r) => setTimeout(r, 0));
		mockWs.triggerOpen();
		triggerNamespaceOk(mockWs);
		triggerSchemaSync(mockWs);
		await connected;
		client.disconnect();

		// No store subscriptions exist at reconnect time: the restore must
		// still leave the tracker connected so later deltas are delivered.
		const reconnected = client.connect();
		await new Promise((r) => setTimeout(r, 0));
		mockWs.triggerOpen();
		await handshakeNamespaces(mockWs);
		triggerSchemaSync(mockWs);
		await reconnected;

		const handle = client.store.listen(["users", userId], (value) =>
			values.push(value),
		);
		await new Promise((r) => setTimeout(r, 0));
		const initial = decodeSent(mockWs.sentMessages.at(-1) as Uint8Array) as {
			id: number;
		};
		mockWs.triggerMessage(
			encodeToBuffer({ type: "ok", id: initial.id, subId: 7, value: [] }),
		);
		await handle.ready;

		mockWs.triggerMessage(
			encodeToBuffer({
				type: "StoreDelta",
				subId: 7,
				ops: [
					{
						op: "set",
						path: [0, userId],
						value: [packDocId(userId), 1, "Ada", 0, 0],
					},
				],
			}),
		);
		await waitFor(() => values.length === 2);
		expect(values[0]).toBeNull();
		expect(values[1]).toMatchObject({ name: "Ada" });

		client.disconnect();
		restoreWebSocket();
	});

	test("a presence denial during restore does not block store restoration", async () => {
		installMockWebSocket();
		const client = createClient(defaultOptions);
		const errors: Array<{ code?: string }> = [];
		const synced: string[] = [];
		client.on("error", (err) => errors.push(err));
		client.on("synced", () => synced.push("synced"));

		const connected = client.connect();
		await new Promise((r) => setTimeout(r, 0));
		mockWs.triggerOpen();
		triggerNamespaceOk(mockWs);
		triggerSchemaSync(mockWs);
		await connected;

		const listenHandle = client.store.listen(["users", "u1"], () => {});
		await new Promise((r) => setTimeout(r, 0));
		const storeSub = decodeSent(mockWs.sentMessages.at(-1) as Uint8Array) as {
			id: number;
			type: number;
		};
		expect(storeSub.type).toBe(WireMessageType.StoreSubscribe);
		mockWs.triggerMessage(
			encodeToBuffer({ type: "ok", id: storeSub.id, subId: 7, value: [] }),
		);
		await listenHandle.ready;

		const pendingPresence = client.presence.subscribe(() => {});
		await new Promise((r) => setTimeout(r, 0));
		const presenceScope = decodeSent(
			mockWs.sentMessages.at(-1) as Uint8Array,
		) as {
			id: number;
			type: number;
		};
		expect(presenceScope.type).toBe(WireMessageType.PresenceSetNamespace);
		mockWs.triggerMessage(
			encodeToBuffer({
				type: "ok",
				id: presenceScope.id,
				userId: packDocId(TEST_USER_ID),
			}),
		);
		await new Promise((r) => setTimeout(r, 0));
		const presenceSub = decodeSent(
			mockWs.sentMessages.at(-1) as Uint8Array,
		) as {
			id: number;
			type: number;
		};
		expect(presenceSub.type).toBe(WireMessageType.PresenceSubscribe);
		mockWs.triggerMessage(
			encodeToBuffer({
				type: "ok",
				id: presenceSub.id,
				users: [],
			}),
		);
		await pendingPresence;
		client.disconnect();

		const reconnecting = client.connect();
		await new Promise((r) => setTimeout(r, 0));
		const marker = mockWs.sentMessages.length;
		mockWs.triggerOpen();
		await handshakeNamespaces(mockWs);
		triggerSchemaSync(mockWs);
		await waitFor(() => {
			const replayed = mockWs.sentMessages
				.slice(marker)
				.map((message) => decodeSent(message) as { type: number });
			return (
				replayed.some(
					(message) => message.type === WireMessageType.PresenceSetNamespace,
				) &&
				replayed.some(
					(message) => message.type === WireMessageType.StoreSubscribe,
				)
			);
		}, 1_000);
		const replayed = mockWs.sentMessages
			.slice(marker)
			.map((message) => decodeSent(message) as { id: number; type: number });
		const presenceScopeReplay = replayed.find(
			(message) => message.type === WireMessageType.PresenceSetNamespace,
		);
		const storeReplay = replayed.find(
			(message) => message.type === WireMessageType.StoreSubscribe,
		);
		expect(presenceScopeReplay).toBeDefined();
		expect(storeReplay).toBeDefined();
		mockWs.triggerMessage(
			encodeToBuffer({
				type: "error",
				id: presenceScopeReplay?.id,
				code: "NAMESPACE_UNAUTHORIZED",
				message: "No presence access",
			}),
		);
		mockWs.triggerMessage(
			encodeToBuffer({
				type: "ok",
				id: storeReplay?.id,
				subId: 8,
				value: [],
			}),
		);
		await reconnecting;
		await waitFor(() => synced.length === 2);
		expect(errors.some((err) => err.code === "NAMESPACE_UNAUTHORIZED")).toBe(
			true,
		);
		client.disconnect();
		restoreWebSocket();
	});

	test("a retryable store action replay blocks synced until it recovers", async () => {
		installMockWebSocket();
		const client = createClient({
			...defaultOptions,
			retryRateLimits: false,
		});
		try {
			const synced: string[] = [];
			client.on("synced", () => synced.push("synced"));
			const triggerActionSchema = () =>
				mockWs.triggerMessage(
					encodeToBuffer({
						type: "SchemaSync",
						version: "1.0.0",
						tables: ["users"],
						fields: [["id", "name"]],
						fieldFlags: [[0b10, 0]],
						actions: ["checkout"],
						actionParams: [[]],
						actionReturns: [["order_id"]],
						actionFlags: [0b00],
					}),
				);

			const connected = client.connect();
			await new Promise((r) => setTimeout(r, 0));
			mockWs.triggerOpen();
			triggerNamespaceOk(mockWs);
			triggerActionSchema();
			await connected;

			const registered = client.actions.handle("checkout", () => ({
				order_id: "order-1",
			}));
			await new Promise((r) => setTimeout(r, 0));
			const initial = decodeSent(mockWs.sentMessages.at(-1) as Uint8Array) as {
				id: number;
				type: number;
			};
			expect(initial.type).toBe(WireMessageType.ActionRegister);
			mockWs.triggerMessage(encodeToBuffer({ type: "ok", id: initial.id }));
			await registered;
			client.disconnect();

			const reconnecting = client.connect();
			reconnecting.catch(() => {});
			await new Promise((r) => setTimeout(r, 0));
			mockWs.triggerOpen();
			await handshakeNamespaces(mockWs);
			const marker = mockWs.sentMessages.length;
			triggerActionSchema();
			await waitFor(
				() =>
					mockWs.sentMessages
						.slice(marker)
						.some(
							(message) =>
								(decodeSent(message) as { type: number }).type ===
								WireMessageType.ActionRegister,
						),
				2_000,
			);
			const failed = decodeSent(mockWs.sentMessages.at(-1) as Uint8Array) as {
				id: number;
			};
			mockWs.triggerMessage(
				encodeToBuffer({
					type: "error",
					id: failed.id,
					code: "RATE_LIMITED",
					message: "Too many requests",
				}),
			);
			await new Promise((r) => setTimeout(r, 50));
			expect(synced).toHaveLength(1);

			await waitFor(
				() =>
					mockWs.sentMessages
						.slice(marker)
						.filter(
							(message) =>
								(decodeSent(message) as { type: number }).type ===
								WireMessageType.ActionRegister,
						).length >= 2,
				2_000,
			);
			const retried = decodeSent(mockWs.sentMessages.at(-1) as Uint8Array) as {
				id: number;
			};
			mockWs.triggerMessage(encodeToBuffer({ type: "ok", id: retried.id }));
			await reconnecting;
			await waitFor(() => synced.length === 2);
		} finally {
			client.disconnect();
			restoreWebSocket();
		}
	});
	test("a retryable presence action replay survives store action failure", async () => {
		installMockWebSocket();
		const client = createClient({
			...defaultOptions,
			retryRateLimits: false,
		});
		try {
			const synced: string[] = [];
			client.on("synced", () => synced.push("synced"));
			const triggerActionSchema = () =>
				mockWs.triggerMessage(
					encodeToBuffer({
						type: "SchemaSync",
						version: "1.0.0",
						tables: ["users"],
						fields: [["id", "name"]],
						fieldFlags: [[0b10, 0]],
						actions: ["checkout", "ping"],
						actionParams: [[], []],
						actionReturns: [[], []],
						actionFlags: [0b00, 0b10],
					}),
				);

			const connected = client.connect();
			await new Promise((r) => setTimeout(r, 0));
			mockWs.triggerOpen();
			triggerNamespaceOk(mockWs);
			triggerActionSchema();
			await connected;

			const storeRegistered = client.actions.handle("checkout", () => ({}));
			await new Promise((r) => setTimeout(r, 0));
			const storeRegister = decodeSent(
				mockWs.sentMessages.at(-1) as Uint8Array,
			) as { id: number };
			mockWs.triggerMessage(
				encodeToBuffer({ type: "ok", id: storeRegister.id }),
			);
			await storeRegistered;

			const presenceRegistered = client.actions.handle("ping", () => {});
			await waitFor(
				() =>
					(
						decodeSent(mockWs.sentMessages.at(-1) as Uint8Array) as {
							type: number;
						}
					).type === WireMessageType.PresenceSetNamespace,
				1_000,
			);
			const presenceScope = decodeSent(
				mockWs.sentMessages.at(-1) as Uint8Array,
			) as { id: number };
			mockWs.triggerMessage(
				encodeToBuffer({
					type: "ok",
					id: presenceScope.id,
					userId: packDocId(TEST_USER_ID),
				}),
			);
			await new Promise((r) => setTimeout(r, 0));
			const presenceRegister = decodeSent(
				mockWs.sentMessages.at(-1) as Uint8Array,
			) as { id: number };
			mockWs.triggerMessage(
				encodeToBuffer({ type: "ok", id: presenceRegister.id }),
			);
			await presenceRegistered;
			client.disconnect();

			const reconnecting = client.connect();
			reconnecting.catch(() => {});
			await new Promise((r) => setTimeout(r, 0));
			mockWs.triggerOpen();
			await handshakeNamespaces(mockWs);
			const marker = mockWs.sentMessages.length;
			triggerActionSchema();
			await waitFor(() => {
				const messages = mockWs.sentMessages
					.slice(marker)
					.map((message) => decodeSent(message) as { type: number });
				return (
					messages.some(
						(message) => message.type === WireMessageType.PresenceSetNamespace,
					) &&
					messages.some(
						(message) => message.type === WireMessageType.ActionRegister,
					)
				);
			}, 2_000);
			const scope = decodeSent(mockWs.sentMessages.at(-1) as Uint8Array) as {
				id: number;
			};
			mockWs.triggerMessage(
				encodeToBuffer({
					type: "ok",
					id: scope.id,
					userId: packDocId(TEST_USER_ID),
				}),
			);
			await waitFor(
				() =>
					mockWs.sentMessages
						.slice(marker)
						.filter(
							(message) =>
								(decodeSent(message) as { type: number }).type ===
								WireMessageType.ActionRegister,
						).length >= 2,
				2_000,
			);
			const registers = mockWs.sentMessages
				.slice(marker)
				.map(
					(message) =>
						decodeSent(message) as { id: number; action_ids: number[] },
				)
				.filter((message) => Array.isArray(message.action_ids));
			const storeReplay = registers.find((message) =>
				message.action_ids.includes(0),
			);
			const presenceReplay = registers.find((message) =>
				message.action_ids.includes(1),
			);
			expect(storeReplay).toBeDefined();
			expect(presenceReplay).toBeDefined();
			mockWs.triggerMessage(
				encodeToBuffer({
					type: "error",
					id: storeReplay?.id,
					code: "PERMISSION_DENIED",
					message: "Store registration denied",
				}),
			);
			mockWs.triggerMessage(
				encodeToBuffer({
					type: "error",
					id: presenceReplay?.id,
					code: "RATE_LIMITED",
					message: "Too many requests",
				}),
			);
			await new Promise((r) => setTimeout(r, 50));
			expect(synced).toHaveLength(1);

			await waitFor(
				() =>
					mockWs.sentMessages
						.slice(marker)
						.filter(
							(message) =>
								(decodeSent(message) as { type: number }).type ===
								WireMessageType.ActionRegister,
						).length >= 4,
				2_000,
			);
			const retried = mockWs.sentMessages
				.slice(-2)
				.map((message) => decodeSent(message) as { id: number });
			for (const request of retried) {
				mockWs.triggerMessage(encodeToBuffer({ type: "ok", id: request.id }));
			}
			await reconnecting;
			await waitFor(() => synced.length === 2);
		} finally {
			client.disconnect();
			restoreWebSocket();
		}
	});
	test("a rejected presence switch preserves active presence consumers", async () => {
		installMockWebSocket();
		const client = createClient({
			...defaultOptions,
			presenceNamespace: "public",
		});
		const connected = client.connect();
		await new Promise((r) => setTimeout(r, 0));
		mockWs.triggerOpen();
		triggerNamespaceOk(mockWs);
		triggerSchemaSync(mockWs);
		await connected;

		const deliveries: number[] = [];
		const pendingPresence = client.presence.subscribe((users) =>
			deliveries.push(users.length),
		);
		await new Promise((r) => setTimeout(r, 0));
		const presenceScope = decodeSent(
			mockWs.sentMessages.at(-1) as Uint8Array,
		) as {
			id: number;
			type: number;
		};
		mockWs.triggerMessage(
			encodeToBuffer({
				type: "ok",
				id: presenceScope.id,
				userId: packDocId(TEST_USER_ID),
			}),
		);
		await new Promise((r) => setTimeout(r, 0));
		const presenceSub = decodeSent(
			mockWs.sentMessages.at(-1) as Uint8Array,
		) as {
			id: number;
			type: number;
		};
		mockWs.triggerMessage(
			encodeToBuffer({
				type: "ok",
				id: presenceSub.id,
				users: [],
			}),
		);
		await pendingPresence;

		const switching = client.setPresenceNamespace("other");
		await new Promise((r) => setTimeout(r, 0));
		const rejected = decodeSent(mockWs.sentMessages.at(-1) as Uint8Array) as {
			id: number;
		};
		mockWs.triggerMessage(
			encodeToBuffer({
				type: "error",
				id: rejected.id,
				code: "NAMESPACE_SWITCH_REJECTED",
				message: "Namespace switching is not allowed",
			}),
		);
		await expect(switching).rejects.toMatchObject({
			code: "NAMESPACE_SWITCH_REJECTED",
		});
		mockWs.triggerMessage(
			encodeToBuffer([
				WireMessageType.PresenceBroadcast,
				[[packDocId("019c1e50-7d11-7000-8000-000000000002"), 0, [], 1]],
			]),
		);
		await waitFor(() => deliveries.length === 2);
		expect(deliveries.at(-1)).toBe(1);

		const scopeRequestCount = () =>
			mockWs.sentMessages.filter((message) => {
				const msg = decodeSent(message) as { type: number };
				return msg.type === WireMessageType.PresenceSetNamespace;
			}).length;
		const beforeSet = scopeRequestCount();
		const setting = client.presence.set({});
		await new Promise((r) => setTimeout(r, 0));
		const setMessage = decodeSent(mockWs.sentMessages.at(-1) as Uint8Array) as {
			id: number;
			type: number;
		};
		expect(setMessage.type).toBe(WireMessageType.PresenceSet);
		mockWs.triggerMessage(encodeToBuffer({ type: "ok", id: setMessage.id }));
		await setting;
		expect(scopeRequestCount()).toBe(beforeSet);
		client.disconnect();
		restoreWebSocket();
	});

	test("presence.subscribe() before connect() registers at synced without an error", async () => {
		installMockWebSocket();
		const client = createClient(defaultOptions);
		const errors: unknown[] = [];
		client.on("error", (err) => errors.push(err));
		const deliveries: unknown[][] = [];
		const subscribed = client.presence.subscribe((users) =>
			deliveries.push(users),
		);
		subscribed.catch(() => {});

		const connected = client.connect();
		await new Promise((r) => setTimeout(r, 0));
		mockWs.triggerOpen();
		await handshakeNamespaces(mockWs);
		triggerSchemaSync(mockWs);
		const answered = new Set<number>();
		await waitFor(() => {
			for (const raw of mockWs.sentMessages) {
				const msg = decodeSent(raw) as { id: number; type: number };
				if (answered.has(msg.id)) continue;
				if (msg.type === WireMessageType.PresenceSetNamespace) {
					answered.add(msg.id);
					mockWs.triggerMessage(
						encodeToBuffer({
							type: "ok",
							id: msg.id,
							userId: packDocId(TEST_USER_ID),
						}),
					);
				} else if (msg.type === WireMessageType.PresenceSubscribe) {
					answered.add(msg.id);
					mockWs.triggerMessage(
						encodeToBuffer({ type: "ok", id: msg.id, users: [] }),
					);
				}
			}
			return deliveries.length > 0;
		});
		await connected;

		await expect(subscribed).resolves.toBeFunction();
		expect(deliveries).toEqual([[]]);
		expect(errors).toEqual([]);
		client.disconnect();
		restoreWebSocket();
	});

	test("a presence.subscribe() cut off by a dropped connection is restored at synced", async () => {
		installMockWebSocket();
		const client = createClient({
			...defaultOptions,
			reconnect: true,
			reconnectDelay: 10,
		});
		const connected = client.connect();
		await new Promise((r) => setTimeout(r, 0));
		mockWs.triggerOpen();
		await handshakeNamespaces(mockWs);
		triggerSchemaSync(mockWs);
		await connected;

		// Answers presence scope always, PresenceSubscribe only once `serve` is set.
		let serve = false;
		const answered = new Set<number>();
		const subscribeIds = () =>
			mockWs.sentMessages
				.map((raw) => decodeSent(raw) as { id: number; type: number })
				.filter((msg) => msg.type === WireMessageType.PresenceSubscribe)
				.map((msg) => msg.id);
		const replyTo = (msg: { id: number; type: number }) => {
			if (msg.type === WireMessageType.PresenceSetNamespace) {
				return { type: "ok", id: msg.id, userId: packDocId(TEST_USER_ID) };
			}
			if (msg.type !== WireMessageType.PresenceSubscribe || !serve) return null;
			return { type: "ok", id: msg.id, users: [] };
		};
		const pump = (until: () => boolean) =>
			waitFor(() => {
				for (const raw of mockWs.sentMessages) {
					const msg = decodeSent(raw) as { id: number; type: number };
					const reply = answered.has(msg.id) ? null : replyTo(msg);
					if (reply === null) continue;
					answered.add(msg.id);
					mockWs.triggerMessage(encodeToBuffer(reply));
				}
				return until();
			}, 1_000);

		const deliveries: unknown[][] = [];
		const subscribed = client.presence.subscribe((users) =>
			deliveries.push(users),
		);
		subscribed.catch(() => {});
		await pump(() => subscribeIds().length === 1);
		for (const id of subscribeIds()) answered.add(id);

		mockWs.triggerClose(1006, "Abnormal closure");
		await waitFor(() => client.status === "connecting");
		await new Promise((r) => setTimeout(r, 10));
		mockWs.triggerOpen();
		await handshakeNamespaces(mockWs);
		triggerSchemaSync(mockWs);
		serve = true;
		await pump(() => deliveries.length > 0);

		await expect(subscribed).resolves.toBeFunction();
		expect(deliveries).toEqual([[]]);
		client.disconnect();
		restoreWebSocket();
	});

	test("a syncStatus handler that disconnects ends the synced path", async () => {
		installMockWebSocket();
		const client = createClient(defaultOptions);
		const synced: unknown[] = [];
		client.on("synced", () => synced.push(true));
		client.on("syncStatus", ({ synced }) => {
			if (synced) client.disconnect();
		});
		const seen: unknown[] = [];
		client.on("syncStatus", (status) => seen.push(status));

		const connected = client.connect();
		await new Promise((r) => setTimeout(r, 0));
		mockWs.triggerOpen();
		triggerNamespaceOk(mockWs);
		triggerSchemaSync(mockWs);

		// The session synced before the handler ran: connect() succeeded.
		await expect(connected).resolves.toBeUndefined();
		await new Promise((r) => setTimeout(r, 0));
		expect(synced).toEqual([]);
		expect(client.status).toBe("disconnected");
		// The nested emission superseded the outer one for later listeners.
		expect(seen.at(-1)).toEqual({ status: "disconnected", synced: false });
		restoreWebSocket();
	});

	test("presence layers are resent after a reconnect and a namespace switch, not after a denied one", async () => {
		installMockWebSocket();
		const client = createClient({
			...defaultOptions,
			reconnect: true,
			reconnectDelay: 10,
		});
		const syncSchema = () =>
			mockWs.triggerMessage(
				encodeToBuffer({
					type: "SchemaSync",
					version: "1.0.0",
					tables: ["users"],
					fields: [["id", "namespace_id", "name", "created_at", "updated_at"]],
					fieldFlags: [[0b11, 0b01, 0b00, 0b01, 0b01]],
					presenceUserFields: ["status"],
				}),
			);
		// Answers presence scope and writes; `denyScope` rejects the next switch.
		let denyScope = false;
		const answered = new Set<number>();
		const presenceSets = () =>
			mockWs.sentMessages.filter(
				(raw) =>
					(decodeSent(raw) as { type: number }).type ===
					WireMessageType.PresenceSet,
			).length;
		const replyTo = (msg: { id: number; type: number }) => {
			if (msg.type === WireMessageType.PresenceSet) {
				return { type: "ok", id: msg.id };
			}
			if (msg.type !== WireMessageType.PresenceSetNamespace) return null;
			return denyScope
				? { type: "error", id: msg.id, code: "PERMISSION_DENIED", message: "" }
				: { type: "ok", id: msg.id, userId: packDocId(TEST_USER_ID) };
		};
		const pump = (until: () => boolean) =>
			waitFor(() => {
				for (const raw of mockWs.sentMessages) {
					const msg = decodeSent(raw) as { id: number; type: number };
					const reply = answered.has(msg.id) ? null : replyTo(msg);
					if (reply === null) continue;
					answered.add(msg.id);
					mockWs.triggerMessage(encodeToBuffer(reply));
				}
				return until();
			});

		const connected = client.connect();
		await new Promise((r) => setTimeout(r, 0));
		mockWs.triggerOpen();
		await handshakeNamespaces(mockWs);
		syncSchema();
		await connected;

		// A layer-only client: no presence.subscribe() anywhere.
		client.presence.layer({ status: "here" });
		await pump(() => presenceSets() === 1);

		mockWs.triggerClose(1006, "Abnormal closure");
		await waitFor(() => client.status === "connecting");
		await new Promise((r) => setTimeout(r, 10));
		mockWs.triggerOpen();
		await handshakeNamespaces(mockWs);
		syncSchema();
		await pump(() => presenceSets() === 2);

		const switching = client.setPresenceNamespace("room");
		await pump(() => presenceSets() === 3);
		await switching;

		denyScope = true;
		let deniedWith: unknown;
		client.setPresenceNamespace("forbidden").catch((err: unknown) => {
			deniedWith = err;
		});
		await pump(() => deniedWith !== undefined);
		expect(deniedWith).toMatchObject({ code: "PERMISSION_DENIED" });
		await new Promise((r) => setTimeout(r, 50));
		expect(presenceSets()).toBe(3);

		client.disconnect();
		restoreWebSocket();
	});

	test("a superseded presence switch does not invalidate presence state", async () => {
		installMockWebSocket();
		const client = createClient(defaultOptions);
		const connected = client.connect();
		await new Promise((r) => setTimeout(r, 0));
		mockWs.triggerOpen();
		triggerNamespaceOk(mockWs);
		triggerSchemaSync(mockWs);
		await connected;

		const deliveries: number[] = [];
		client.presence.subscribe((users) => deliveries.push(users.length));
		await new Promise((r) => setTimeout(r, 0));
		const presenceScope = decodeSent(
			mockWs.sentMessages.at(-1) as Uint8Array,
		) as {
			id: number;
			type: number;
		};
		mockWs.triggerMessage(
			encodeToBuffer({
				type: "ok",
				id: presenceScope.id,
				userId: packDocId(TEST_USER_ID),
			}),
		);
		await new Promise((r) => setTimeout(r, 0));
		const presenceSub = decodeSent(
			mockWs.sentMessages.at(-1) as Uint8Array,
		) as {
			id: number;
			type: number;
		};
		mockWs.triggerMessage(
			encodeToBuffer({
				type: "ok",
				id: presenceSub.id,
				users: [],
			}),
		);
		mockWs.triggerMessage(
			encodeToBuffer([
				WireMessageType.PresenceBroadcast,
				[[packDocId("019c1e50-7d11-7000-8000-000000000002"), 0, [], 1]],
			]),
		);
		await waitFor(() => deliveries.length === 2);
		expect(client.presence.getAll()).toHaveLength(1);

		const switching = client.setPresenceNamespace("other");
		await new Promise((r) => setTimeout(r, 0));
		const rejected = decodeSent(mockWs.sentMessages.at(-1) as Uint8Array) as {
			id: number;
		};
		mockWs.triggerMessage(
			encodeToBuffer({
				type: "error",
				id: rejected.id,
				code: "REQUEST_SUPERSEDED",
				message: "Superseded by a newer switch",
			}),
		);
		await expect(switching).rejects.toMatchObject({
			code: "REQUEST_SUPERSEDED",
		});
		expect(client.presence.getAll()).toHaveLength(1);
		expect(deliveries).toHaveLength(2);
		client.disconnect();
		restoreWebSocket();
	});

	test("a queued presence set is rejected when the namespace switches", async () => {
		installMockWebSocket();
		const client = createClient({
			...defaultOptions,
			presenceNamespace: "public",
		});
		try {
			const connected = client.connect();
			await new Promise((r) => setTimeout(r, 0));
			mockWs.triggerOpen();
			triggerNamespaceOk(mockWs);
			triggerSchemaSync(mockWs);
			await connected;

			const scopeSetup = client.setPresenceNamespace("public");
			await new Promise((r) => setTimeout(r, 0));
			const scope = decodeSent(mockWs.sentMessages.at(-1) as Uint8Array) as {
				id: number;
				type: number;
			};
			expect(scope.type).toBe(WireMessageType.PresenceSetNamespace);
			mockWs.triggerMessage(
				encodeToBuffer({
					type: "ok",
					id: scope.id,
					userId: packDocId(TEST_USER_ID),
				}),
			);
			await scopeSetup;

			const immediate = client.presence.set({});
			await new Promise((r) => setTimeout(r, 0));
			const immediateSet = decodeSent(
				mockWs.sentMessages.at(-1) as Uint8Array,
			) as {
				id: number;
				type: number;
			};
			expect(immediateSet.type).toBe(WireMessageType.PresenceSet);
			mockWs.triggerMessage(
				encodeToBuffer({ type: "ok", id: immediateSet.id }),
			);
			await immediate;

			const queued = client.presence.set({});
			const queuedOutcome = queued.then(
				() => null,
				(err: { code?: string }) => err.code,
			);
			const switching = client.setPresenceNamespace("other");
			await new Promise((r) => setTimeout(r, 20));
			const replacement = decodeSent(
				mockWs.sentMessages.at(-1) as Uint8Array,
			) as {
				id: number;
				type: number;
			};
			expect(replacement.type).toBe(WireMessageType.PresenceSetNamespace);
			mockWs.triggerMessage(
				encodeToBuffer({
					type: "ok",
					id: replacement.id,
					userId: packDocId(TEST_USER_ID),
				}),
			);
			await switching;
			await new Promise((r) => setTimeout(r, 0));

			const presenceSets = mockWs.sentMessages.filter((message) => {
				const msg = decodeSent(message) as { type: number };
				return msg.type === WireMessageType.PresenceSet;
			});
			expect(presenceSets).toHaveLength(1);
			expect(await queuedOutcome).toBe("REQUEST_SUPERSEDED");
		} finally {
			client.disconnect();
			restoreWebSocket();
		}
	});

	test("a rejected switch resumes a queued presence set in the old namespace", async () => {
		installMockWebSocket();
		const client = createClient({
			...defaultOptions,
			presenceNamespace: "public",
		});
		try {
			const connected = client.connect();
			await new Promise((r) => setTimeout(r, 0));
			mockWs.triggerOpen();
			triggerNamespaceOk(mockWs);
			triggerSchemaSync(mockWs);
			await connected;

			const scopeSetup = client.setPresenceNamespace("public");
			await new Promise((r) => setTimeout(r, 0));
			const scope = decodeSent(mockWs.sentMessages.at(-1) as Uint8Array) as {
				id: number;
				type: number;
			};
			mockWs.triggerMessage(
				encodeToBuffer({
					type: "ok",
					id: scope.id,
					userId: packDocId(TEST_USER_ID),
				}),
			);
			await scopeSetup;

			const immediate = client.presence.set({});
			await new Promise((r) => setTimeout(r, 0));
			const immediateSet = decodeSent(
				mockWs.sentMessages.at(-1) as Uint8Array,
			) as {
				id: number;
				type: number;
			};
			mockWs.triggerMessage(
				encodeToBuffer({ type: "ok", id: immediateSet.id }),
			);
			await immediate;

			const queued = client.presence.set({});
			const queuedOutcome = queued.then(
				() => null,
				(err: { code?: string }) => err.code,
			);
			const switching = client.setPresenceNamespace("other");
			await new Promise((r) => setTimeout(r, 0));
			const rejected = decodeSent(mockWs.sentMessages.at(-1) as Uint8Array) as {
				id: number;
			};
			mockWs.triggerMessage(
				encodeToBuffer({
					type: "error",
					id: rejected.id,
					code: "NAMESPACE_SWITCH_REJECTED",
					message: "Namespace switching is not allowed",
				}),
			);
			await expect(switching).rejects.toMatchObject({
				code: "NAMESPACE_SWITCH_REJECTED",
			});
			await new Promise((r) => setTimeout(r, 20));

			const presenceSets = mockWs.sentMessages.filter((message) => {
				const msg = decodeSent(message) as { type: number };
				return msg.type === WireMessageType.PresenceSet;
			});
			expect(presenceSets).toHaveLength(2);
			const resumed = decodeSent(presenceSets.at(-1) as Uint8Array) as {
				id: number;
			};
			mockWs.triggerMessage(encodeToBuffer({ type: "ok", id: resumed.id }));
			await queued;
			expect(await queuedOutcome).toBeNull();
		} finally {
			client.disconnect();
			restoreWebSocket();
		}
	});

	test("a delayed rejected switch resumes a queued presence set in the old namespace", async () => {
		installMockWebSocket();
		const client = createClient({
			...defaultOptions,
			presenceNamespace: "public",
		});
		try {
			const connected = client.connect();
			await new Promise((r) => setTimeout(r, 0));
			mockWs.triggerOpen();
			triggerNamespaceOk(mockWs);
			triggerSchemaSync(mockWs);
			await connected;

			const scopeSetup = client.setPresenceNamespace("public");
			await new Promise((r) => setTimeout(r, 0));
			const scope = decodeSent(mockWs.sentMessages.at(-1) as Uint8Array) as {
				id: number;
				type: number;
			};
			mockWs.triggerMessage(
				encodeToBuffer({
					type: "ok",
					id: scope.id,
					userId: packDocId(TEST_USER_ID),
				}),
			);
			await scopeSetup;

			const immediate = client.presence.set({});
			await new Promise((r) => setTimeout(r, 0));
			const immediateSet = decodeSent(
				mockWs.sentMessages.at(-1) as Uint8Array,
			) as {
				id: number;
				type: number;
			};
			mockWs.triggerMessage(
				encodeToBuffer({ type: "ok", id: immediateSet.id }),
			);
			await immediate;

			const queued = client.presence.set({});
			const queuedOutcome = queued.then(
				() => null,
				(err: { code?: string }) => err.code,
			);
			const switching = client.setPresenceNamespace("other");
			await new Promise((r) => setTimeout(r, 0));
			const rejected = decodeSent(mockWs.sentMessages.at(-1) as Uint8Array) as {
				id: number;
			};
			await new Promise((r) => setTimeout(r, 30));
			mockWs.triggerMessage(
				encodeToBuffer({
					type: "error",
					id: rejected.id,
					code: "NAMESPACE_SWITCH_REJECTED",
					message: "Namespace switching is not allowed",
				}),
			);
			await expect(switching).rejects.toMatchObject({
				code: "NAMESPACE_SWITCH_REJECTED",
			});
			await new Promise((r) => setTimeout(r, 20));

			const presenceSets = mockWs.sentMessages.filter((message) => {
				const msg = decodeSent(message) as { type: number };
				return msg.type === WireMessageType.PresenceSet;
			});
			expect(presenceSets).toHaveLength(2);
			const resumed = decodeSent(presenceSets.at(-1) as Uint8Array) as {
				id: number;
			};
			mockWs.triggerMessage(encodeToBuffer({ type: "ok", id: resumed.id }));
			await queued;
			expect(await queuedOutcome).toBeNull();
		} finally {
			client.disconnect();
			restoreWebSocket();
		}
	});

	test("a stale switch promise rejects with REQUEST_SUPERSEDED", async () => {
		installMockWebSocket();
		const client = createClient(defaultOptions);
		try {
			const connected = client.connect();
			await new Promise((r) => setTimeout(r, 0));
			mockWs.triggerOpen();
			triggerNamespaceOk(mockWs);
			triggerSchemaSync(mockWs);
			await connected;

			const first = client.setPresenceNamespace("room1");
			first.catch(() => {});
			await new Promise((r) => setTimeout(r, 0));
			const firstScope = decodeSent(
				mockWs.sentMessages.at(-1) as Uint8Array,
			) as {
				id: number;
			};
			const second = client.setPresenceNamespace("room2");
			second.catch(() => {});
			await new Promise((r) => setTimeout(r, 0));

			mockWs.triggerMessage(
				encodeToBuffer({
					type: "ok",
					id: firstScope.id,
					userId: packDocId(TEST_USER_ID),
				}),
			);
			await expect(first).rejects.toMatchObject({
				code: "REQUEST_SUPERSEDED",
			});
		} finally {
			client.disconnect();
			restoreWebSocket();
		}
	});

	test("a stale switch completion does not invalidate a newer switch", async () => {
		installMockWebSocket();
		const client = createClient(defaultOptions);
		try {
			const connected = client.connect();
			await new Promise((r) => setTimeout(r, 0));
			mockWs.triggerOpen();
			triggerNamespaceOk(mockWs);
			triggerSchemaSync(mockWs);
			await connected;

			const deliveries: number[] = [];
			client.presence.subscribe((users) => deliveries.push(users.length));
			await new Promise((r) => setTimeout(r, 0));
			const presenceScope = decodeSent(
				mockWs.sentMessages.at(-1) as Uint8Array,
			) as { id: number; type: number };
			mockWs.triggerMessage(
				encodeToBuffer({
					type: "ok",
					id: presenceScope.id,
					userId: packDocId(TEST_USER_ID),
				}),
			);
			await new Promise((r) => setTimeout(r, 0));
			const presenceSub = decodeSent(
				mockWs.sentMessages.at(-1) as Uint8Array,
			) as {
				id: number;
				type: number;
			};
			mockWs.triggerMessage(
				encodeToBuffer({
					type: "ok",
					id: presenceSub.id,
					users: [],
				}),
			);
			mockWs.triggerMessage(
				encodeToBuffer([
					WireMessageType.PresenceBroadcast,
					[[packDocId("019c1e50-7d11-7000-8000-000000000002"), 0, [], 1]],
				]),
			);
			await waitFor(() => deliveries.length === 2);
			expect(client.presence.getAll()).toHaveLength(1);

			const first = client.setPresenceNamespace("room1");
			first.catch(() => {});
			await new Promise((r) => setTimeout(r, 0));
			const firstScope = decodeSent(
				mockWs.sentMessages.at(-1) as Uint8Array,
			) as {
				id: number;
			};
			const second = client.setPresenceNamespace("room2");
			second.catch(() => {});
			await new Promise((r) => setTimeout(r, 0));

			mockWs.triggerMessage(
				encodeToBuffer({
					type: "ok",
					id: firstScope.id,
					userId: packDocId(TEST_USER_ID),
				}),
			);
			await new Promise((r) => setTimeout(r, 0));

			expect(client.presence.getAll()).toHaveLength(1);
			expect(deliveries).toHaveLength(2);
		} finally {
			client.disconnect();
			restoreWebSocket();
		}
	});

	test("a failed presence switch invalidates the server-reset scope", async () => {
		installMockWebSocket();
		const client = createClient(defaultOptions);
		try {
			const connected = client.connect();
			await new Promise((r) => setTimeout(r, 0));
			mockWs.triggerOpen();
			triggerNamespaceOk(mockWs);
			triggerSchemaSync(mockWs);
			await connected;

			const deliveries: number[] = [];
			client.presence.subscribe((users) => deliveries.push(users.length));
			await new Promise((r) => setTimeout(r, 0));
			const presenceScope = decodeSent(
				mockWs.sentMessages.at(-1) as Uint8Array,
			) as { id: number; type: number };
			mockWs.triggerMessage(
				encodeToBuffer({
					type: "ok",
					id: presenceScope.id,
					userId: packDocId(TEST_USER_ID),
				}),
			);
			await new Promise((r) => setTimeout(r, 0));
			const presenceSub = decodeSent(
				mockWs.sentMessages.at(-1) as Uint8Array,
			) as {
				id: number;
				type: number;
			};
			mockWs.triggerMessage(
				encodeToBuffer({
					type: "ok",
					id: presenceSub.id,
					users: [],
				}),
			);
			mockWs.triggerMessage(
				encodeToBuffer([
					WireMessageType.PresenceBroadcast,
					[[packDocId("019c1e50-7d11-7000-8000-000000000002"), 0, [], 1]],
				]),
			);
			await waitFor(() => deliveries.length === 2);
			expect(client.presence.getAll()).toHaveLength(1);

			const switching = client.setPresenceNamespace("other");
			await new Promise((r) => setTimeout(r, 0));
			const rejected = decodeSent(mockWs.sentMessages.at(-1) as Uint8Array) as {
				id: number;
			};
			mockWs.triggerMessage(
				encodeToBuffer({
					type: "error",
					id: rejected.id,
					code: "NAMESPACE_UNAUTHORIZED",
					message: "No presence access",
				}),
			);
			await expect(switching).rejects.toMatchObject({
				code: "NAMESPACE_UNAUTHORIZED",
			});
			await new Promise((r) => setTimeout(r, 0));
			expect(client.presence.getAll()).toHaveLength(0);
		} finally {
			client.disconnect();
			restoreWebSocket();
		}
	});

	test("setStoreNamespace replays store subscriptions without touching presence", async () => {
		installMockWebSocket();
		const client = createClient(defaultOptions);
		const connected = client.connect();
		await new Promise((r) => setTimeout(r, 0));
		mockWs.triggerOpen();
		triggerNamespaceOk(mockWs);
		triggerSchemaSync(mockWs);
		await connected;

		const pendingPresence = client.presence.subscribe(() => {});
		await new Promise((r) => setTimeout(r, 0));
		const presenceScope = decodeSent(
			mockWs.sentMessages.at(-1) as Uint8Array,
		) as {
			id: number;
			type: number;
		};
		expect(presenceScope.type).toBe(WireMessageType.PresenceSetNamespace);
		mockWs.triggerMessage(
			encodeToBuffer({
				type: "ok",
				id: presenceScope.id,
				userId: packDocId(TEST_USER_ID),
			}),
		);
		await new Promise((r) => setTimeout(r, 0));
		const presenceSubscribe = decodeSent(
			mockWs.sentMessages.at(-1) as Uint8Array,
		) as { id: number; type: number };
		expect(presenceSubscribe.type).toBe(WireMessageType.PresenceSubscribe);
		mockWs.triggerMessage(
			encodeToBuffer({
				type: "ok",
				id: presenceSubscribe.id,
				users: [],
			}),
		);
		const unsubscribe = await pendingPresence;

		const switching = client.setStoreNamespace("other");
		await new Promise((r) => setTimeout(r, 0));
		const namespace = decodeSent(mockWs.sentMessages.at(-1) as Uint8Array) as {
			id: number;
		};
		mockWs.triggerMessage(
			encodeToBuffer({
				type: "ok",
				id: namespace.id,
				userId: packDocId(TEST_USER_ID),
			}),
		);
		await switching;

		// The switch restored the store scope without re-subscribing presence.
		const presenceSubscribes = mockWs.sentMessages.filter((message) => {
			const msg = decodeSent(message) as { type: number };
			return msg.type === WireMessageType.PresenceSubscribe;
		});
		expect(presenceSubscribes).toHaveLength(1);

		const removing = unsubscribe();
		await new Promise((r) => setTimeout(r, 0));
		const remove = decodeSent(mockWs.sentMessages.at(-1) as Uint8Array) as {
			id: number;
		};
		mockWs.triggerMessage(encodeToBuffer({ type: "ok", id: remove.id }));
		await removing;
		client.disconnect();
		restoreWebSocket();
	});

	test("setStoreNamespace replays store-scoped action registrations", async () => {
		installMockWebSocket();
		const client = createClient(defaultOptions);
		const connected = client.connect();
		await new Promise((r) => setTimeout(r, 0));
		mockWs.triggerOpen();
		triggerNamespaceOk(mockWs);
		mockWs.triggerMessage(
			encodeToBuffer({
				type: "SchemaSync",
				version: "1.0.0",
				tables: ["users"],
				fields: [["id", "name"]],
				fieldFlags: [[0b10, 0]],
				actions: ["checkout"],
				actionParams: [[]],
				actionReturns: [["order_id"]],
				actionFlags: [0b01],
			}),
		);
		await connected;

		const registered = client.actions.handle("checkout", () => ({
			order_id: "order-1",
		}));
		await new Promise((r) => setTimeout(r, 0));
		const initial = decodeSent(mockWs.sentMessages.at(-1) as Uint8Array) as {
			id: number;
			type: number;
		};
		expect(initial.type).toBe(WireMessageType.ActionRegister);
		mockWs.triggerMessage(encodeToBuffer({ type: "ok", id: initial.id }));
		await registered;

		const marker = mockWs.sentMessages.length;
		const switching = client.setStoreNamespace("other");
		await new Promise((r) => setTimeout(r, 0));
		const namespace = decodeSent(mockWs.sentMessages.at(-1) as Uint8Array) as {
			id: number;
			type: number;
		};
		expect(namespace.type).toBe(WireMessageType.StoreSetNamespace);
		mockWs.triggerMessage(
			encodeToBuffer({
				type: "ok",
				id: namespace.id,
				userId: packDocId(TEST_USER_ID),
			}),
		);
		await switching;

		await waitFor(() =>
			mockWs.sentMessages
				.slice(marker)
				.some(
					(message) =>
						(decodeSent(message) as { type: number }).type ===
						WireMessageType.ActionRegister,
				),
		);
		const replay = mockWs.sentMessages
			.slice(marker)
			.map((message) => decodeSent(message))
			.find((message) => message.type === WireMessageType.ActionRegister);
		expect(replay?.action_ids).toEqual([0]);
		client.disconnect();
		restoreWebSocket();
	});

	test("overlapping same-target store switches issue one switch and one replay", async () => {
		const userId = "019c1e50-7d11-7000-8000-000000000001";
		installMockWebSocket();
		const client = createClient(defaultOptions);
		try {
			const connected = client.connect();
			await new Promise((r) => setTimeout(r, 0));
			mockWs.triggerOpen();
			triggerNamespaceOk(mockWs);
			triggerSchemaSync(mockWs);
			await connected;

			const values: JsonValue[] = [];
			const handle = client.store.listen(["users", userId], (value) =>
				values.push(value),
			);
			await waitFor(() => {
				const msg = decodeSent(mockWs.sentMessages.at(-1) as Uint8Array) as {
					type: number;
				};
				return msg.type === WireMessageType.StoreSubscribe;
			});
			const initial = decodeSent(mockWs.sentMessages.at(-1) as Uint8Array) as {
				id: number;
			};
			mockWs.triggerMessage(
				encodeToBuffer({ type: "ok", id: initial.id, subId: 7, value: [] }),
			);
			await handle.ready;

			const marker = mockWs.sentMessages.length;
			const first = client.setStoreNamespace("other");
			const second = client.setStoreNamespace("other");
			await waitFor(() =>
				mockWs.sentMessages
					.slice(marker)
					.some(
						(message) =>
							(decodeSent(message) as { type: number }).type ===
							WireMessageType.StoreSetNamespace,
					),
			);
			await new Promise((r) => setTimeout(r, 10));
			const beforeAck = mockWs.sentMessages
				.slice(marker)
				.map((message) => decodeSent(message) as { id: number; type: number });
			expect(
				beforeAck.filter(
					(msg) => msg.type === WireMessageType.StoreSetNamespace,
				),
			).toHaveLength(1);
			expect(
				beforeAck.filter((msg) => msg.type === WireMessageType.StoreSubscribe),
			).toHaveLength(0);
			const namespace = beforeAck.find(
				(msg) => msg.type === WireMessageType.StoreSetNamespace,
			) as { id: number };
			mockWs.triggerMessage(
				encodeToBuffer({
					type: "ok",
					id: namespace.id,
					userId: packDocId(TEST_USER_ID),
				}),
			);
			await waitFor(() =>
				mockWs.sentMessages
					.slice(marker)
					.some(
						(message) =>
							(decodeSent(message) as { type: number }).type ===
							WireMessageType.StoreSubscribe,
					),
			);
			const replayed = mockWs.sentMessages
				.slice(marker)
				.map((message) => decodeSent(message) as { id: number; type: number })
				.find((msg) => msg.type === WireMessageType.StoreSubscribe) as {
				id: number;
			};
			mockWs.triggerMessage(
				encodeToBuffer({ type: "ok", id: replayed.id, subId: 11, value: [] }),
			);
			await Promise.all([first, second]);

			const afterRestore = mockWs.sentMessages
				.slice(marker)
				.map((message) => decodeSent(message) as { type: number });
			expect(
				afterRestore.filter(
					(msg) => msg.type === WireMessageType.StoreSetNamespace,
				),
			).toHaveLength(1);
			expect(
				afterRestore.filter(
					(msg) => msg.type === WireMessageType.StoreSubscribe,
				),
			).toHaveLength(1);
			expect(handle.disposed).toBe(false);

			mockWs.triggerMessage(
				encodeToBuffer({
					type: "StoreDelta",
					subId: 11,
					ops: [
						{
							op: "set",
							path: [0, userId],
							value: [packDocId(userId), 1, "Ada", 0, 0],
						},
					],
				}),
			);
			await waitFor(() =>
				values.some(
					(value) => (value as { name?: JsonValue } | null)?.name === "Ada",
				),
			);
			handle.unlisten();
		} finally {
			client.disconnect();
			restoreWebSocket();
		}
	});

	test("overlapping different-target store switches are serialized", async () => {
		const userId = "019c1e50-7d11-7000-8000-000000000001";
		installMockWebSocket();
		const client = createClient(defaultOptions);
		try {
			const connected = client.connect();
			await new Promise((r) => setTimeout(r, 0));
			mockWs.triggerOpen();
			triggerNamespaceOk(mockWs);
			triggerSchemaSync(mockWs);
			await connected;

			const values: JsonValue[] = [];
			const handle = client.store.listen(["users", userId], (value) =>
				values.push(value),
			);
			await waitFor(() => {
				const msg = decodeSent(mockWs.sentMessages.at(-1) as Uint8Array) as {
					type: number;
				};
				return msg.type === WireMessageType.StoreSubscribe;
			});
			const initial = decodeSent(mockWs.sentMessages.at(-1) as Uint8Array) as {
				id: number;
			};
			mockWs.triggerMessage(
				encodeToBuffer({ type: "ok", id: initial.id, subId: 7, value: [] }),
			);
			await handle.ready;

			const marker = mockWs.sentMessages.length;
			const first = client.setStoreNamespace("first");
			const second = client.setStoreNamespace("second");
			const sent = () =>
				mockWs.sentMessages
					.slice(marker)
					.map(
						(message) => decodeSent(message) as { id: number; type: number },
					);
			await waitFor(
				() =>
					sent().filter((m) => m.type === WireMessageType.StoreSetNamespace)
						.length === 1,
			);
			const firstNamespace = sent().find(
				(m) => m.type === WireMessageType.StoreSetNamespace,
			) as { id: number };
			mockWs.triggerMessage(
				encodeToBuffer({
					type: "ok",
					id: firstNamespace.id,
					userId: packDocId(TEST_USER_ID),
				}),
			);
			await waitFor(
				() =>
					sent().filter((m) => m.type === WireMessageType.StoreSetNamespace)
						.length === 2 &&
					sent().filter((m) => m.type === WireMessageType.StoreSubscribe)
						.length === 1,
			);
			const namespaces = sent().filter(
				(m) => m.type === WireMessageType.StoreSetNamespace,
			);
			expect((namespaces[1] as { id: number }).id).toBeGreaterThan(
				(namespaces[0] as { id: number }).id,
			);
			const secondNamespace = namespaces[1] as { id: number };
			const firstReplay = sent().find(
				(m) => m.type === WireMessageType.StoreSubscribe,
			) as { id: number };
			mockWs.triggerMessage(
				encodeToBuffer({
					type: "ok",
					id: firstReplay.id,
					subId: 11,
					value: [],
				}),
			);
			await first;

			mockWs.triggerMessage(
				encodeToBuffer({
					type: "ok",
					id: secondNamespace.id,
					userId: packDocId(TEST_USER_ID),
				}),
			);
			await waitFor(
				() =>
					sent().filter((m) => m.type === WireMessageType.StoreSubscribe)
						.length === 2,
			);
			const secondReplay = sent().filter(
				(m) => m.type === WireMessageType.StoreSubscribe,
			)[1] as { id: number };
			mockWs.triggerMessage(
				encodeToBuffer({
					type: "ok",
					id: secondReplay.id,
					subId: 12,
					value: [],
				}),
			);
			await second;

			mockWs.triggerMessage(
				encodeToBuffer({
					type: "StoreDelta",
					subId: 12,
					ops: [
						{
							op: "set",
							path: [0, userId],
							value: [packDocId(userId), 1, "Ada", 0, 0],
						},
					],
				}),
			);
			await waitFor(() =>
				values.some(
					(value) => (value as { name?: JsonValue } | null)?.name === "Ada",
				),
			);
			handle.unlisten();
		} finally {
			client.disconnect();
			restoreWebSocket();
		}
	});

	test("a switch during a reconnect replay keeps the registration", async () => {
		const userId = "019c1e50-7d11-7000-8000-000000000001";
		installMockWebSocket();
		const client = createClient(defaultOptions);
		try {
			const errors: unknown[] = [];
			client.on("error", (err) => errors.push(err));
			const connected = client.connect();
			await new Promise((r) => setTimeout(r, 0));
			mockWs.triggerOpen();
			triggerNamespaceOk(mockWs);
			triggerSchemaSync(mockWs);
			await connected;

			const values: JsonValue[] = [];
			const handle = client.store.listen(["users", userId], (value) =>
				values.push(value),
			);
			const subscribes = () =>
				mockWs.sentMessages
					.map((message) => decodeSent(message) as { id: number; type: number })
					.filter((message) => message.type === WireMessageType.StoreSubscribe);
			await waitFor(() => subscribes().length === 1);
			const initial = subscribes()[0] as { id: number };
			mockWs.triggerMessage(
				encodeToBuffer({ type: "ok", id: initial.id, subId: 7, value: [] }),
			);
			await handle.ready;

			client.disconnect();
			const reconnecting = client.connect();
			reconnecting.catch(() => {});
			await new Promise((r) => setTimeout(r, 0));
			mockWs.triggerOpen();
			await handshakeNamespaces(mockWs);
			triggerSchemaSync(mockWs);
			await waitFor(() => subscribes().length === 2);

			const marker = mockWs.sentMessages.length;
			const switching = client.setStoreNamespace("other");
			await waitFor(() =>
				mockWs.sentMessages
					.slice(marker)
					.some(
						(message) =>
							(decodeSent(message) as { type: number }).type ===
							WireMessageType.StoreSetNamespace,
					),
			);
			const switchingMsg = mockWs.sentMessages
				.slice(marker)
				.map((message) => decodeSent(message) as { id: number; type: number })
				.find((m) => m.type === WireMessageType.StoreSetNamespace) as {
				id: number;
			};
			const replay = subscribes()[1] as { id: number };
			mockWs.triggerMessage(
				encodeToBuffer({
					type: "error",
					id: replay.id,
					code: "SESSION_NOT_READY",
					message: "scope switching",
				}),
			);
			await new Promise((r) => setTimeout(r, 10));
			expect(errors).toHaveLength(0);
			expect(handle.disposed).toBe(false);

			mockWs.triggerMessage(
				encodeToBuffer({
					type: "ok",
					id: switchingMsg.id,
					userId: packDocId(TEST_USER_ID),
				}),
			);
			await waitFor(() => subscribes().length === 3);
			const restored = subscribes()[2] as { id: number };
			mockWs.triggerMessage(
				encodeToBuffer({ type: "ok", id: restored.id, subId: 9, value: [] }),
			);
			await Promise.all([switching, reconnecting]);
			expect(errors).toEqual([]);

			mockWs.triggerMessage(
				encodeToBuffer({
					type: "StoreDelta",
					subId: 9,
					ops: [
						{
							op: "set",
							path: [0, userId],
							value: [packDocId(userId), 1, "Ada", 0, 0],
						},
					],
				}),
			);
			await waitFor(() =>
				values.some(
					(value) => (value as { name?: JsonValue } | null)?.name === "Ada",
				),
			);
			handle.unlisten();
		} finally {
			client.disconnect();
			restoreWebSocket();
		}
	});

	test("a newer store switch supersedes an endlessly retrying restore", async () => {
		const userId = "019c1e50-7d11-7000-8000-000000000001";
		installMockWebSocket();
		const client = createClient(defaultOptions);
		try {
			const errors: unknown[] = [];
			client.on("error", (err) => errors.push(err));
			const connected = client.connect();
			await new Promise((r) => setTimeout(r, 0));
			mockWs.triggerOpen();
			triggerNamespaceOk(mockWs);
			triggerSchemaSync(mockWs);
			await connected;

			const values: JsonValue[] = [];
			const handle = client.store.listen(["users", userId], (value) =>
				values.push(value),
			);
			await waitFor(() => {
				const msg = decodeSent(mockWs.sentMessages.at(-1) as Uint8Array) as {
					type: number;
				};
				return msg.type === WireMessageType.StoreSubscribe;
			});
			const initial = decodeSent(mockWs.sentMessages.at(-1) as Uint8Array) as {
				id: number;
			};
			mockWs.triggerMessage(
				encodeToBuffer({ type: "ok", id: initial.id, subId: 7, value: [] }),
			);
			await handle.ready;

			const marker = mockWs.sentMessages.length;
			const sent = () =>
				mockWs.sentMessages
					.slice(marker)
					.map(
						(message) => decodeSent(message) as { id: number; type: number },
					);
			const first = client.setStoreNamespace("first");
			const firstResult = first.then(
				() => "resolved",
				(err: unknown) => err as { code?: string },
			);
			await waitFor(
				() =>
					sent().filter((m) => m.type === WireMessageType.StoreSetNamespace)
						.length === 1,
			);
			const firstSwitch = sent().find(
				(m) => m.type === WireMessageType.StoreSetNamespace,
			) as { id: number };
			mockWs.triggerMessage(
				encodeToBuffer({
					type: "ok",
					id: firstSwitch.id,
					userId: packDocId(TEST_USER_ID),
				}),
			);
			await waitFor(
				() =>
					sent().filter((m) => m.type === WireMessageType.StoreSubscribe)
						.length === 1,
			);
			const firstReplay = sent().find(
				(m) => m.type === WireMessageType.StoreSubscribe,
			) as { id: number };
			mockWs.triggerMessage(
				encodeToBuffer({
					type: "error",
					id: firstReplay.id,
					code: "BACKPRESSURE_LIMIT",
					message: "retry me",
				}),
			);

			const second = client.setStoreNamespace("second");
			await waitFor(
				() =>
					sent().filter((m) => m.type === WireMessageType.StoreSetNamespace)
						.length === 2,
			);
			const secondSwitch = sent().filter(
				(m) => m.type === WireMessageType.StoreSetNamespace,
			)[1] as { id: number };
			mockWs.triggerMessage(
				encodeToBuffer({
					type: "ok",
					id: secondSwitch.id,
					userId: packDocId(TEST_USER_ID),
				}),
			);
			await waitFor(
				() =>
					sent().filter((m) => m.type === WireMessageType.StoreSubscribe)
						.length === 2,
				2_000,
			);
			const secondReplay = sent().filter(
				(m) => m.type === WireMessageType.StoreSubscribe,
			)[1] as { id: number };
			mockWs.triggerMessage(
				encodeToBuffer({
					type: "ok",
					id: secondReplay.id,
					subId: 9,
					value: [],
				}),
			);
			await second;
			expect(await firstResult).toMatchObject({ code: "REQUEST_SUPERSEDED" });
			expect(handle.disposed).toBe(false);
			expect(errors).toEqual([]);

			mockWs.triggerMessage(
				encodeToBuffer({
					type: "StoreDelta",
					subId: 9,
					ops: [
						{
							op: "set",
							path: [0, userId],
							value: [packDocId(userId), 1, "Ada", 0, 0],
						},
					],
				}),
			);
			await waitFor(() =>
				values.some(
					(value) => (value as { name?: JsonValue } | null)?.name === "Ada",
				),
			);
			handle.unlisten();
		} finally {
			client.disconnect();
			restoreWebSocket();
		}
	});

	test("a disconnect settles in-flight store namespace and same-target restores", async () => {
		const userId = "019c1e50-7d11-7000-8000-000000000001";
		installMockWebSocket();
		const client = createClient(defaultOptions);
		try {
			const connected = client.connect();
			await new Promise((r) => setTimeout(r, 0));
			mockWs.triggerOpen();
			triggerNamespaceOk(mockWs);
			triggerSchemaSync(mockWs);
			await connected;

			const values: JsonValue[] = [];
			const handle = client.store.listen(["users", userId], (value) =>
				values.push(value),
			);
			const subscribes = () =>
				mockWs.sentMessages
					.map((message) => decodeSent(message) as { id: number; type: number })
					.filter((message) => message.type === WireMessageType.StoreSubscribe);
			await waitFor(() => subscribes().length === 1);
			const initial = subscribes()[0] as { id: number };
			mockWs.triggerMessage(
				encodeToBuffer({ type: "ok", id: initial.id, subId: 7, value: [] }),
			);
			await handle.ready;

			const marker = mockWs.sentMessages.length;
			const first = client.setStoreNamespace("other");
			await waitFor(() =>
				mockWs.sentMessages
					.slice(marker)
					.some(
						(message) =>
							(decodeSent(message) as { type: number }).type ===
							WireMessageType.StoreSetNamespace,
					),
			);
			const switching = mockWs.sentMessages
				.slice(marker)
				.map((message) => decodeSent(message) as { id: number; type: number })
				.find((m) => m.type === WireMessageType.StoreSetNamespace) as {
				id: number;
			};
			mockWs.triggerMessage(
				encodeToBuffer({
					type: "ok",
					id: switching.id,
					userId: packDocId(TEST_USER_ID),
				}),
			);
			await waitFor(() => subscribes().length === 2);

			const same = client.setStoreNamespace("other");
			await new Promise((r) => setTimeout(r, 0));
			const firstResult = first.then(
				() => "resolved",
				(err: unknown) => err as { code?: string },
			);
			const sameResult = same.then(
				() => "resolved",
				(err: unknown) => err as { code?: string },
			);

			client.disconnect();
			const settled = await Promise.race([
				Promise.all([firstResult, sameResult]).then(() => true),
				new Promise<boolean>((resolve) => setTimeout(() => resolve(false), 50)),
			]);
			expect(settled).toBe(true);
			expect(await firstResult).toMatchObject({
				code: ErrorCodes.CLIENT_DISCONNECT,
			});
			expect(await sameResult).toMatchObject({
				code: ErrorCodes.CLIENT_DISCONNECT,
			});

			const reconnecting = client.connect();
			await new Promise((r) => setTimeout(r, 0));
			mockWs.triggerOpen();
			await handshakeNamespaces(mockWs);
			triggerSchemaSync(mockWs);
			await waitFor(() => subscribes().length === 3);
			const restored = subscribes()[2] as { id: number };
			mockWs.triggerMessage(
				encodeToBuffer({ type: "ok", id: restored.id, subId: 8, value: [] }),
			);
			await reconnecting;

			mockWs.triggerMessage(
				encodeToBuffer({
					type: "StoreDelta",
					subId: 8,
					ops: [
						{
							op: "set",
							path: [0, userId],
							value: [packDocId(userId), 1, "Ada", 0, 0],
						},
					],
				}),
			);
			await waitFor(() =>
				values.some(
					(value) => (value as { name?: JsonValue } | null)?.name === "Ada",
				),
			);
			handle.unlisten();
		} finally {
			client.disconnect();
			restoreWebSocket();
		}
	});

	test("a disconnect before the schema continuation skips markSessionReady", async () => {
		installMockWebSocket();
		const client = createClient(defaultOptions);
		try {
			const connected = client.connect();
			await new Promise((r) => setTimeout(r, 0));
			mockWs.triggerOpen();
			triggerNamespaceOk(mockWs);
			triggerSchemaSync(mockWs);
			await connected;

			const internals = client as unknown as {
				_restoreStore: () => Promise<void>;
				storeImpl: { markSessionReady: () => Promise<void> };
			};
			const original = internals.storeImpl.markSessionReady.bind(
				internals.storeImpl,
			);
			let calls = 0;
			internals.storeImpl.markSessionReady = () => {
				calls++;
				return original();
			};

			const restoring = internals._restoreStore();
			const outcome = restoring.then(
				() => "resolved",
				(err: unknown) => err as { code?: string },
			);
			client.disconnect();
			expect(await outcome).toMatchObject({
				code: ErrorCodes.CLIENT_DISCONNECT,
			});
			await new Promise((r) => setTimeout(r, 0));
			expect(calls).toBe(0);
		} finally {
			client.disconnect();
			restoreWebSocket();
		}
	});

	test("setPresenceNamespace establishes a same-namespace scope once and waits for it", async () => {
		installMockWebSocket();
		const client = createClient({
			...defaultOptions,
			presenceNamespace: "public",
		});
		const connected = client.connect();
		await new Promise((r) => setTimeout(r, 0));
		mockWs.triggerOpen();
		triggerNamespaceOk(mockWs);
		triggerSchemaSync(mockWs);
		await connected;

		const first = client.setPresenceNamespace("public");
		const second = client.setPresenceNamespace("public");
		await new Promise((r) => setTimeout(r, 0));
		const setups = mockWs.sentMessages
			.map((message) => decodeSent(message) as { id: number; type: number })
			.filter(
				(message) => message.type === WireMessageType.PresenceSetNamespace,
			);
		expect(setups).toHaveLength(1);

		mockWs.triggerMessage(
			encodeToBuffer({
				type: "ok",
				id: setups[0].id,
				userId: packDocId(TEST_USER_ID),
			}),
		);
		await Promise.all([first, second]);

		await client.setPresenceNamespace("public");
		const setupCount = mockWs.sentMessages.filter((message) => {
			const msg = decodeSent(message) as { type: number };
			return msg.type === WireMessageType.PresenceSetNamespace;
		}).length;
		expect(setupCount).toBe(1);
		client.disconnect();
		restoreWebSocket();
	});

	test("concurrent same-target switches replay presence once", async () => {
		installMockWebSocket();
		const client = createClient(defaultOptions);
		try {
			const connected = client.connect();
			await new Promise((r) => setTimeout(r, 0));
			mockWs.triggerOpen();
			triggerNamespaceOk(mockWs);
			triggerSchemaSync(mockWs);
			await connected;

			const pendingPresence = client.presence.subscribe(() => {});
			await new Promise((r) => setTimeout(r, 0));
			const presenceScope = decodeSent(
				mockWs.sentMessages.at(-1) as Uint8Array,
			) as { id: number; type: number };
			mockWs.triggerMessage(
				encodeToBuffer({
					type: "ok",
					id: presenceScope.id,
					userId: packDocId(TEST_USER_ID),
				}),
			);
			await new Promise((r) => setTimeout(r, 0));
			const presenceSub = decodeSent(
				mockWs.sentMessages.at(-1) as Uint8Array,
			) as {
				id: number;
				type: number;
			};
			mockWs.triggerMessage(
				encodeToBuffer({
					type: "ok",
					id: presenceSub.id,
					users: [],
				}),
			);
			await pendingPresence;

			const marker = mockWs.sentMessages.length;
			let firstSettled = false;
			let secondSettled = false;
			const first = client.setPresenceNamespace("room");
			first.then(
				() => {
					firstSettled = true;
				},
				() => {
					firstSettled = true;
				},
			);
			const second = client.setPresenceNamespace("room");
			second.then(
				() => {
					secondSettled = true;
				},
				() => {
					secondSettled = true;
				},
			);
			await new Promise((r) => setTimeout(r, 0));
			const scope = decodeSent(mockWs.sentMessages.at(-1) as Uint8Array) as {
				id: number;
				type: number;
			};
			expect(scope.type).toBe(WireMessageType.PresenceSetNamespace);
			mockWs.triggerMessage(
				encodeToBuffer({
					type: "ok",
					id: scope.id,
					userId: packDocId(TEST_USER_ID),
				}),
			);
			await new Promise((r) => setTimeout(r, 10));

			const replays = mockWs.sentMessages
				.slice(marker)
				.map((message) => decodeSent(message) as { id: number; type: number })
				.filter(
					(message) => message.type === WireMessageType.PresenceSubscribe,
				);
			expect(replays).toHaveLength(1);
			expect(firstSettled).toBe(false);
			expect(secondSettled).toBe(false);
			mockWs.triggerMessage(
				encodeToBuffer({
					type: "ok",
					id: replays[0].id,
					users: [],
				}),
			);
			await Promise.all([first, second]);
			expect(firstSettled).toBe(true);
			expect(secondSettled).toBe(true);
		} finally {
			client.disconnect();
			restoreWebSocket();
		}
	});

	test("a rejected namespace switch restores session readiness", async () => {
		installMockWebSocket();
		const client = createClient(defaultOptions);
		const connected = client.connect();
		await new Promise((r) => setTimeout(r, 0));
		mockWs.triggerOpen();
		triggerNamespaceOk(mockWs);
		triggerSchemaSync(mockWs);
		await connected;

		// A listen whose ack crosses the switch must still register: until the
		// outcome is known its scope cannot be invalidated.
		const crossing = client.store.listen(["users", "u1"], () => {});
		await new Promise((r) => setTimeout(r, 0));
		const crossingSub = decodeSent(
			mockWs.sentMessages.at(-1) as Uint8Array,
		) as {
			id: number;
			type: number;
		};
		expect(crossingSub.type).toBe(WireMessageType.StoreSubscribe);

		// The switch gates new establishments while its outcome is unknown.
		const switching = client.setStoreNamespace("another-world");
		await new Promise((r) => setTimeout(r, 0));
		const namespace = decodeSent(mockWs.sentMessages.at(-1) as Uint8Array) as {
			id: number;
			type: number;
		};
		expect(namespace.type).toBe(WireMessageType.StoreSetNamespace);
		const gated = mockWs.sentMessages.length;
		const queued = client.store.listen(["users", "u2"], () => {});
		await new Promise((r) => setTimeout(r, 10));
		expect(mockWs.sentMessages.length).toBe(gated);

		// A rejection releases the gate without invalidating the old scope.
		mockWs.triggerMessage(
			encodeToBuffer({
				type: "error",
				id: namespace.id,
				code: "NAMESPACE_SWITCH_REJECTED",
				message: "rejected",
			}),
		);
		await expect(switching).rejects.toMatchObject({
			code: "NAMESPACE_SWITCH_REJECTED",
		});
		await new Promise((r) => setTimeout(r, 10));
		// Exactly the gated listen goes out: no stale re-subscribe, no
		// cleanup unsubscribe.
		expect(mockWs.sentMessages.length).toBe(gated + 1);
		const queuedMsg = decodeSent(mockWs.sentMessages.at(-1) as Uint8Array) as {
			id: number;
			type: number;
		};
		expect(queuedMsg.type).toBe(WireMessageType.StoreSubscribe);
		mockWs.triggerMessage(
			encodeToBuffer({ type: "ok", id: queuedMsg.id, subId: 8, value: [] }),
		);
		await queued.ready;

		// The pre-switch acknowledgement registers as-is.
		const beforeCrossing = mockWs.sentMessages.length;
		mockWs.triggerMessage(
			encodeToBuffer({
				type: "ok",
				id: crossingSub.id,
				subId: 7,
				value: [],
			}),
		);
		await new Promise((r) => setTimeout(r, 10));
		expect(mockWs.sentMessages.length).toBe(beforeCrossing);
		await crossing.ready;
		crossing.unlisten();
		queued.unlisten();
		client.disconnect();
		restoreWebSocket();
	});

	test("a fatal restore failure rejects connect and disconnects", async () => {
		installMockWebSocket();
		try {
			const client = createClient(defaultOptions);
			const errors: unknown[] = [];
			client.on("error", (err) => errors.push(err));

			const p = client.connect();
			await new Promise((r) => setTimeout(r, 0));
			mockWs.triggerOpen();
			await handshakeNamespaces(mockWs);
			mockWs.triggerMessage(
				encodeToBuffer({
					type: "SchemaSync",
					version: "1.0.0",
					tables: ["users"],
					fields: [["id"]],
					fieldFlags: [],
				}),
			);

			await expect(p).rejects.toMatchObject({ code: "INVALID_MESSAGE" });
			expect(client.status).toBe("disconnected");
			expect(
				errors.some(
					(err) => (err as { code?: string }).code === "INVALID_MESSAGE",
				),
			).toBe(true);

			// The client is not a connected-but-unsynced zombie: a new connect
			// starts a fresh attempt.
			const next = client.connect();
			next.catch(() => {});
			expect(client.status).toBe("connecting");
			client.disconnect();
		} finally {
			restoreWebSocket();
		}
	});

	test("a terminal error handler can start a replacement with connect()", async () => {
		const sockets: MockWebSocket[] = [];
		function wsFactory() {
			const ws = new MockWebSocket("");
			sockets.push(ws);
			return ws;
		}
		(globalThis as unknown as { WebSocket: unknown }).WebSocket = Object.assign(
			wsFactory,
			{ OPEN: MockWebSocket.OPEN },
		);
		try {
			const client = createClient(defaultOptions);
			let errorCalls = 0;
			let replacement: Promise<void> | null = null;
			client.on("error", () => {
				errorCalls++;
				if (replacement) return;
				replacement = client.connect();
				replacement.catch(() => {});
			});

			const first = client.connect();
			first.catch(() => {});
			await waitFor(() => sockets.length === 1);
			const firstSocket = sockets[0] as MockWebSocket;
			firstSocket.triggerOpen();
			await handshakeNamespaces(firstSocket);
			firstSocket.triggerMessage(
				encodeToBuffer({
					type: "SchemaSync",
					version: "1.0.0",
					tables: ["users"],
					fields: [["id"]],
					fieldFlags: [],
				}),
			);

			await expect(first).rejects.toMatchObject({ code: "INVALID_MESSAGE" });
			expect(errorCalls).toBe(1);
			await waitFor(() => replacement !== null);
			const retry = replacement;
			if (retry === null) throw new Error("replacement did not start");
			expect(retry).not.toBe(first);
			const early = await Promise.race([
				retry.then(
					() => "resolved",
					(err) => `rejected:${(err as { code?: string }).code ?? "unknown"}`,
				),
				new Promise<string>((resolve) =>
					setTimeout(() => resolve("pending"), 30),
				),
			]);
			expect(early).toBe("pending");

			await waitFor(() => sockets.length === 2);
			const secondSocket = sockets[1] as MockWebSocket;
			secondSocket.triggerOpen();
			await handshakeNamespaces(secondSocket);
			triggerSchemaSync(secondSocket);
			await expect(retry).resolves.toBeUndefined();
			expect(client.status).toBe("connected");
			expect(client.synced).toBe(true);
			client.disconnect();
		} finally {
			restoreWebSocket();
		}
	});

	test("invalid SchemaSync tears down immediately while presence replay is pending", async () => {
		const sockets: MockWebSocket[] = [];
		function wsFactory() {
			const ws = new MockWebSocket("");
			sockets.push(ws);
			return ws;
		}
		(globalThis as unknown as { WebSocket: unknown }).WebSocket = Object.assign(
			wsFactory,
			{ OPEN: MockWebSocket.OPEN },
		);
		const client = createClient({
			...defaultOptions,
			reconnect: true,
			reconnectDelay: 5,
		});
		try {
			const errors: unknown[] = [];
			const disconnected: string[] = [];
			client.on("error", (err) => errors.push(err));
			client.on("disconnected", (detail) => disconnected.push(detail.code));

			const initial = client.connect();
			await waitFor(() => sockets.length === 1);
			const firstSocket = sockets[0] as MockWebSocket;
			firstSocket.triggerOpen();
			await handshakeNamespaces(firstSocket);
			triggerSchemaSync(firstSocket);
			await initial;

			// Hold presence replay on the next session.
			let replayStarted = false;
			const presence = client as unknown as {
				presenceImpl: { replaySubscriptions: () => Promise<void> };
			};
			presence.presenceImpl.replaySubscriptions = () => {
				replayStarted = true;
				return new Promise<void>(() => {});
			};

			firstSocket.triggerClose(1006, "dropped");
			await waitFor(() => sockets.length === 2);
			const secondSocket = sockets[1] as MockWebSocket;
			secondSocket.triggerOpen();
			await handshakeNamespaces(secondSocket);
			await waitFor(() => replayStarted);
			expect(client.status).toBe("connected");
			expect(client.synced).toBe(false);

			secondSocket.triggerMessage(
				encodeToBuffer({
					type: "SchemaSync",
					version: "1.0.0",
					tables: ["users"],
					fields: [["id"]],
					fieldFlags: [],
				}),
			);
			await new Promise((r) => setTimeout(r, 0));

			expect(client.status).toBe("disconnected");
			expect(
				errors.some(
					(err) => (err as { code?: string }).code === "INVALID_MESSAGE",
				),
			).toBe(true);
			expect(disconnected).toContain("INVALID_MESSAGE");
			expect(secondSocket.readyState).toBe(MockWebSocket.CLOSED);
		} finally {
			client.disconnect();
			restoreWebSocket();
		}
	});

	test("utils.id() returns a valid UUIDv7 string", () => {
		const client = createClient(defaultOptions);
		const id = client.utils.id();
		expect(id).toMatch(
			/^[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/,
		);
	});

	test("client.on('error', cb) receives errors from fire-and-forget store.set", async () => {
		installMockWebSocket();
		const client = createClient(defaultOptions);
		const errors: unknown[] = [];
		client.on("error", (err) => errors.push(err));

		const p = client.connect();
		await new Promise((r) => setTimeout(r, 0));
		mockWs.triggerOpen();
		triggerNamespaceOk(mockWs);
		triggerSchemaSync(mockWs);
		await p;

		const setPromise = client.store
			.set("users.u1", { name: "Alice" })
			.catch(() => {});

		await new Promise((r) => setTimeout(r, 0));
		const lastMsg = mockWs.sentMessages[mockWs.sentMessages.length - 1];
		const decoded = decodeSent(lastMsg) as Record<string, unknown>;

		const errorResponse = encodeToBuffer({
			type: "error",
			id: decoded.id,
			code: "SCHEMA_VALIDATION_FAILED",
			message: "oops",
		});
		mockWs.triggerMessage(errorResponse);

		await setPromise;
		expect(errors.length).toBeGreaterThan(0);
		expect((errors[0] as Record<string, unknown>).code).toBe(
			"SCHEMA_VALIDATION_FAILED",
		);
		client.disconnect();
		restoreWebSocket();
	});

	test("authRefresh() dispatches AuthRefresh wire message", async () => {
		installMockWebSocket();
		const client = createClient(defaultOptions);
		const p = client.connect();
		await new Promise((r) => setTimeout(r, 0));
		mockWs.triggerOpen();
		triggerNamespaceOk(mockWs);
		triggerSchemaSync(mockWs);
		await p;

		const refreshPromise = client.authRefresh("new-jwt-token");
		const lastMsg = mockWs.sentMessages[mockWs.sentMessages.length - 1];
		const decoded = decodeSent(lastMsg) as Record<string, unknown>;
		expect(decoded.type).toBe(0x04);
		expect(decoded.token).toBe("new-jwt-token");

		mockWs.triggerMessage(encodeToBuffer({ type: "ok", id: decoded.id }));
		await refreshPromise;

		client.disconnect();
		restoreWebSocket();
	});
});
