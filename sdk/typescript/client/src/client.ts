// ZyncBaseClient and createClient factory

import { ActionsImpl } from "./actions.js";
import { clearAnonymousSubject } from "./anonymous.js";
import { ConnectionManager } from "./connection.js";
import {
	ErrorCodes,
	reportListenerError,
	toZyncError,
	ZyncBaseError,
} from "./errors.js";
import { PresenceImpl } from "./presence.js";
import { backoffDelay } from "./retry_policy.js";
import { StoreImpl } from "./store.js";
import { SubscriptionTracker } from "./subscriptions.js";
import type {
	Actions,
	ClientEvents,
	ClientOptions,
	ConnectionStatus,
	ConnectOptions,
	JsonValue,
	LifecycleEvent,
	Presence,
	SchemaLike,
	Store,
	StoreSubscribe,
	SyncStatus,
} from "./types.js";
import { generateUUIDv7 } from "./uuid.js";

/** Events the client emits itself rather than forwarding from the connection. */
type LocalEvent = "synced" | "reconnected" | "syncStatus";

/** Rethrow a retryable replay failure so the restore runs again; others were already emitted. */
function throwIfRetryable(
	result: PromiseSettledResult<void>,
	message: string,
): void {
	if (result.status !== "rejected") return;
	const error = toZyncError(result.reason, message, false);
	if (error.retryable) throw error;
}

function isLocalEvent(event: string): event is LocalEvent {
	return (
		event === "synced" || event === "reconnected" || event === "syncStatus"
	);
}

interface ConnectLifecycle {
	promise: Promise<void>;
	succeed: () => void;
	offTerminal: () => void;
	fail: (reason: unknown) => void;
	settled: boolean;
}

export class ZyncBaseClient<
	S extends object = SchemaLike,
	A = never,
	P = never,
> {
	readonly store: Store<S>;
	readonly presence: Presence<P>;
	readonly actions: Actions<A>;
	readonly utils: { id: () => string };

	private readonly conn: ConnectionManager;
	private readonly tracker: SubscriptionTracker;
	private readonly presenceImpl: PresenceImpl;
	private readonly actionsImpl: ActionsImpl;
	private readonly storeImpl: StoreImpl;
	/** Error callbacks registered via client.on('error', cb). */
	private readonly errorCallbacks: Array<(err: ZyncBaseError) => void> = [];
	/** Forwards restore failures to the error callbacks. */
	private readonly emitError: (err: ZyncBaseError) => void;
	/** Locally emitted events (`LocalEvent`) — no connection-layer source. */
	private readonly localListeners = new Map<
		string,
		Array<(...args: unknown[]) => void>
	>();
	/** Whether a connection existed earlier in this process. */
	private hasConnectedOnce = false;
	/** Whether replay finished for the current connection. */
	private restoreComplete = false;
	/** Increments on each connection so obsolete restores cannot complete. */
	private restoreGeneration = 0;
	private presenceSwitchGeneration = 0;
	private presenceSwitchInFlight: {
		namespace: string;
		promise: Promise<void>;
	} | null = null;
	/** Last `syncStatus` emitted; transitions that change neither field are dropped. */
	private lastSyncStatus: SyncStatus = {
		status: "disconnected",
		synced: false,
	};
	/** Backoff state for retrying a failed restore. */
	private restoreAttempt = 0;
	private restoreTimer: ReturnType<typeof setTimeout> | null = null;
	/** The single public connect lifecycle, shared by every caller. */
	private connectLifecycle: ConnectLifecycle | null = null;

	constructor(options: ClientOptions) {
		this.conn = new ConnectionManager(options);
		this.tracker = new SubscriptionTracker();
		if (options.debug) this.tracker.setDebug(true);

		// Wire the delta handler: tracker dispatches StoreDelta messages
		this.conn.onDelta((delta) => {
			this.tracker.dispatch(delta);
		});

		// emitError is passed to StoreImpl for fire-and-forget error propagation.
		// It forwards to any callbacks registered via client.on('error', cb).
		const emitError = (err: ZyncBaseError) => {
			for (const cb of this.errorCallbacks) {
				try {
					cb(err);
				} catch (handlerErr) {
					reportListenerError("error", handlerErr);
				}
			}
		};
		this.emitError = emitError;

		this.storeImpl = new StoreImpl(this.conn, this.tracker, emitError);
		// Typed facade: the runtime implementation is dynamically shaped.
		this.store = this.storeImpl as unknown as Store<S>;
		this.presenceImpl = new PresenceImpl(this.conn, emitError);
		this.presence = this.presenceImpl as unknown as Presence<P>;
		this.actionsImpl = new ActionsImpl(this.conn, emitError);
		this.actions = this.actionsImpl as unknown as Actions<A>;

		this.utils = { id: generateUUIDv7 };

		// Readiness must drop before a replacement session's `connected`
		// callbacks run; statusChange is emitted before the connected event.
		this.conn.on("statusChange", (status) => {
			if (status === "connected") {
				if (this.restoreTimer !== null) {
					clearTimeout(this.restoreTimer);
					this.restoreTimer = null;
				}
				this.restoreAttempt = 0;
				this.restoreGeneration++;
				this.restoreComplete = false;
			}
			this.emitSyncStatus();
		});
		// On connect/reconnect: restore everything, then emit `synced`.
		this.conn.on("connected", () => {
			if (this.conn.status !== "connected") return;
			if (this.hasConnectedOnce) {
				queueMicrotask(() => this.emitLocal("reconnected"));
			}
			this.hasConnectedOnce = true;
			this.scheduleRestore();
		});
	}

	/** Current connection status, readable synchronously at any time. */
	get status(): ConnectionStatus {
		return this.conn.status;
	}

	/**
	 * Whether subscriptions and registrations are restored for the current
	 * connection, readable synchronously at any time.
	 */
	get synced(): boolean {
		return this.restoreComplete && this.conn.status === "connected";
	}

	/**
	 * `{ status, synced }` as last emitted by `syncStatus`. The object is
	 * replaced only when a field changes, so it can be compared by reference.
	 */
	get syncStatus(): SyncStatus {
		return this.lastSyncStatus;
	}

	/**
	 * The server's schema version (`schema.json` `version`) from the latest
	 * SchemaSync, or null before the first connection.
	 */
	get schemaVersion(): string | null {
		return this.conn.schemaVersion;
	}

	/** The presence namespace configured for this connection. */
	get presenceNamespace(): string | null {
		return this.conn.getPresenceNamespace();
	}

	/**
	 * Connect to the server. The promise resolves at `synced`, once replay has
	 * restored subscriptions and registrations. It rejects when recovery can no
	 * longer complete: a non-retryable handshake failure or a terminal
	 * disconnect (non-retryable) before the first `synced`. With `timeoutMs`
	 * or `signal`, giving up also disconnects, so no retry continues behind it.
	 *
	 * Connect is single-flight: a call while an attempt is in flight joins it,
	 * and a call while synced resolves immediately. Call `disconnect()` first
	 * to force a fresh session.
	 */
	connect(options: ConnectOptions = {}): Promise<void> {
		const { timeoutMs, signal } = options;
		if (
			timeoutMs !== undefined &&
			!(Number.isFinite(timeoutMs) && timeoutMs > 0)
		) {
			return Promise.reject(
				new RangeError("connect: timeoutMs must be a positive number"),
			);
		}
		if (signal?.aborted) return Promise.reject(signal.reason);
		if (this.synced) return Promise.resolve();

		const lifecycle = this.connectLifecycle ?? this.openConnectLifecycle();
		return this.waitForConnect(lifecycle, timeoutMs, signal);
	}

	/**
	 * One public lifecycle per connect phase. It survives internal retries and
	 * settles only on `synced` or a terminal disconnect.
	 */
	private openConnectLifecycle(): ConnectLifecycle {
		if (this.connectLifecycle) return this.connectLifecycle;

		let resolve!: () => void;
		let reject!: (reason: unknown) => void;
		const promise = new Promise<void>((res, rej) => {
			resolve = res;
			reject = rej;
		});

		let lifecycle: ConnectLifecycle | null = null;
		const finish = (action: () => void): void => {
			if (lifecycle === null || this.connectLifecycle !== lifecycle) return;
			lifecycle.settled = true;
			lifecycle.offTerminal();
			this.connectLifecycle = null;
			action();
		};
		const succeed = (): void => finish(resolve);
		const fail = (reason: unknown): void => finish(() => reject(reason));
		const offTerminal = this.conn.onTerminalDisconnect((detail) => {
			fail(
				ZyncBaseError.fromServerResponse({
					code: detail.code,
					message: detail.reason,
				}),
			);
		});
		lifecycle = { promise, succeed, offTerminal, fail, settled: false };
		this.connectLifecycle = lifecycle;

		if (this.conn.status === "disconnected" && !this.conn.isRecovering) {
			// The public promise is event-driven. This catch is only a fallback
			// for an attempt failure that emitted no terminal event.
			void this.conn.connect().catch((err: unknown) => {
				if (this.conn.status !== "disconnected") return;
				finish(() => reject(err));
			});
		}
		return lifecycle;
	}

	private waitForConnect(
		lifecycle: ConnectLifecycle,
		timeoutMs: number | undefined,
		signal: AbortSignal | undefined,
	): Promise<void> {
		const { promise } = lifecycle;
		if (timeoutMs === undefined && signal === undefined) return promise;
		return new Promise<void>((resolve, reject) => {
			let settled = false;
			let timer: ReturnType<typeof setTimeout> | undefined;
			const settle = (action: () => void): void => {
				if (settled) return;
				settled = true;
				clearTimeout(timer);
				signal?.removeEventListener("abort", onAbort);
				action();
			};
			// Settle this wrapper before disconnect() emits CLIENT_DISCONNECT,
			// so the caller sees the timeout or abort reason instead. Once the
			// lifecycle has settled, let its promise deliver the outcome.
			const giveUp = (reason: unknown): void => {
				if (lifecycle.settled) return;
				settle(() => {
					this.disconnect();
					reject(reason);
				});
			};
			const onAbort = (): void => giveUp(signal?.reason);
			promise.then(
				() => settle(resolve),
				(err) => settle(() => reject(err)),
			);
			signal?.addEventListener("abort", onAbort, { once: true });
			if (timeoutMs !== undefined) {
				timer = setTimeout(
					() =>
						giveUp(
							new ZyncBaseError(`Could not connect within ${timeoutMs}ms`, {
								code: ErrorCodes.TIMEOUT,
								category: "network",
								retryable: true,
							}),
						),
					timeoutMs,
				);
			}
			// The signal can abort synchronously while the lifecycle starts.
			if (signal?.aborted) onAbort();
		});
	}

	/** Disconnect from the server and cancel all pending timers. */
	disconnect(): void {
		this.storeImpl.rejectPending();
		this.tracker.setDisconnected();
		if (this.restoreTimer !== null) {
			clearTimeout(this.restoreTimer);
			this.restoreTimer = null;
		}
		this.conn.disconnect();
	}

	/**
	 * Disconnect and forget the SDK-generated anonymous subject, so the next
	 * `connect()` uses a fresh anonymous identity. App-owned tokens (a `token`
	 * or behind a `tokenProvider`) are not cleared; the app clears those.
	 */
	signOut(): void {
		this.disconnect();
		clearAnonymousSubject();
	}

	/**
	 * Restores subscriptions for the current connection. A retryable failure
	 * is retried with backoff while the connection stays up; a non-retryable
	 * one rejects the pending connect and stops instead of retrying forever.
	 */
	private scheduleRestore(): void {
		const generation = this.restoreGeneration;
		this._restore()
			.then(() => {
				if (
					generation !== this.restoreGeneration ||
					this.conn.status !== "connected"
				) {
					return;
				}
				this.restoreAttempt = 0;
				this.restoreComplete = true;
				// Presence is per connection: resend declared layers.
				this.presenceImpl.reapplyLayers();
				this.connectLifecycle?.succeed();
				this.emitSyncStatus();
				// A syncStatus handler may have disconnected.
				if (this.conn.status === "connected") this.emitLocal("synced");
			})
			.catch((err: unknown) => {
				// A replay cancelled by a newer connection is not a restore
				// failure: the new session runs its own restore.
				if (
					generation !== this.restoreGeneration ||
					this.conn.status !== "connected"
				) {
					return;
				}
				if (err instanceof ZyncBaseError && err.retryable) {
					this.retryRestoreLater();
					return;
				}
				// A non-retryable replay failure is fatal: reject the pending
				// connect loudly and stop instead of holding readiness hostage
				// in a connected-but-unsynced state.
				const error = toZyncError(err, "Restore failed", false);
				this.connectLifecycle?.fail(error);
				// Tear the failed session down before handlers run, so an error
				// handler may start a replacement without this path killing it.
				this.disconnect();
				this.emitError(error);
			});
	}

	private retryRestoreLater(): void {
		if (this.restoreTimer !== null || this.conn.status !== "connected") return;
		const delay = backoffDelay(this.restoreAttempt, {
			base: 250,
			max: 5_000,
			jitter: false,
		});
		this.restoreAttempt++;
		const generation = this.restoreGeneration;
		this.restoreTimer = setTimeout(() => {
			this.restoreTimer = null;
			if (
				generation === this.restoreGeneration &&
				this.conn.status === "connected"
			) {
				this.scheduleRestore();
			}
		}, delay);
	}

	/**
	 * Switch the active store namespace.
	 * returns a Promise that resolves when the switch is complete
	 * (including re-subscribing active listeners).
	 */
	async setStoreNamespace(namespace: string): Promise<void> {
		const oldNs = this.conn.getStoreNamespace();
		if (oldNs === namespace) return;

		// Gate establishments without invalidating scope: until the outcome is
		// known, in-flight acknowledgements still belong to the current scope.
		this.storeImpl.beginNamespaceSwitch();
		try {
			await this.conn.setStoreNamespace(namespace);
		} catch (err) {
			// The switch never happened — subscriptions were not invalidated,
			// so just release the gate; readiness itself was never touched.
			this.storeImpl.rollbackNamespaceSwitch();
			throw err;
		}

		// Spec: "Active store subscriptions are invalidated — the client must re-subscribe."
		// We replay all active subscriptions with the new namespace context.
		this.storeImpl.commitNamespaceSwitch();
		await this._restoreStore();
		const replay = this.actionsImpl.replayRegistrations("store");
		replay.store.catch(() => {});
	}

	/** Switch the active presence namespace. */
	setPresenceNamespace(namespace: string): Promise<void> {
		const oldNs = this.conn.getPresenceNamespace();
		if (oldNs === namespace && this.conn.isPresenceScopeReady()) {
			return Promise.resolve();
		}

		const inFlight = this.presenceSwitchInFlight;
		if (inFlight?.namespace === namespace) return inFlight.promise;

		const promise = this.performPresenceSwitch(namespace);
		this.presenceSwitchInFlight = { namespace, promise };
		const clear = () => {
			if (this.presenceSwitchInFlight?.promise === promise) {
				this.presenceSwitchInFlight = null;
			}
		};
		promise.then(clear, clear);
		return promise;
	}
	private async performPresenceSwitch(namespace: string): Promise<void> {
		const switchGeneration = ++this.presenceSwitchGeneration;
		try {
			await this.conn.setPresenceNamespace(namespace);
		} catch (err) {
			if (this.presenceSwitchGeneration === switchGeneration) {
				if (
					err instanceof ZyncBaseError &&
					(err.code === ErrorCodes.NAMESPACE_SWITCH_REJECTED ||
						err.code === ErrorCodes.REQUEST_SUPERSEDED)
				) {
					// Server rejected or superseded switch; previous presence state is preserved
				} else {
					// Server unauthorized or reset presence scope; invalidate local cache
					this.presenceImpl.invalidate();
				}
			}
			throw err;
		}
		if (this.presenceSwitchGeneration !== switchGeneration) return;
		if (this.conn.getPresenceNamespace() !== namespace) return;
		this.presenceImpl.invalidate();
		await this.presenceImpl.replaySubscriptions();
		this.presenceImpl.reapplyLayers();
		const replay = this.actionsImpl.replayRegistrations("presence");
		replay.presence.catch(() => {});
	}

	/**
	 * Refresh the session with a new external JWT. Unchanged claims update in
	 * place and the promise resolves on the server's `ok`. Changed claims also
	 * resolve `ok`, then close with `SESSION_CLAIMS_CHANGED`; the client
	 * reconnects and re-authorizes automatically.
	 */
	authRefresh(token: string): Promise<void> {
		return this.conn.authRefresh(token);
	}

	/**
	 * Register a lifecycle event listener.
	 * 'error' events from fire-and-forget store operations are also routed here.
	 * `synced`, `reconnected`, and `syncStatus` are emitted locally by the client.
	 */
	on<E extends LifecycleEvent>(event: E, callback: ClientEvents[E]): void {
		if (isLocalEvent(event)) {
			let handlers = this.localListeners.get(event);
			if (!handlers) {
				handlers = [];
				this.localListeners.set(event, handlers);
			}
			handlers.push(callback as (...args: unknown[]) => void);
			return;
		}
		if (event === "error") {
			this.errorCallbacks.push(callback as (err: ZyncBaseError) => void);
		}
		// Always delegate to ConnectionManager so connection-level errors are covered too
		this.conn.on(event, callback as unknown as (...args: unknown[]) => void);
	}

	/**
	 * Remove a lifecycle event listener.
	 */
	off<E extends LifecycleEvent>(event: E, callback: ClientEvents[E]): void {
		if (isLocalEvent(event)) {
			const handlers = this.localListeners.get(event);
			if (handlers) {
				const idx = handlers.indexOf(callback as (...args: unknown[]) => void);
				if (idx !== -1) handlers.splice(idx, 1);
			}
			return;
		}
		if (event === "error") {
			const idx = this.errorCallbacks.indexOf(
				callback as (err: ZyncBaseError) => void,
			);
			if (idx !== -1) this.errorCallbacks.splice(idx, 1);
		}
		this.conn.off(event, callback as unknown as (...args: unknown[]) => void);
	}

	// ─── Private ───────────────────────────────────────────────────────────────

	private emitLocal(event: LocalEvent, ...args: unknown[]): void {
		const handlers = this.localListeners.get(event);
		if (!handlers) return;
		for (const handler of [...handlers]) {
			// A handler that changed the status already delivered the newer one.
			if (event === "syncStatus" && args[0] !== this.lastSyncStatus) return;
			try {
				handler(...args);
			} catch (err) {
				reportListenerError(event, err);
			}
		}
	}

	/** Emits `syncStatus` when the connection status or `synced` changed. */
	private emitSyncStatus(): void {
		const next: SyncStatus = { status: this.conn.status, synced: this.synced };
		const last = this.lastSyncStatus;
		if (next.status === last.status && next.synced === last.synced) return;
		this.lastSyncStatus = next;
		this.emitLocal("syncStatus", next);
	}

	/**
	 * Replay everything after a connect or reconnect, then release the
	 * readiness queue. On a connection cycle this ends with `synced`.
	 */
	private async _restore(): Promise<void> {
		const [store, presence] = await Promise.allSettled([
			this._restoreStore(),
			this.presenceImpl.replaySubscriptions(),
		]);
		await this.conn.awaitSchemaSync();
		await this._restoreActions(store.status === "rejected");
		if (presence.status === "rejected") {
			const error = toZyncError(presence.reason, "Restore failed", false);
			if (!error.retryable || store.status === "rejected") {
				this.emitError(error);
			} else {
				throw error;
			}
		}
		if (store.status === "rejected") throw store.reason;
	}

	/**
	 * Replay action registrations. A retryable failure restarts the restore;
	 * presence registrations retry only when the store restore succeeded.
	 */
	private async _restoreActions(storeFailed: boolean): Promise<void> {
		const actions = this.actionsImpl.replayRegistrations();
		const [storeActions, presenceActions, patternActions] =
			await Promise.allSettled([
				actions.store,
				actions.presence,
				actions.patterns,
			]);
		throwIfRetryable(storeActions, "Store action registration failed");
		throwIfRetryable(patternActions, "Pattern action registration failed");
		if (!storeFailed) {
			throwIfRetryable(presenceActions, "Presence action registration failed");
		}
	}

	/**
	 * Replay store subscriptions against the current connection, then release
	 * the readiness queue. Runs on connect/reconnect and on a store namespace
	 * switch — the flows that invalidate store subscriptions.
	 */
	private async _restoreStore(): Promise<void> {
		const generation = this.restoreGeneration;
		const oldToNew = new Map<number, number>();
		const replaySnapshots = new Map<
			number,
			{ collection: string; value: JsonValue[] }
		>();

		await this.tracker.replayAll(async (params, oldId) => {
			await this._replaySubscription(
				params,
				oldId,
				oldToNew,
				replaySnapshots,
				generation,
			);
		});

		// Always reconnect: with no subscriptions this still re-enables delta
		// delivery after an explicit disconnect().
		this.tracker.reconnect(oldToNew, () => {
			for (const [newSubId, snapshot] of replaySnapshots) {
				this._repopulateSubscription(newSubId, snapshot);
			}
		});

		await this.conn.awaitSchemaSync();
		await this.storeImpl.markSessionReady();
	}

	private async _replaySubscription(
		params: Omit<StoreSubscribe, "id">,
		oldId: number,
		oldToNew: Map<number, number>,
		replaySnapshots: Map<number, { collection: string; value: JsonValue[] }>,
		generation: number,
	): Promise<void> {
		for (;;) {
			this.throwIfRestoreCancelled(generation);
			try {
				const ok = await this.conn.dispatch(params);
				if (ok.subId !== undefined) {
					oldToNew.set(oldId, ok.subId);
					if (Array.isArray(ok.value)) {
						const collection = String(params.table_index);
						replaySnapshots.set(ok.subId, {
							collection,
							value: ok.value as JsonValue[],
						});
					}
				}
				return;
			} catch (err) {
				// A replay from a dead session is a cancellation, not a server
				// rejection: keep the registration for the new session's replay.
				this.throwIfRestoreCancelled(generation);
				if (!this.isTransientError(err)) {
					// One denied replay must not abort the restore for every
					// other subscription. Drop just this registration; the
					// caller replaces the handle if it re-subscribes.
					const error = toZyncError(err, "Subscription replay failed", false);
					this.tracker.unregister(oldId);
					this.storeImpl.dropRegistration(oldId, error);
					this.emitError(error);
					return;
				}
				console.error(
					`[ZyncBase SDK] Failed to replay subscription (oldId=${oldId}) on reconnect:`,
					err,
				);
				await new Promise((resolve) => setTimeout(resolve, 100));
			}
		}
	}

	private isTransientError(err: unknown): boolean {
		return (
			typeof err === "object" &&
			err !== null &&
			(err as { retryable?: unknown }).retryable === true
		);
	}

	private throwIfRestoreCancelled(generation: number): void {
		if (!this.isCurrentRestore(generation)) {
			throw this.restoreCancelledError();
		}
	}

	/** A restore belongs to the connection generation that scheduled it. */
	private isCurrentRestore(generation: number): boolean {
		return (
			generation === this.restoreGeneration && this.conn.status === "connected"
		);
	}

	private restoreCancelledError(): ZyncBaseError {
		return new ZyncBaseError("Restore superseded by a newer connection", {
			code: ErrorCodes.CONNECTION_FAILED,
			category: "network",
			retryable: true,
		});
	}

	// Replayed snapshots must reach every subscription kind: collection views
	// rebuild their materialized view, document listens re-emit the record.
	private _repopulateSubscription(
		newSubId: number,
		snapshot: { collection: string; value: JsonValue[] },
	): void {
		const entry = this.tracker.get(newSubId);
		if (!entry) return;

		this.tracker.dispatchInitialSnapshot(
			newSubId,
			[snapshot.collection],
			snapshot.value,
		);
	}
}

/**
 * Create a new ZyncBaseClient instance.
 * Does not connect immediately — call `client.connect()` to establish the WebSocket.
 */
export function createClient<
	S extends object = SchemaLike,
	A = never,
	P = never,
>(options: ClientOptions): ZyncBaseClient<S, A, P> {
	return new ZyncBaseClient<S, A, P>(options);
}
