import { decode, encode } from "@msgpack/msgpack";
import { ConnectionManager } from "./connection";
import { WireMessageType } from "./connection_wire";
import { packDocId } from "./doc_id";
import type { AuthConfig, ClientOptions } from "./types";

/** Positional request fields after `[type, id]`, for outbound test assertions. */
const SENT_FIELD_NAMES: Record<number, string[]> = {
	[WireMessageType.Ping]: [],
	[WireMessageType.AuthRefresh]: ["token"],
	[WireMessageType.StoreSetNamespace]: ["namespace"],
	[WireMessageType.StoreSet]: ["path", "value", "if"],
	[WireMessageType.StoreRemove]: ["path", "if"],
	[WireMessageType.StoreBatch]: ["ops"],
	[WireMessageType.StoreQuery]: [
		"table_index",
		"conditions",
		"orConditions",
		"orderBy",
		"limit",
		"after",
	],
	[WireMessageType.StoreSubscribe]: [
		"table_index",
		"conditions",
		"orConditions",
		"orderBy",
		"limit",
		"after",
	],
	[WireMessageType.StoreUnsubscribe]: ["subId"],
	[WireMessageType.StoreLoadMore]: ["subId", "nextCursor"],
	[WireMessageType.PresenceSetNamespace]: ["namespace"],
	[WireMessageType.PresenceSet]: ["data"],
	[WireMessageType.PresenceSetShared]: ["data"],
	[WireMessageType.PresenceSubscribe]: [],
	[WireMessageType.PresenceUnsubscribe]: ["subId"],
	[WireMessageType.PresenceSubscribeShared]: [],
	[WireMessageType.PresenceUnsubscribeShared]: ["subId"],
	[WireMessageType.PresenceRemove]: [],
	[WireMessageType.ActionCall]: ["action_id", "timeoutMs", "params"],
	[WireMessageType.ActionReply]: ["execId", "ok", "payload"],
	[WireMessageType.ActionRegister]: ["action_ids", "pattern"],
	[WireMessageType.ActionUnregister]: ["action_ids"],
};

/** Decodes a sent request tuple into `{type, id, ...named fields}` for assertions. */
export function decodeSent(bytes: Uint8Array): Record<string, unknown> {
	const raw = decode(bytes) as unknown[];
	const type = raw[0] as number;
	const out: Record<string, unknown> = { type, id: raw[1] };
	const names = SENT_FIELD_NAMES[type] ?? [];
	for (let i = 0; i < names.length; i++) out[names[i]] = raw[i + 2];
	return out;
}

/**
 * Encode a message to an exact-size ArrayBuffer. Logical message type names
 * (e.g. "ok", "StoreDelta") are translated to their numeric wire IDs so test
 * helpers can keep speaking the SDK's logical vocabulary.
 */
export function encodeToBuffer(msg: unknown): ArrayBuffer {
	const encoded = encode(toWireMessage(msg));
	return encoded.buffer.slice(
		encoded.byteOffset,
		encoded.byteOffset + encoded.byteLength,
	) as ArrayBuffer;
}

function toWireMessage(msg: unknown): unknown {
	if (!msg || typeof msg !== "object" || Array.isArray(msg)) return msg;
	const type = (msg as { type?: unknown }).type;
	if (type === "StoreDelta") return encodeStoreDeltaForTest(msg);
	if (type === "WriteCommitted") {
		return [WireMessageType.WriteCommitted, (msg as { id: number }).id];
	}
	if (type === "WriteError") {
		const err = msg as {
			id: number;
			code: string;
			message: string;
			batchIndex?: number;
		};
		return [
			WireMessageType.WriteError,
			err.id,
			err.code,
			err.message,
			err.batchIndex ?? null,
		];
	}
	if (typeof type !== "string" || !Object.hasOwn(WireMessageType, type)) {
		return msg;
	}
	return {
		...(msg as Record<string, unknown>),
		type: WireMessageType[type as keyof typeof WireMessageType],
	};
}

function encodeStoreDeltaForTest(msg: object): unknown[] {
	const delta = msg as {
		subId: number;
		ops: Array<{ op: "set" | "remove"; path: unknown[]; value?: unknown }>;
	};
	const op = delta.ops[0];
	if (!op || delta.ops.length !== 1 || op.path.length !== 2) {
		throw new Error("StoreDelta wire test helper requires one record op");
	}
	return [
		WireMessageType.StoreDelta,
		delta.subId,
		op.op === "set" ? 0 : 1,
		op.path[0],
		op.op === "set" ? op.value : op.path[1],
	];
}

/** Mock WebSocket that captures the URL for ticket assertion. */
export class MockWebSocket {
	static OPEN = 1;
	static CLOSING = 2;
	static CLOSED = 3;

	readyState = MockWebSocket.OPEN;
	binaryType: string = "";
	sentMessages: Uint8Array[] = [];
	url: string;

	onopen: ((event: Record<string, unknown>) => void) | null = null;
	onclose: ((event: Record<string, unknown>) => void) | null = null;
	onerror: ((event: Record<string, unknown>) => void) | null = null;
	onmessage: ((event: Record<string, unknown>) => void) | null = null;

	constructor(url = "") {
		this.url = url;
	}

	send(data: Uint8Array | ArrayBuffer) {
		const bytes = data instanceof ArrayBuffer ? new Uint8Array(data) : data;
		this.sentMessages.push(bytes);
	}

	close() {
		this.readyState = MockWebSocket.CLOSED;
	}

	triggerOpen() {
		this.readyState = MockWebSocket.OPEN;
		this.onopen?.({});
	}

	triggerMessage(data: ArrayBuffer) {
		this.onmessage?.({ data });
	}

	triggerClose(code = 1000, reason = "") {
		this.readyState = MockWebSocket.CLOSED;
		this.onclose?.({ code, reason });
	}

	triggerError() {
		this.onerror?.({});
	}
}

/** MockWebSocket that auto-triggers open and auto-responds to StoreSetNamespace (id=1). */
export class AutoMockWebSocket {
	static readonly OPEN = 1;
	static readonly CLOSED = 3;

	binaryType: string = "arraybuffer";
	readyState: number = 1;
	sentMessages: Uint8Array[] = [];
	url: string;

	onopen: (() => void) | null = null;
	onclose: ((event: unknown) => void) | null = null;
	onerror: ((event: unknown) => void) | null = null;
	onmessage: ((event: unknown) => void) | null = null;

	constructor(url: string) {
		this.url = url;
		Promise.resolve().then(() => {
			if (this.onopen) this.onopen();
			this._autoRespondOk(1);
		});
	}

	private _autoRespondOk(id: number): void {
		const buf = encodeToBuffer({ type: "ok", id, userId: testUserId() });
		if (this.onmessage) {
			this.onmessage({ data: buf });
		}
	}

	send(data: ArrayBuffer | Uint8Array): void {
		const bytes = data instanceof ArrayBuffer ? new Uint8Array(data) : data;
		this.sentMessages.push(bytes);
	}

	close(): void {
		this.readyState = 3;
	}
}

const originalWebSocket = globalThis.WebSocket;
const originalFetch = globalThis.fetch;

/** Patch global WebSocket to return the given mock instance. */
export function installMockWs(mockWs: MockWebSocket) {
	function wsFactory(url: string) {
		mockWs.url = url;
		return mockWs;
	}
	(globalThis as Record<string, unknown>).WebSocket = Object.assign(wsFactory, {
		OPEN: MockWebSocket.OPEN,
	});
}

/** Patch global WebSocket to use the AutoMockWebSocket class. */
export function installAutoMockWs() {
	(globalThis as Record<string, unknown>).WebSocket = AutoMockWebSocket;
}

/** Restore the original WebSocket. */
export function restoreWebSocket() {
	(globalThis as Record<string, unknown>).WebSocket = originalWebSocket;
}

export interface FetchTicketOptions {
	ticket?: string;
	expiresAt?: number;
	status?: number;
	body?: Record<string, unknown> | string;
	/** Observe each ticket request (for example its Authorization header). */
	onRequest?: (init: RequestInit) => void;
}

/** Install a mock fetch that responds to POST /auth/ticket. */
export function installMockFetchTicket(options: FetchTicketOptions = {}) {
	const ticket = options.ticket ?? "zyc_tk_test_ticket_123";
	const expiresAt = options.expiresAt ?? Math.floor(Date.now() / 1000) + 60;
	const status = options.status ?? 200;
	const body = options.body ?? JSON.stringify({ ticket, expiresAt });

	(globalThis as Record<string, unknown>).fetch = async (
		input: RequestInfo | URL,
		init?: RequestInit,
	) => {
		const url = typeof input === "string" ? input : input.toString();
		if (url.endsWith("/auth/ticket") && init?.method === "POST") {
			options.onRequest?.(init);
			return new Response(body, {
				status,
				headers: { "Content-Type": "application/json" },
			});
		}
		return originalFetch(input, init);
	};
}

/** Restore the original fetch. */
export function restoreFetch() {
	(globalThis as Record<string, unknown>).fetch = originalFetch;
}

/** Default options for test managers. */
export const defaultOptions: ClientOptions = {
	url: "ws://localhost:3000",
	auth: { anonymous: true } as AuthConfig,
	reconnect: false,
	liveness: { enabled: false },
};

/** Create a manager with a patched mock WebSocket and pre-seeded schema. */
export function makeManager(options?: Partial<ClientOptions>): {
	manager: ConnectionManager;
	mockWs: MockWebSocket;
} {
	const mockWs = new MockWebSocket("");
	installMockWs(mockWs);
	installMockFetchTicket();
	const opts: ClientOptions = { ...defaultOptions, ...options };
	const manager = new ConnectionManager(opts);
	manager.schemaDictionary.processSchemaSync({
		version: "1.0.0",
		tables: ["a", "users", "tasks"],
		fields: [
			["b", "c"],
			["name", "age"],
			["title", "meta"],
		],
		fieldFlags: [
			[0b00, 0b00],
			[0b00, 0b00],
			[0b00, 0b00],
		],
	});
	return { manager, mockWs };
}

/** The internal user id every mocked namespace ack carries. */
export const TEST_USER_ID = "019c1e50-7d11-7000-8000-000000000001";

function testUserId(): Uint8Array {
	return packDocId(TEST_USER_ID);
}

/** Trigger the ok response for the initial StoreSetNamespace (id=1). */
export function triggerNamespaceOk(mockWs: MockWebSocket) {
	mockWs.triggerMessage(
		encodeToBuffer({ type: "ok", id: 1, userId: testUserId() }),
	);
}

/** Full connect flow: acquire ticket + open + namespace ok. */
export async function connectManager(
	manager: ConnectionManager,
	mockWs: MockWebSocket,
): Promise<void> {
	const p = manager.connect();
	await new Promise((r) => setTimeout(r, 0));
	mockWs.triggerOpen();
	triggerNamespaceOk(mockWs);
	await p;
}

/** Trigger a SchemaSync message with a default schema. */
export function triggerSchemaSync(mockWs: MockWebSocket) {
	mockWs.triggerMessage(
		encodeToBuffer({
			type: "SchemaSync",
			version: "1.0.0",
			tables: ["users"],
			fields: [["id", "namespace_id", "name", "created_at", "updated_at"]],
			fieldFlags: [[0b11, 0b01, 0b00, 0b01, 0b01]],
		}),
	);
}
