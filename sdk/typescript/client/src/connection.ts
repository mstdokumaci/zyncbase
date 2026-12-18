// Connection Manager

import { acquireTicket, noSessionError } from "./auth.js";
import {
	ConnectionWireCodec,
	errorResponseToError,
	type OutboundRequest,
} from "./connection_wire.js";
import {
	ErrorCodes,
	reportListenerError,
	toConnectionError,
	ZyncBaseError,
} from "./errors.js";
import { PendingRequests } from "./pending_requests.js";
import { backoffDelay, RetryPolicy } from "./retry_policy.js";
import type {
	ActionForward,
	AuthConfig,
	ClientOptions,
	ConnectionStatus,
	DisconnectDetail,
	ErrorResponse,
	InboundMessage,
	LifecycleEvent,
	OkResponse,
	SchemaChangeDetail,
	SchemaSync,
	StatusDetail,
	StoreDelta,
} from "./types.js";

type EventHandler = (...args: unknown[]) => void;
type DeltaHandler = (delta: StoreDelta) => void;
type PresenceBroadcastHandler = (
	msg:
		| import("./types.js").PresenceBroadcast
		| import("./types.js").SharedStateBroadcast,
) => void;

const MAX_TIMER_DELAY_MS = 2_147_483_647;
const SERVER_DISCONNECT_CODES: Readonly<Record<string, string>> = {
	AUTH_FAILED: ErrorCodes.AUTH_FAILED,
	TOKEN_EXPIRED: ErrorCodes.TOKEN_EXPIRED,
	SESSION_CLAIMS_CHANGED: ErrorCodes.SESSION_CLAIMS_CHANGED,
	SERVER_SHUTDOWN: ErrorCodes.SERVER_SHUTDOWN,
	BACKPRESSURE_LIMIT: ErrorCodes.BACKPRESSURE_LIMIT,
	MAX_CONNECTIONS: ErrorCodes.MAX_CONNECTIONS,
};
const SOCKET_CLOSE_CODES: Readonly<Record<number, string>> = {
	4001: ErrorCodes.AUTH_FAILED,
	4002: ErrorCodes.SERVER_SHUTDOWN,
	4004: ErrorCodes.BACKPRESSURE_LIMIT,
	4005: ErrorCodes.MAX_CONNECTIONS,
	4006: ErrorCodes.TOKEN_EXPIRED,
	4007: ErrorCodes.SESSION_CLAIMS_CHANGED,
};

function serverDisconnectError(code: string, message: string): ZyncBaseError {
	return ZyncBaseError.fromServerResponse({
		code: SERVER_DISCONNECT_CODES[code] ?? ErrorCodes.INTERNAL_ERROR,
		message: message || code,
	});
}

/**
 * Absolute ws(s) URL for `url`. A browser may pass a relative URL, resolved
 * against the page; `/auth/ticket` then lives on the page's origin too.
 */
function resolveServerUrl(url: string): string {
	let resolved: URL;
	try {
		resolved = new URL(url);
	} catch {
		const page = (globalThis as { location?: { href?: string } }).location
			?.href;
		if (!page) {
			throw new TypeError(
				`ClientOptions.url must be an absolute ws:// or wss:// URL outside a browser (got "${url}")`,
			);
		}
		resolved = new URL(url, page);
	}
	if (resolved.protocol === "http:") resolved.protocol = "ws:";
	else if (resolved.protocol === "https:") resolved.protocol = "wss:";
	if (resolved.protocol !== "ws:" && resolved.protocol !== "wss:") {
		throw new TypeError(
			`ClientOptions.url must use ws:, wss:, http: or https: (got "${url}")`,
		);
	}
	return resolved.toString();
}

function cancelledAttempt(): ZyncBaseError {
	return new ZyncBaseError("Connection attempt cancelled", {
		code: ErrorCodes.CLIENT_DISCONNECT,
		category: "network",
		retryable: false,
	});
}

function socketCloseError(code: number, reason: string): ZyncBaseError {
	const errorCode = SOCKET_CLOSE_CODES[code] ?? ErrorCodes.CONNECTION_FAILED;
	return ZyncBaseError.fromServerResponse({
		code: errorCode,
		message:
			reason ||
			(errorCode === ErrorCodes.CONNECTION_FAILED
				? "Connection closed"
				: errorCode),
	});
}

type ResolvedLivenessOptions = Required<NonNullable<ClientOptions["liveness"]>>;

function resolveLivenessOptions(
	options: ClientOptions["liveness"],
): ResolvedLivenessOptions {
	const enabled = options?.enabled ?? true;
	const intervalMs = options?.intervalMs ?? 15_000;
	const timeoutMs = options?.timeoutMs ?? 10_000;
	if (options?.enabled !== undefined && typeof options.enabled !== "boolean") {
		throw new TypeError("liveness.enabled must be a boolean");
	}
	if (!Number.isSafeInteger(intervalMs) || intervalMs < 1_000) {
		throw new RangeError(
			"liveness.intervalMs must be an integer of at least 1000",
		);
	}
	if (
		!Number.isSafeInteger(timeoutMs) ||
		timeoutMs < 1 ||
		timeoutMs > MAX_TIMER_DELAY_MS
	) {
		throw new RangeError(
			"liveness.timeoutMs must be an integer from 1 to 2147483647",
		);
	}
	return { enabled, intervalMs, timeoutMs };
}

function resolveWriteTimeoutMs(value: number | undefined): number {
	const timeoutMs = value ?? 30_000;
	if (
		!Number.isSafeInteger(timeoutMs) ||
		timeoutMs < 1 ||
		timeoutMs > MAX_TIMER_DELAY_MS
	) {
		throw new RangeError(
			"writeTimeoutMs must be an integer from 1 to 2147483647",
		);
	}
	return timeoutMs;
}

const WRITE_TYPES: ReadonlySet<string> = new Set([
	"StoreSet",
	"StoreRemove",
	"StoreBatch",
]);

export class ConnectionManager {
	private readonly options: ClientOptions;
	private readonly wire = new ConnectionWireCodec();
	readonly schemaDictionary = this.wire.schema;
	private readonly retryPolicy: RetryPolicy;

	private ws: WebSocket | null = null;
	private readonly pending = new PendingRequests<
		OkResponse,
		ReturnType<ConnectionWireCodec["encode"]>["context"]
	>();
	private readonly eventListeners = new Map<LifecycleEvent, EventHandler[]>();

	private deltaHandler: DeltaHandler | null = null;
	private presenceBroadcastHandler: PresenceBroadcastHandler | null = null;
	private actionForwardHandler: ((msg: ActionForward) => void) | null = null;

	private reconnectAttempt = 0;
	private reconnectTimer: ReturnType<typeof setTimeout> | null = null;
	private intentionalDisconnect = false;
	private currentStatus: ConnectionStatus = "disconnected";
	/** True while a retryable failure is deciding/arming its retry. */
	private recoveryPending = false;
	/** Internal lifecycle listener; runs before the public disconnected event. */
	private terminalListener: ((detail: DisconnectDetail) => void) | null = null;

	/** null: no store scope (for example an action dispatcher). */
	private storeNamespace: string | null;
	private currentUserId: string | null = null;
	private presenceNamespace: string | null;
	/** The presence scope request of this socket; null until presence is first used. */
	private presenceScopePromise: Promise<void> | null = null;
	private presenceScopeReady = false;
	private presenceScopeGen = 0;
	private connectionGeneration = 0;

	private processingPromise: Promise<void> = Promise.resolve();

	private schemaSyncResolve: (() => void) | null = null;
	private schemaSyncReject: ((reason?: unknown) => void) | null = null;
	private schemaSyncPromise: Promise<void> = new Promise(() => {});

	/** Connection generation whose provider refresh is still pending. */
	private refreshGeneration: number | null = null;
	private readonly livenessEnabled: boolean;
	private readonly livenessIntervalMs: number;
	private readonly livenessTimeoutMs: number;
	private readonly writeTimeoutMs: number;
	private livenessTimer: ReturnType<typeof setTimeout> | null = null;
	private livenessPingId: number | null = null;
	private pendingDisconnectError: ZyncBaseError | null = null;
	/** Last token submitted through authRefresh; used by the next ticket when
	 * the configured auth is a static token. A tokenProvider stays authoritative. */
	private latestToken: string | null = null;
	/** True once the first ticket spent `auth.token` given next to a tokenProvider. */
	private initialTokenSpent = false;

	constructor(options: ClientOptions) {
		this.options = options;
		this.retryPolicy = new RetryPolicy(options);
		const liveness = resolveLivenessOptions(options.liveness);
		this.livenessEnabled = liveness.enabled;
		this.livenessIntervalMs = liveness.intervalMs;
		this.livenessTimeoutMs = liveness.timeoutMs;
		this.writeTimeoutMs = resolveWriteTimeoutMs(options.writeTimeoutMs);
		this.storeNamespace =
			options.storeNamespace === undefined ? "public" : options.storeNamespace;
		this.presenceNamespace =
			options.presenceNamespace === undefined
				? this.storeNamespace
				: options.presenceNamespace;
	}

	getStoreNamespace(): string | null {
		return this.storeNamespace;
	}

	/** The connection's internal `users.id`; null before the first scope ack. */
	get userId(): string | null {
		return this.currentUserId;
	}

	/** Current connection status. */
	get status(): ConnectionStatus {
		return this.currentStatus;
	}

	/** A retry is pending or being armed; a new attempt must not start. */
	get isRecovering(): boolean {
		return (
			this.recoveryPending ||
			this.reconnectTimer !== null ||
			this.currentStatus === "reconnecting"
		);
	}

	/** Internal: settle the public connect lifecycle before public callbacks. */
	onTerminalDisconnect(
		handler: (detail: DisconnectDetail) => void,
	): () => void {
		this.terminalListener = handler;
		return () => {
			if (this.terminalListener === handler) this.terminalListener = null;
		};
	}

	/** The server's schema version, or null before the first SchemaSync. */
	get schemaVersion(): string | null {
		return this.schemaDictionary.getVersion();
	}

	async setStoreNamespace(ns: string): Promise<void> {
		const ok = await this.dispatch({
			type: "StoreSetNamespace",
			namespace: ns,
		});
		this.adoptUserId(ok, "StoreSetNamespace");
		this.storeNamespace = ns;
	}

	getPresenceNamespace(): string | null {
		return this.presenceNamespace;
	}

	isPresenceScopeReady(): boolean {
		return this.presenceScopeReady;
	}

	/**
	 * Establish the presence scope in `ns`, or switch it there. Presence
	 * messages sent meanwhile wait for it.
	 */
	setPresenceNamespace(ns: string): Promise<void> {
		if (
			this.currentStatus === "connected" &&
			this.presenceScopeReady &&
			this.presenceNamespace === ns
		) {
			return Promise.resolve();
		}
		if (this.presenceScopePromise && this.presenceNamespace === ns) {
			return this.presenceScopePromise;
		}

		const gen = ++this.presenceScopeGen;
		const previousNs = this.presenceNamespace;
		const previousReady = this.presenceScopeReady;
		this.presenceScopeReady = false;
		this.presenceNamespace = ns;

		const scope: Promise<void> = this.dispatchWithRetry(
			{ type: "PresenceSetNamespace", namespace: ns },
			0,
			undefined,
			gen,
		)
			.then((ok) => {
				if (gen !== this.presenceScopeGen) {
					throw new ZyncBaseError(
						"Request was superseded by a newer operation",
						{
							code: ErrorCodes.REQUEST_SUPERSEDED,
							category: "state",
							retryable: false,
						},
					);
				}
				this.adoptUserId(ok, "PresenceSetNamespace");
				this.presenceScopeReady = true;
			})
			.catch((err: unknown) => {
				if (gen === this.presenceScopeGen) {
					if (
						err instanceof ZyncBaseError &&
						err.code === ErrorCodes.NAMESPACE_SWITCH_REJECTED
					) {
						this.presenceNamespace = previousNs;
						this.presenceScopeReady = previousReady;
					} else {
						this.presenceScopeReady = false;
					}
				}
				throw err;
			})
			.finally(() => {
				if (this.presenceScopePromise === scope) {
					this.presenceScopePromise = null;
				}
			});
		this.presenceScopePromise = scope;
		return scope;
	}

	/**
	 * Sends `msg` once the scope it needs exists. A session starts with the
	 * store scope only; the first message that needs the presence scope
	 * requests it, so a store-only app needs no presence authorization.
	 */
	private withPresenceScope<T>(
		msg: OutboundRequest,
		send: () => Promise<T>,
		target = "targetNamespace" in msg && typeof msg.targetNamespace === "string"
			? msg.targetNamespace
			: this.presenceNamespace,
	): Promise<T> {
		if (this.currentStatus !== "connected" || !this.needsPresenceScope(msg)) {
			return send();
		}
		const pending = this.presenceScopePromise;
		if (pending) {
			return pending.then(
				() => this.withPresenceScope(msg, send, target),
				(err) => {
					if (this.presenceScopeReady && this.presenceNamespace === target) {
						return this.withPresenceScope(msg, send, target);
					}
					throw err;
				},
			);
		}
		if (this.presenceNamespace !== target) {
			return Promise.reject(this.supersededError());
		}
		if (this.presenceScopeReady) return send();
		if (target === null) {
			return Promise.reject(
				new ZyncBaseError("Presence namespace is not configured", {
					code: ErrorCodes.SESSION_NOT_READY,
					category: "state",
					retryable: false,
				}),
			);
		}
		return this.setPresenceNamespace(target).then(() =>
			this.withPresenceScope(msg, send, target),
		);
	}
	private supersededError(): ZyncBaseError {
		return new ZyncBaseError("Request was superseded by a newer operation", {
			code: ErrorCodes.REQUEST_SUPERSEDED,
			category: "state",
			retryable: false,
		});
	}

	/** Presence messages, and action messages naming a presence-scoped action. */
	private needsPresenceScope(msg: OutboundRequest): boolean {
		switch (msg.type) {
			case "ActionCall":
				return this.isPresenceAction(msg.action_id);
			case "ActionRegister":
				// A pattern registration is not bound to this connection's scopes.
				return (
					msg.pattern === undefined &&
					msg.action_ids.some((id) => this.isPresenceAction(id))
				);
			default:
				return (
					msg.type.startsWith("Presence") && msg.type !== "PresenceSetNamespace"
				);
		}
	}

	private isPresenceAction(id: string | number): boolean {
		const name =
			typeof id === "number" ? this.schemaDictionary.getActionName(id) : id;
		return this.schemaDictionary.getAction(name).scope === "presence";
	}

	private adoptUserId(ok: OkResponse, request: string): void {
		if (!(ok.userId instanceof Uint8Array)) {
			throw new Error(`${request} response missing binary userId`);
		}
		this.currentUserId = this.schemaDictionary.decodeUserId(ok.userId);
	}

	/**
	 * Reports a failed attempt, then either schedules one retry or ends
	 * recovery. A retry started by scheduleReconnect swallows its own
	 * rejection, so terminal failures must reach the public waiter as an
	 * event.
	 */
	private handleAttemptFailure(error: ZyncBaseError): void {
		const attempt = this.connectionGeneration;
		const retry =
			!this.intentionalDisconnect &&
			(this.options.reconnect ?? true) &&
			error.retryable;
		const detail = retry ? null : this.terminalDetail(error);
		if (retry) {
			this.recoveryPending = true;
		} else if (detail) {
			this.recoveryPending = false;
			this.notifyTerminal(detail);
		}
		this.rejectSchemaSync(error);
		this.setStatus("disconnected", { error });
		this.emit("error", error);
		if (retry) {
			this.scheduleReconnect(error, attempt);
			this.recoveryPending = false;
		} else if (detail) {
			this.emit("disconnected", detail);
		}
	}

	private handleTicketError(err: unknown): never {
		const error = toConnectionError(err, "Ticket acquisition failed");
		this.handleAttemptFailure(error);
		throw error;
	}

	private async acquireTicket(
		serverUrl: string,
		attempt: number,
	): Promise<string> {
		let ticketResponse: Awaited<ReturnType<typeof acquireTicket>>;
		try {
			ticketResponse = await acquireTicket(serverUrl, this.ticketAuth());
		} catch (err) {
			// A cancelled attempt must not touch the state of the one after it.
			if (this.isStale(attempt)) throw cancelledAttempt();
			return this.handleTicketError(err);
		}
		if (this.isStale(attempt)) throw cancelledAttempt();
		return ticketResponse.ticket;
	}

	private ticketAuth(): AuthConfig {
		const auth = this.options.auth ?? { anonymous: true as const };
		if ("tokenProvider" in auth) {
			// The app's own token covers the first ticket; the provider mints the rest.
			const first = !this.initialTokenSpent;
			this.initialTokenSpent = true;
			return first && auth.token ? { token: auth.token } : auth;
		}
		// A manual authRefresh must survive the reconnect it may trigger.
		return this.latestToken !== null && "token" in auth
			? { token: this.latestToken }
			: auth;
	}

	/** disconnect() or a newer attempt ran while this one awaited its ticket. */
	private isStale(attempt: number): boolean {
		return this.intentionalDisconnect || attempt !== this.connectionGeneration;
	}

	private isCurrentSocket(ws: WebSocket, attempt: number): boolean {
		return this.ws === ws && attempt === this.connectionGeneration;
	}

	private terminalDetail(error: ZyncBaseError): DisconnectDetail {
		return {
			code: error.code,
			reason: error.message,
			category: error.category,
			retryable: false,
			attempt: this.reconnectAttempt,
		};
	}

	/** Settles the lifecycle before application callbacks observe the failure. */
	private notifyTerminal(detail: DisconnectDetail): void {
		this.terminalListener?.(detail);
	}

	private teardownSocket(expected?: WebSocket): void {
		if (expected !== undefined && this.ws !== expected) return;
		this.connectionGeneration++;
		this.currentUserId = null;
		if (this.ws) {
			const ws = this.ws;
			this.ws = null;
			ws.onclose = null;
			ws.onerror = null;
			ws.onmessage = null;
			ws.close();
		}
	}

	/**
	 * Terminates a live session. The connect lifecycle is settled with the
	 * cause before the socket is torn down, and public events follow teardown.
	 */
	private failSession(error: ZyncBaseError): void {
		const detail = this.terminalDetail(error);
		this.notifyTerminal(detail);
		this.stopLiveness();
		this.presenceScopePromise = null;
		this.presenceScopeReady = false;
		this.presenceScopeGen++;
		this.recoveryPending = false;
		if (this.reconnectTimer !== null) {
			clearTimeout(this.reconnectTimer);
			this.reconnectTimer = null;
		}
		this.pendingDisconnectError = null;
		this.teardownSocket();
		this.rejectSchemaSync(error);
		this.pending.rejectAll(error);
		this.setStatus("disconnected", { error });
		this.emit("disconnected", detail);
		this.emit("error", error);
	}

	private shouldReconnectAfterHandshake(err: unknown): boolean {
		return (
			!this.intentionalDisconnect &&
			(this.options.reconnect ?? true) &&
			(err instanceof ZyncBaseError ? err.retryable : true)
		);
	}

	private handleHandshakeFailure(
		err: unknown,
		reject: (reason?: unknown) => void,
		expected: WebSocket,
		attempt: number,
	): void {
		if (!this.isCurrentSocket(expected, attempt)) {
			reject(cancelledAttempt());
			return;
		}
		const wasDisconnected = this.currentStatus === "disconnected";
		const retry =
			this.reconnectTimer === null && this.shouldReconnectAfterHandshake(err);
		const terminal =
			!retry &&
			this.reconnectTimer === null &&
			!wasDisconnected &&
			!this.intentionalDisconnect;
		const detail = terminal
			? this.terminalDetail(toConnectionError(err, "Handshake failed"))
			: null;
		if (retry) {
			this.recoveryPending = true;
		} else if (detail) {
			this.recoveryPending = false;
			this.notifyTerminal(detail);
		}
		this.stopLiveness();
		this.teardownSocket(expected);
		const scheduleAttempt = this.connectionGeneration;
		this.pending.rejectAll(err);
		this.rejectSchemaSync(err);
		this.setStatus("disconnected", { error: err as ZyncBaseError });
		this.emit("error", err);
		// A failed handshake (e.g. the socket dropped while the
		// namespace messages were in flight) must keep the
		// reconnect loop alive — only an intentional disconnect
		// may end it.
		if (retry) {
			this.scheduleReconnect(err as ZyncBaseError, scheduleAttempt);
			this.recoveryPending = false;
		} else if (detail) {
			// A caller waiting on the first sync must not stay pending.
			this.emit("disconnected", detail);
		}
		reject(err);
	}

	async connect(): Promise<void> {
		// Resolved here, not at createClient, so a module-scope client with a
		// relative URL can be imported during server-side rendering.
		let serverUrl: string;
		try {
			serverUrl = resolveServerUrl(this.options.url);
		} catch (err) {
			const error = new ZyncBaseError(
				err instanceof Error ? err.message : "Invalid server URL",
				{
					code: ErrorCodes.CONNECTION_FAILED,
					category: "network",
					retryable: false,
				},
			);
			this.handleAttemptFailure(error);
			throw error;
		}
		if (this.currentStatus === "disconnected") this.reconnectAttempt = 0;
		this.recoveryPending = false;
		this.intentionalDisconnect = false;
		this.pendingDisconnectError = null;
		this.currentUserId = null;
		this.presenceScopePromise = null;
		this.presenceScopeReady = false;
		this.presenceScopeGen++;
		this.connectionGeneration++;
		const attempt = this.connectionGeneration;
		this.stopLiveness();
		this.setStatus("connecting");
		// A statusChange handler may have disconnected or restarted.
		if (this.isStale(attempt)) throw cancelledAttempt();
		this.processingPromise = Promise.resolve();
		this.resetSchemaSyncPromise();

		const ticket = await this.acquireTicket(serverUrl, attempt);
		// A microtask between the ticket check and this continuation may have
		// superseded the attempt; never open or assign a socket for it.
		if (this.isStale(attempt)) throw cancelledAttempt();

		return new Promise((resolve, reject) => {
			const url = new URL(serverUrl);
			url.searchParams.set("ticket", ticket);
			let ws: WebSocket;
			try {
				ws = new WebSocket(url.toString());
			} catch (err) {
				// A synchronous constructor failure (for example a mixed-content
				// SecurityError) has no close event, so settle it here.
				const error = toConnectionError(err, "WebSocket connection failed");
				this.handleAttemptFailure(error);
				reject(error);
				return;
			}
			ws.binaryType = "arraybuffer";
			this.ws = ws;

			const current = (): boolean => this.isCurrentSocket(ws, attempt);
			// A disconnected or superseded attempt settles its own promise and
			// closes its socket without touching the live connection.
			const abandon = (): void => {
				ws.close();
				reject(cancelledAttempt());
			};

			ws.onopen = () => {
				if (!current()) return abandon();
				this.startLiveness();
				const storeNamespace = this.storeNamespace;
				(storeNamespace === null
					? Promise.resolve()
					: this.setStoreNamespace(storeNamespace)
				)
					.then(() => {
						if (!current()) return abandon();
						this.reconnectAttempt = 0;
						this.setStatus("connected");
						// A statusChange handler may have disconnected or
						// restarted before the connected event.
						if (!current() || this.currentStatus !== "connected") {
							reject(cancelledAttempt());
							return;
						}
						this.emit("connected");
						if (!current() || this.currentStatus !== "connected") {
							reject(cancelledAttempt());
							return;
						}
						resolve();
					})
					.catch((err) => {
						if (!current()) return abandon();
						this.handleHandshakeFailure(err, reject, ws, attempt);
					});
			};

			ws.onerror = () => {
				if (!current()) return abandon();
				this.handleSocketError(reject);
			};
			ws.onclose = (event) => {
				if (!current()) return abandon();
				this.handleSocketClose(event.code, event.reason);
			};
			ws.onmessage = (event) => this.handleRawMessage(event.data);
		});
	}

	awaitSchemaSync(): Promise<void> {
		return this.schemaSyncPromise;
	}

	isSchemaReady(): boolean {
		return (
			this.currentStatus === "connected" &&
			this.schemaSyncResolve === null &&
			this.schemaDictionary.isReady()
		);
	}

	_computeBackoffDelay(attempt: number): number {
		return backoffDelay(attempt, {
			base: this.options.reconnectDelay,
			max: this.options.maxReconnectDelay,
			jitter: this.options.reconnectJitter,
		});
	}

	send(data: Uint8Array): void {
		if (!this.ws || this.ws.readyState !== WebSocket.OPEN) {
			throw new ZyncBaseError("WebSocket is not connected", {
				code: ErrorCodes.CONNECTION_FAILED,
				category: "network",
				retryable: true,
			});
		}
		this.ws.send(data as Uint8Array<ArrayBuffer>);
	}

	private startLiveness(): void {
		this.stopLiveness();
		if (this.livenessEnabled) {
			this.scheduleLivenessProbe(Math.random() * this.livenessIntervalMs);
		}
	}

	private stopLiveness(): void {
		if (this.livenessTimer !== null) clearTimeout(this.livenessTimer);
		this.livenessTimer = null;
		this.livenessPingId = null;
	}

	private scheduleLivenessProbe(delayMs: number): void {
		if (!this.livenessEnabled || !this.ws || this.intentionalDisconnect) return;
		if (this.livenessTimer !== null) clearTimeout(this.livenessTimer);

		const schedule = (remaining: number): void => {
			const waitMs = Math.min(remaining, MAX_TIMER_DELAY_MS);
			this.livenessTimer = setTimeout(() => {
				this.livenessTimer = null;
				if (remaining > waitMs) {
					schedule(remaining - waitMs);
				} else {
					this.sendLivenessPing();
				}
			}, waitMs);
		};
		schedule(delayMs);
	}

	private sendLivenessPing(): void {
		const ws = this.ws;
		if (!ws || ws.readyState !== WebSocket.OPEN || this.intentionalDisconnect)
			return;

		const id = this.pending.nextId();
		let bytes: Uint8Array;
		try {
			bytes = this.wire.encode({ type: "Ping" }, id).bytes;
		} catch (err) {
			this.emit("error", err);
			ws.close();
			return;
		}

		this.livenessPingId = id;
		try {
			this.send(bytes);
		} catch {
			ws.close();
			return;
		}

		this.livenessTimer = setTimeout(() => {
			this.livenessTimer = null;
			if (this.livenessPingId !== id) return;
			this.livenessPingId = null;
			ws.close();
		}, this.livenessTimeoutMs);
	}

	dispatch(
		msg: OutboundRequest,
		responseTableIndex?: number,
	): Promise<OkResponse> {
		return this.dispatchWithRetry(msg, 0, responseTableIndex);
	}

	/**
	 * Dispatch a request without any automatic retry. Used by action calls,
	 * which must never be retried because the first attempt may have executed.
	 */
	dispatchNoRetry(msg: OutboundRequest): Promise<OkResponse> {
		return this.withPresenceScope(msg, () => this.sendRequest(msg).result);
	}

	/**
	 * Dispatch a store write. Resolves on WriteCommitted and rejects on any
	 * failure or after `writeTimeoutMs`. Never retried: a retry could reorder
	 * it relative to later writes.
	 */
	async dispatchWrite(msg: OutboundRequest): Promise<void> {
		await this.sendRequest(msg, undefined, this.writeTimeoutMs).result;
	}

	/** Encode a one-way outbound message (ActionReply). The request id is unused. */
	encodeOutbound(msg: OutboundRequest): Uint8Array {
		return this.wire.encode(msg, 0).bytes;
	}

	private sendRequest(
		msg: OutboundRequest,
		responseTableIndex?: number,
		timeoutMs?: number,
	): {
		id: number;
		result: Promise<OkResponse>;
		debugType: string;
	} {
		const id = this.pending.nextId();
		const encoded = this.wire.encode(msg, id, responseTableIndex);

		if (this.options.debug) {
			console.log(
				`[SDK] >> ${encoded.debugMessage.type} (id=${id}):`,
				JSON.stringify(encoded.debugMessage),
			);
		}

		const result = this.pending.register(id, encoded.context, timeoutMs);
		const isNamespaceSetup =
			msg.type === "StoreSetNamespace" || msg.type === "PresenceSetNamespace";
		if (!isNamespaceSetup && this.currentStatus !== "connected") {
			// The server session does not exist yet (socket opening, namespace
			// handshake running, or reconnect pending). Sending now makes the
			// server answer SESSION_NOT_READY; surface a retryable network error
			// instead so callers retry once the session is live.
			this.pending.reject(
				id,
				new ZyncBaseError("Connection is not ready", {
					code: ErrorCodes.CONNECTION_FAILED,
					category: "network",
					retryable: true,
				}),
			);
			return { id, result, debugType: encoded.debugMessage.type };
		}
		try {
			this.send(encoded.bytes);
		} catch (err) {
			this.pending.reject(id, err);
		}

		return { id, result, debugType: encoded.debugMessage.type };
	}

	private dispatchWithRetry(
		msg: OutboundRequest,
		attempt: number,
		responseTableIndex?: number,
		expectedScopeGen?: number,
		targetNamespace?: string,
		sessionGeneration?: number,
	): Promise<OkResponse> {
		const target =
			targetNamespace ??
			("targetNamespace" in msg && typeof msg.targetNamespace === "string"
				? msg.targetNamespace
				: (this.presenceNamespace ?? undefined));
		const session =
			sessionGeneration ??
			(this.needsPresenceScope(msg) || msg.type === "PresenceSetNamespace"
				? this.connectionGeneration
				: undefined);
		if (session !== undefined && session !== this.connectionGeneration) {
			return Promise.reject(this.supersededError());
		}
		return this.withPresenceScope(
			msg,
			async () => {
				if (session !== undefined && session !== this.connectionGeneration) {
					throw this.supersededError();
				}
				const scopeGen =
					expectedScopeGen ??
					(msg.type === "PresenceSetNamespace"
						? this.presenceScopeGen
						: undefined);
				if (scopeGen !== undefined && scopeGen !== this.presenceScopeGen) {
					throw this.supersededError();
				}
				const { result, debugType } = this.sendRequest(msg, responseTableIndex);

				try {
					return await result;
				} catch (err) {
					if (this.intentionalDisconnect) throw err;
					return this.handleRetryOrThrow(
						msg,
						attempt,
						err,
						debugType,
						responseTableIndex,
						scopeGen,
						target,
						session,
					);
				}
			},
			target,
		);
	}

	private async handleRetryOrThrow(
		msg: OutboundRequest,
		attempt: number,
		err: unknown,
		debugType: string,
		responseTableIndex?: number,
		expectedScopeGen?: number,
		targetNamespace?: string,
		sessionGeneration?: number,
	): Promise<OkResponse> {
		if (
			(expectedScopeGen !== undefined &&
				expectedScopeGen !== this.presenceScopeGen) ||
			(sessionGeneration !== undefined &&
				sessionGeneration !== this.connectionGeneration) ||
			(msg.type === "PresenceSetNamespace" &&
				msg.namespace !== this.presenceNamespace)
		) {
			throw this.supersededError();
		}
		if (!this.retryPolicy.shouldRetry(err, attempt)) throw err;

		const delay = this.retryPolicy.getDelay(err, attempt);
		if (this.options.debug) {
			console.log(
				`[SDK] Retrying ${debugType} in ${delay}ms (attempt ${attempt + 1})`,
			);
		}
		await sleep(delay);
		if (this.intentionalDisconnect) throw err;
		if (
			(expectedScopeGen !== undefined &&
				expectedScopeGen !== this.presenceScopeGen) ||
			(sessionGeneration !== undefined &&
				sessionGeneration !== this.connectionGeneration) ||
			(msg.type === "PresenceSetNamespace" &&
				msg.namespace !== this.presenceNamespace)
		) {
			throw this.supersededError();
		}
		return this.dispatchWithRetry(
			msg,
			attempt + 1,
			responseTableIndex,
			expectedScopeGen,
			targetNamespace,
			sessionGeneration,
		);
	}

	authRefresh(token: string): Promise<void> {
		return this.dispatch({ type: "AuthRefresh" as const, token }).then(() => {
			// Only an accepted token becomes the reconnect credential. A failed
			// refresh leaves the previous accepted token (or none) untouched.
			this.latestToken = token;
		});
	}

	onDelta(handler: DeltaHandler): void {
		this.deltaHandler = handler;
	}

	onPresenceBroadcast(handler: PresenceBroadcastHandler): void {
		this.presenceBroadcastHandler = handler;
	}

	onActionForward(handler: (msg: ActionForward) => void): void {
		this.actionForwardHandler = handler;
	}

	disconnect(): void {
		// Already idle: no attempt, socket, or timer to cancel.
		if (
			this.currentStatus === "disconnected" &&
			this.ws === null &&
			this.reconnectTimer === null &&
			!this.recoveryPending
		) {
			return;
		}
		this.intentionalDisconnect = true;
		this.presenceScopePromise = null;
		this.presenceScopeReady = false;
		this.presenceScopeGen++;
		this.connectionGeneration++;
		this.currentUserId = null;
		this.stopLiveness();
		if (this.reconnectTimer !== null) {
			clearTimeout(this.reconnectTimer);
			this.reconnectTimer = null;
		}

		if (this.ws) {
			// A socket still connecting must not report open or error later.
			this.ws.onopen = null;
			this.ws.onerror = null;
			this.ws.onclose = null;
			this.ws.close();
			this.ws = null;
		}

		const err = new ZyncBaseError("Disconnected", {
			code: ErrorCodes.CONNECTION_FAILED,
			category: "network",
			retryable: false,
		});
		const detail = {
			code: ErrorCodes.CLIENT_DISCONNECT,
			reason: err.message,
			category: err.category,
			retryable: false,
			attempt: this.reconnectAttempt,
		} satisfies DisconnectDetail;
		this.recoveryPending = false;
		this.notifyTerminal(detail);
		this.rejectSchemaSync(err);
		this.pending.rejectAll(err);
		this.setStatus("disconnected");
		this.emit("disconnected", detail);
	}

	on(event: LifecycleEvent, handler: EventHandler): void {
		if (!this.eventListeners.has(event)) {
			this.eventListeners.set(event, []);
		}
		this.eventListeners.get(event)?.push(handler);
	}

	off(event: LifecycleEvent, handler: EventHandler): void {
		const handlers = this.eventListeners.get(event);
		if (!handlers) return;
		const index = handlers.indexOf(handler);
		if (index !== -1) handlers.splice(index, 1);
	}

	private resetSchemaSyncPromise(): void {
		this.schemaSyncPromise = new Promise<void>((resolve, reject) => {
			this.schemaSyncResolve = resolve;
			this.schemaSyncReject = reject;
		});
		this.schemaSyncPromise.catch(() => {});
	}

	private handleSocketError(reject: (reason?: unknown) => void): void {
		const err = new ZyncBaseError("WebSocket error", {
			code: ErrorCodes.CONNECTION_FAILED,
			category: "network",
			retryable: true,
		});
		this.rejectSchemaSync(err);
		this.emit("error", err);
		reject(err);
	}

	private handleSocketClose(code: number, reason: string): void {
		this.connectionGeneration++;
		const attempt = this.connectionGeneration;
		this.currentUserId = null;
		this.stopLiveness();
		const closeError = socketCloseError(code, reason);
		const messageError = this.pendingDisconnectError;
		const err =
			closeError.code === ErrorCodes.CONNECTION_FAILED
				? (messageError ?? closeError)
				: messageError?.code === closeError.code
					? messageError
					: closeError;
		this.pendingDisconnectError = null;
		// A tokenProvider can mint a fresh token, so an expired session reconnects.
		if (
			err.code === ErrorCodes.TOKEN_EXPIRED &&
			this.options.auth !== undefined &&
			"tokenProvider" in this.options.auth
		) {
			err.retryable = true;
		}
		const willRetry = this.willRetryAfter(err);
		const detail = this.disconnectDetail(err, willRetry);
		if (willRetry) {
			this.recoveryPending = true;
		} else {
			this.recoveryPending = false;
			this.notifyTerminal(detail);
		}
		this.rejectSchemaSync(err);
		this.pending.rejectAll(err);

		// Established connections and terminal closes surface a `disconnected`
		// event; a failed reconnect attempt that will simply be retried does not.
		if (this.currentStatus === "connected" || !willRetry) {
			this.setStatus("disconnected", { error: err });
			this.emit("disconnected", detail);
		}
		if (willRetry) {
			this.scheduleReconnect(err, attempt);
			this.recoveryPending = false;
			return;
		}
		this.emit("error", err);
	}

	private willRetryAfter(err: ZyncBaseError): boolean {
		return (
			!this.intentionalDisconnect &&
			err.retryable &&
			(this.options.reconnect ?? true) &&
			this.reconnectAttempt < (this.options.maxReconnectAttempts ?? Infinity)
		);
	}

	private disconnectDetail(
		err: ZyncBaseError,
		willRetry: boolean,
	): DisconnectDetail {
		const attemptsExhausted =
			err.retryable &&
			(this.options.reconnect ?? true) &&
			this.reconnectAttempt >= (this.options.maxReconnectAttempts ?? Infinity);
		return {
			code: attemptsExhausted ? ErrorCodes.RETRIES_EXHAUSTED : err.code,
			reason: err.message,
			category: err.category,
			retryable: willRetry,
			attempt: this.reconnectAttempt,
		};
	}

	private scheduleReconnect(
		error: ZyncBaseError | undefined,
		attempt: number,
	): void {
		// The failed attempt may have been replaced by a public callback.
		if (this.isStale(attempt)) return;
		const maxAttempts = this.options.maxReconnectAttempts ?? Infinity;
		if (this.reconnectAttempt >= maxAttempts) {
			const detail = {
				code: ErrorCodes.RETRIES_EXHAUSTED,
				reason: error?.message ?? "Retries exhausted",
				category: error?.category ?? "network",
				retryable: false,
				attempt: this.reconnectAttempt,
			} satisfies DisconnectDetail;
			this.recoveryPending = false;
			this.notifyTerminal(detail);
			this.setStatus("disconnected", { error });
			if (this.isStale(attempt)) return;
			this.emit("disconnected", detail);
			return;
		}

		const delay = this._computeBackoffDelay(this.reconnectAttempt);
		this.reconnectAttempt++;

		// Overlapping failure paths can both request a reconnect; keep one timer.
		if (this.reconnectTimer !== null) clearTimeout(this.reconnectTimer);

		this.setStatus("reconnecting", {
			retryCount: this.reconnectAttempt,
			retryIn: delay,
			error,
		});
		if (this.isStale(attempt)) return;
		this.emit("reconnecting", this.reconnectAttempt, delay);
		// statusChange or reconnecting handlers may have disconnected/restarted.
		if (this.isStale(attempt)) return;

		this.reconnectTimer = setTimeout(() => {
			this.reconnectTimer = null;
			if (this.isStale(attempt)) return;
			this.connect().catch(() => {});
		}, delay);
	}

	private emit(event: LifecycleEvent, ...args: unknown[]): void {
		const handlers = this.eventListeners.get(event);
		if (!handlers) return;
		// Snapshot: a handler may unsubscribe itself (or others) mid-emission.
		for (const handler of [...handlers]) {
			try {
				handler(...args);
			} catch (err) {
				reportListenerError(event, err);
			}
		}
	}

	private setStatus(
		status: ConnectionStatus,
		detail?: Partial<StatusDetail>,
	): void {
		const previousStatus = this.currentStatus;
		this.currentStatus = status;

		const fullDetail: StatusDetail = {
			previousStatus,
			retryCount: detail?.retryCount ?? this.reconnectAttempt,
			retryIn: detail?.retryIn ?? null,
			error: detail?.error,
		};

		this.emit("statusChange", status, fullDetail);
	}

	private handleRawMessage(data: ArrayBuffer | Uint8Array): void {
		this.processingPromise = this.processingPromise
			.then(() => this.processInbound(data))
			.catch((err) => {
				if (this.options.debug) {
					console.error("[SDK] Error processing inbound message:", err);
				}
			});
	}

	private async processInbound(data: ArrayBuffer | Uint8Array): Promise<void> {
		const arr = data instanceof ArrayBuffer ? new Uint8Array(data) : data;
		// A public callback during one message may replace the session; the
		// rest of the old frame must not reach the new one.
		const generation = this.connectionGeneration;
		try {
			// A frame may carry one or more complete messages (the server
			// concatenates per-connection deltas); dispatch each in order.
			for (const msg of this.wire.decodeMulti(arr)) {
				if (generation !== this.connectionGeneration) return;
				const pending = this.dispatchInbound(msg);
				if (pending) await pending;
			}
		} catch (err) {
			if (this.options.debug) {
				console.error("[SDK] Error processing inbound frame:", err);
			}
		}
	}

	private dispatchInbound(msg: InboundMessage): Promise<void> | undefined {
		const id = "id" in msg ? msg.id : "push";
		if (this.options.debug) {
			console.log(`[SDK] << ${msg.type} (id=${id}):`, JSON.stringify(msg));
		}

		switch (msg.type) {
			case "SchemaSync":
				return this.handleSchemaSync(msg);
			case "ok":
				if (this.handleOkResponse(msg)) return;
				break;
			case "error":
				if (this.handleErrorResponse(msg)) return;
				if (msg.code === ErrorCodes.TOKEN_EXPIRED) {
					this.handleTokenExpired();
				}
				break;
			case "ServerDisconnect":
				this.pendingDisconnectError = serverDisconnectError(
					msg.code,
					msg.message,
				);
				break;
			case "StoreDelta":
				this.handleDeltaPush(msg);
				break;
			case "WriteCommitted":
				// Before resolve: liveness only re-arms for ids still pending.
				this.noteCorrelatedResponse(msg.id);
				this.pending.resolve(msg.id, { type: "ok", id: msg.id });
				break;
			case "WriteError":
				this.noteCorrelatedResponse(msg.id);
				this.pending.reject(
					msg.id,
					ZyncBaseError.fromServerResponse({
						code: msg.code,
						message: msg.message,
						details: {
							// WriteError is always the writer phase; the wire omits it.
							phase: "write",
							...(msg.batchIndex !== undefined
								? { batchIndex: msg.batchIndex }
								: {}),
						},
					}),
				);
				break;
			case "PresenceBroadcast":
			case "SharedStateBroadcast":
				this.presenceBroadcastHandler?.(msg);
				break;
			case "ActionForward":
				this.actionForwardHandler?.(msg);
				break;
		}
	}

	private handleOkResponse(ok: OkResponse): boolean {
		if (this.livenessPingId === ok.id) {
			this.noteCorrelatedResponse(ok.id);
			return true;
		}
		const context = this.pending.context(ok.id);
		if (!context) return false;
		this.noteCorrelatedResponse(ok.id);

		try {
			this.pending.resolve(ok.id, this.wire.decodeOkResponse(ok, context));
		} catch (err) {
			this.pending.reject(ok.id, err);
		}
		return false;
	}

	private handleErrorResponse(err: ErrorResponse): boolean {
		if (err.id === undefined) return false;
		if (this.livenessPingId === err.id) {
			this.noteCorrelatedResponse(err.id);
			return true;
		}
		const error = errorResponseToError(err);
		const context = this.pending.context(err.id);
		if (context && WRITE_TYPES.has(context.type)) {
			// The server refused the write before it reached the writer.
			error.details = { ...error.details, phase: "accept" };
		}
		if (this.pending.reject(err.id, error)) {
			this.noteCorrelatedResponse(err.id);
		}
		return false;
	}

	private noteCorrelatedResponse(id: number): boolean {
		const isPingResponse = this.livenessPingId === id;
		if (!isPingResponse && this.pending.context(id) === undefined) return false;
		if (!this.livenessEnabled) return isPingResponse;
		if (this.livenessTimer !== null) clearTimeout(this.livenessTimer);
		this.livenessTimer = null;
		this.livenessPingId = null;
		this.scheduleLivenessProbe(this.livenessIntervalMs);
		return isPingResponse;
	}

	private async handleSchemaSync(msg: SchemaSync): Promise<void> {
		let schemaChange: SchemaChangeDetail | null;
		const attempt = this.connectionGeneration;
		try {
			schemaChange = await this.wire.applySchemaSync(msg);
		} catch (err) {
			const error =
				err instanceof ZyncBaseError
					? err
					: new ZyncBaseError(
							err instanceof Error ? err.message : "Invalid SchemaSync payload",
							{
								code: ErrorCodes.INVALID_MESSAGE,
								category: "validation",
								retryable: false,
							},
						);
			// A schema the client cannot apply is terminal for the session that
			// sent it; never tear down a replacement that started meanwhile.
			if (attempt === this.connectionGeneration) this.failSession(error);
			throw error;
		}

		if (attempt !== this.connectionGeneration) return;
		if (schemaChange) {
			this.emit("schemaChange", schemaChange);
		}
		// A schemaChange handler may have replaced the session.
		if (attempt !== this.connectionGeneration) return;
		this.resolveSchemaSync();
	}

	private handleDeltaPush(delta: StoreDelta): void {
		this.deltaHandler?.(delta);
	}

	private handleTokenExpired(): void {
		const auth = this.options.auth;
		if (auth && "tokenProvider" in auth) {
			const generation = this.connectionGeneration;
			// A refresh still pending for a replaced connection must not block this one.
			if (this.refreshGeneration === generation) return;
			this.refreshGeneration = generation;
			// Called in a continuation so a synchronous throw still reaches the cleanup.
			void Promise.resolve()
				.then(() => auth.tokenProvider())
				.then((newToken) => {
					// A superseded connection's result is discarded.
					if (generation !== this.connectionGeneration) return;
					if (newToken) return this.authRefresh(newToken);
					// Signed out: end now instead of waiting out the grace window.
					this.failSession(noSessionError());
				})
				.catch((err) => {
					if (this.options.debug) {
						console.error("[SDK] Auto-refresh failed:", err);
					}
					if (generation === this.connectionGeneration) {
						this.emit("tokenExpired");
					}
				})
				.finally(() => {
					// Only the refresh that owns the latch may release it.
					if (this.refreshGeneration === generation) {
						this.refreshGeneration = null;
					}
				});
		} else {
			this.emit("tokenExpired");
		}
	}

	private resolveSchemaSync(): void {
		if (!this.schemaSyncResolve) return;
		this.schemaSyncResolve();
		this.schemaSyncResolve = null;
		this.schemaSyncReject = null;
	}

	private rejectSchemaSync(reason: unknown): void {
		if (!this.schemaSyncReject) return;
		this.schemaSyncReject(reason);
		this.schemaSyncResolve = null;
		this.schemaSyncReject = null;
	}
}

function sleep(ms: number): Promise<void> {
	return new Promise((resolve) => setTimeout(resolve, ms));
}
