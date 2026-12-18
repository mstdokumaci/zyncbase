import { ErrorCodes, toZyncError, ZyncBaseError } from "./errors.js";
import type { SchemaDictionary } from "./schema_dictionary.js";
import { stableStringify } from "./stable_stringify.js";
import type {
	ConnectionStatus,
	JsonValue,
	LifecycleEvent,
	OkResponse,
	Presence,
	PresenceBroadcast,
	PresenceBroadcastEntry,
	PresenceEntry,
	PresenceGetAllOptions,
	PresenceLayer,
	SharedStateBroadcast,
} from "./types.js";

const THROTTLE_INTERVAL_MS = 16;

interface SetWaiter {
	resolve: () => void;
	reject: (reason?: unknown) => void;
}

function isMergeableObject(value: unknown): value is Record<string, unknown> {
	if (typeof value !== "object" || value === null || Array.isArray(value)) {
		return false;
	}
	const prototype = Object.getPrototypeOf(value);
	return prototype === Object.prototype || prototype === null;
}

/**
 * Presence patches carry leaf-level changes. Nested objects merge so a patch
 * such as `{ cursor: { y: 1 } }` keeps `cursor.x`; arrays and scalars replace.
 */
function mergePresenceData(
	base: Record<string, unknown>,
	patch: Record<string, unknown>,
): Record<string, unknown> {
	const result: Record<string, unknown> = { ...base };
	for (const key in patch) {
		if (!Object.hasOwn(patch, key)) continue;
		const current = result[key];
		const value = patch[key];
		result[key] =
			isMergeableObject(current) && isMergeableObject(value)
				? mergePresenceData(current, value)
				: value;
	}
	return result;
}

/** Copy without `undefined` entries at any depth: they mean "absent". */
function withoutUndefined(
	value: Record<string, unknown>,
): Record<string, unknown> {
	const result: Record<string, unknown> = {};
	for (const [key, entry] of Object.entries(value)) {
		if (entry === undefined) continue;
		result[key] = isMergeableObject(entry)
			? withoutUndefined(entry)
			: Array.isArray(entry)
				? structuredClone(entry)
				: entry;
	}
	return result;
}

/** Later layers win per top-level key. */
function mergeLayers(
	layers: Map<symbol, Record<string, unknown> | undefined>,
): Record<string, unknown> {
	const desired: Record<string, unknown> = {};
	for (const layer of layers.values()) {
		if (layer !== undefined) Object.assign(desired, withoutUndefined(layer));
	}
	return desired;
}

/** The leaf-null clear form of a stored value; `undefined` when nothing to clear. */
function nullifyLeaves(value: unknown): unknown {
	if (!isMergeableObject(value)) return null;
	const cleared: Record<string, unknown> = {};
	for (const [key, leaf] of Object.entries(value)) {
		const next = nullifyLeaves(leaf);
		// An empty container has no leaves to clear; a tombstone is invalid.
		if (next !== undefined) cleared[key] = next;
	}
	return Object.keys(cleared).length === 0 ? undefined : cleared;
}

/**
 * Patch that turns `applied` into `desired`. Nested objects merge on the
 * server, so a removed leaf is sent as null instead of dropping its parent.
 * `force` resends every desired key, e.g. after the server lost presence.
 */
function presencePatch(
	desired: Record<string, unknown>,
	applied: Record<string, unknown>,
	force = false,
): Record<string, unknown> {
	const patch: Record<string, unknown> = {};
	for (const [key, value] of Object.entries(desired)) {
		const diff = force ? value : presenceValueDiff(value, applied[key]);
		if (diff !== undefined) patch[key] = diff;
	}
	for (const key of Object.keys(applied)) {
		if (Object.hasOwn(desired, key)) continue;
		const cleared = nullifyLeaves(applied[key]);
		if (cleared !== undefined) patch[key] = cleared;
	}
	return patch;
}

/** The value to send for one key, or `undefined` when it is unchanged. */
function presenceValueDiff(desired: unknown, applied: unknown): unknown {
	if (isMergeableObject(desired) && isMergeableObject(applied)) {
		const patch = presencePatch(desired, applied);
		return Object.keys(patch).length === 0 ? undefined : patch;
	}
	return stableStringify(desired) === stableStringify(applied)
		? undefined
		: desired;
}

export interface PresenceConnection {
	dispatch(msg: Record<string, unknown>): Promise<OkResponse>;
	onPresenceBroadcast(
		handler: (msg: PresenceBroadcast | SharedStateBroadcast) => void,
	): void;
	on(event: LifecycleEvent, handler: (...args: unknown[]) => void): void;
	schemaDictionary: SchemaDictionary;
	readonly userId: string | null;
	readonly status: ConnectionStatus;
	getPresenceNamespace?(): string | null;
}

export class PresenceImpl implements Presence {
	private userEntries: PresenceEntry[] = [];
	private userIndexes = new Map<string, number>();
	private sharedCache: Record<string, unknown> | null = null;
	private userSubId: number | null = null;
	private sharedSubId: number | null = null;
	private userSubPromise: Promise<void> | null = null;
	private userCleanupPromise: Promise<void> | null = null;
	private sharedSubPromise: Promise<void> | null = null;
	private sharedCleanupPromise: Promise<void> | null = null;
	private userSubGen = 0;
	private sharedSubGen = 0;
	private userCallbacks = new Set<(users: PresenceEntry[]) => void>();
	private sharedCallbacks = new Set<
		(shared: Record<string, unknown> | null) => void
	>();
	private lastSetTime = Number.NEGATIVE_INFINITY;
	private pendingSetData: Record<string, unknown> | null = null;
	private pendingSetWaiters: SetWaiter[] = [];
	private throttleTimer: ReturnType<typeof setTimeout> | null = null;
	// Declarative layers. `appliedDesired` advances only when a write settles in
	// the scope it was sent to, so removed keys stay pending until cleared.
	// Writes are single-flight: a change during a write reconciles after it.
	private readonly layers = new Map<
		symbol,
		Record<string, unknown> | undefined
	>();
	private appliedDesired: Record<string, unknown> = {};
	private layerWrite: Promise<void> | null = null;
	private layerFlushAgain = false;
	private layerFlushScheduled = false;
	/** The next flush resends unchanged keys: the server may have lost them. */
	private layerReapply = false;
	private conn: PresenceConnection;
	private readonly emitError: (err: ZyncBaseError) => void;

	constructor(
		conn: PresenceConnection,
		emitError: (err: ZyncBaseError) => void = () => {},
	) {
		this.conn = conn;
		this.emitError = emitError;
		this.conn.onPresenceBroadcast((msg) => this.handleBroadcast(msg));
		this.conn.on("disconnected", () => this.handleDisconnect());
	}

	/** Scope-resolved internal users.id, or null before scope setup. */
	get localUserId(): string | null {
		return this.conn.userId;
	}

	private pendingSetTargetNs: string | null = null;

	set(data: Record<string, unknown>): Promise<void> {
		// Normalize namespace nulls before coalescing: merging `{ cursor: null }`
		// with `{ cursor: { x: 3 } }` would otherwise drop the pending clear.
		const normalized = this.conn.schemaDictionary.expandPresenceUserValue(
			data as Record<string, JsonValue>,
		);
		const currentNs = this.conn.getPresenceNamespace?.() ?? null;
		if (
			this.pendingSetTargetNs !== null &&
			this.pendingSetTargetNs !== currentNs
		) {
			for (const waiter of this.pendingSetWaiters) {
				waiter.reject(
					new ZyncBaseError("Presence set superseded by scope change", {
						code: ErrorCodes.REQUEST_SUPERSEDED,
						category: "state",
						retryable: false,
					}),
				);
			}
			this.pendingSetWaiters = [];
			this.pendingSetData = null;
		}
		this.pendingSetTargetNs = currentNs;
		let resolve!: () => void;
		let reject!: (reason?: unknown) => void;
		const accepted = new Promise<void>((res, rej) => {
			resolve = res;
			reject = rej;
		});
		accepted.catch(() => {});
		this.pendingSetWaiters.push({ resolve, reject });

		const now = performance.now();
		const elapsed = now - this.lastSetTime;

		if (elapsed >= THROTTLE_INTERVAL_MS) {
			if (this.throttleTimer !== null) {
				clearTimeout(this.throttleTimer);
				this.throttleTimer = null;
			}
			const pending = this.pendingSetData;
			this.pendingSetData = null;
			this.lastSetTime = now;
			this.sendSet(
				pending ? mergePresenceData(pending, normalized) : normalized,
				this.pendingSetWaiters.splice(0),
			);
		} else {
			this.pendingSetData = mergePresenceData(
				this.pendingSetData ?? {},
				normalized,
			);
			if (this.throttleTimer === null) {
				this.throttleTimer = setTimeout(() => {
					this.throttleTimer = null;
					if (this.pendingSetData) {
						this.lastSetTime = performance.now();
						this.sendSet(this.pendingSetData, this.pendingSetWaiters.splice(0));
						this.pendingSetData = null;
					}
				}, THROTTLE_INTERVAL_MS - elapsed);
			}
		}
		return accepted;
	}

	setShared(data: Record<string, unknown>): Promise<void> {
		const targetNamespace = this.conn.getPresenceNamespace?.() ?? null;
		return this.dispatchAccepted(
			{ type: "PresenceSetShared", data, targetNamespace },
			"Presence setShared failed",
		);
	}

	private hasUserSubscribers(): boolean {
		return this.userCallbacks.size > 0;
	}

	private ensureUserSubscription(): Promise<void> {
		if (this.userSubId !== null) return Promise.resolve();
		if (this.userSubPromise !== null) {
			const retryIfNeeded = () => {
				if (this.userSubId === null && this.hasUserSubscribers()) {
					return this.ensureUserSubscription();
				}
			};
			return this.userSubPromise.then(retryIfNeeded, retryIfNeeded);
		}
		if (this.userCleanupPromise !== null) {
			return this.userCleanupPromise.then(
				() => this.ensureUserSubscription(),
				() => this.ensureUserSubscription(),
			);
		}
		const gen = this.userSubGen;
		const pending = this.establishUserSubscription(gen).catch((err) => {
			const error = toZyncError(err, "Presence subscribe failed");
			if (gen === this.userSubGen) this.emitError(error);
			throw error;
		});
		this.userSubPromise = pending;
		pending.then(
			() => {
				if (gen === this.userSubGen && this.userSubPromise === pending)
					this.userSubPromise = null;
			},
			() => {
				if (gen === this.userSubGen && this.userSubPromise === pending)
					this.userSubPromise = null;
			},
		);
		return pending;
	}

	private async establishUserSubscription(gen: number): Promise<void> {
		while (gen === this.userSubGen) {
			const ok = await this.conn.dispatch({ type: "PresenceSubscribe" });
			if (ok.subId === undefined) {
				throw new ZyncBaseError("PresenceSubscribe response missing subId", {
					code: ErrorCodes.INVALID_MESSAGE,
					category: "client",
					retryable: false,
				});
			}
			if (gen !== this.userSubGen) {
				return;
			}
			if (!this.hasUserSubscribers()) {
				const unsub = this.dispatchAccepted(
					{ type: "PresenceUnsubscribe", subId: ok.subId },
					"Presence unsubscribe failed",
				);
				this.userCleanupPromise = unsub;
				const clear = () => {
					if (this.userCleanupPromise === unsub) this.userCleanupPromise = null;
				};
				unsub.then(clear, clear);
				await unsub;
				return;
			}
			this.userSubId = ok.subId;
			this.populateUserCacheFromSnapshot(ok);
			this.fireUserSubscribersOnInitialSnapshot();
			return;
		}
		throw new ZyncBaseError("Presence subscription superseded", {
			code: ErrorCodes.REQUEST_SUPERSEDED,
			category: "state",
			retryable: false,
		});
	}

	private cleanupUserSubscription(): Promise<void> {
		if (
			!this.hasUserSubscribers() &&
			(this.userSubId !== null || this.userSubPromise !== null)
		) {
			const subId = this.userSubId;
			this.userSubId = null;
			this.clearUserCache();
			if (subId !== null) {
				const unsub = this.dispatchAccepted(
					{ type: "PresenceUnsubscribe", subId },
					"Presence unsubscribe failed",
				);
				this.userCleanupPromise = unsub;
				const clear = () => {
					if (this.userCleanupPromise === unsub) this.userCleanupPromise = null;
				};
				unsub.then(clear, clear);
				return unsub;
			}
			if (this.userSubPromise !== null) return this.userSubPromise;
		}
		return Promise.resolve();
	}

	private ensureSharedSubscription(): Promise<void> {
		if (this.sharedSubId !== null) return Promise.resolve();
		if (this.sharedSubPromise !== null) {
			const retryIfNeeded = () => {
				if (this.sharedSubId === null && this.sharedCallbacks.size > 0) {
					return this.ensureSharedSubscription();
				}
			};
			return this.sharedSubPromise.then(retryIfNeeded, retryIfNeeded);
		}
		if (this.sharedCleanupPromise !== null) {
			return this.sharedCleanupPromise.then(
				() => this.ensureSharedSubscription(),
				() => this.ensureSharedSubscription(),
			);
		}
		const gen = this.sharedSubGen;
		const pending = this.establishSharedSubscription(gen).catch((err) => {
			const error = toZyncError(err, "Presence subscribeShared failed");
			if (gen === this.sharedSubGen) this.emitError(error);
			throw error;
		});
		this.sharedSubPromise = pending;
		pending.then(
			() => {
				if (gen === this.sharedSubGen && this.sharedSubPromise === pending)
					this.sharedSubPromise = null;
			},
			() => {
				if (gen === this.sharedSubGen && this.sharedSubPromise === pending)
					this.sharedSubPromise = null;
			},
		);
		return pending;
	}

	private async establishSharedSubscription(gen: number): Promise<void> {
		while (gen === this.sharedSubGen) {
			const ok = await this.conn.dispatch({ type: "PresenceSubscribeShared" });
			if (ok.subId === undefined) {
				throw new ZyncBaseError(
					"PresenceSubscribeShared response missing subId",
					{
						code: ErrorCodes.INVALID_MESSAGE,
						category: "client",
						retryable: false,
					},
				);
			}
			if (gen !== this.sharedSubGen) {
				return;
			}
			if (this.sharedCallbacks.size === 0) {
				const unsub = this.dispatchAccepted(
					{ type: "PresenceUnsubscribeShared", subId: ok.subId },
					"Presence unsubscribeShared failed",
				);
				this.sharedCleanupPromise = unsub;
				const clear = () => {
					if (this.sharedCleanupPromise === unsub) {
						this.sharedCleanupPromise = null;
					}
				};
				unsub.then(clear, clear);
				await unsub;
				return;
			}
			this.sharedSubId = ok.subId;
			this.sharedCache =
				ok.shared != null ? (ok.shared as Record<string, unknown>) : null;
			this.fireSharedCallbacks();
			return;
		}
		throw new ZyncBaseError("Presence shared subscription superseded", {
			code: ErrorCodes.REQUEST_SUPERSEDED,
			category: "state",
			retryable: false,
		});
	}

	private cleanupSharedSubscription(): Promise<void> {
		if (
			this.sharedCallbacks.size === 0 &&
			(this.sharedSubId !== null || this.sharedSubPromise !== null)
		) {
			const subId = this.sharedSubId;
			this.sharedSubId = null;
			this.sharedCache = null;
			if (subId !== null) {
				const unsub = this.dispatchAccepted(
					{ type: "PresenceUnsubscribeShared", subId },
					"Presence unsubscribeShared failed",
				);
				this.sharedCleanupPromise = unsub;
				const clear = () => {
					if (this.sharedCleanupPromise === unsub) {
						this.sharedCleanupPromise = null;
					}
				};
				unsub.then(clear, clear);
				return unsub;
			}
			if (this.sharedSubPromise !== null) return this.sharedSubPromise;
		}
		return Promise.resolve();
	}

	subscribe(
		callback: (users: PresenceEntry[]) => void,
	): Promise<() => Promise<void>> {
		return this.subscribeCallback(
			this.userCallbacks,
			callback,
			() => this.ensureUserSubscription(),
			() => this.cleanupUserSubscription(),
			() => (this.userSubId === null ? undefined : this.getAll()),
		);
	}

	private subscribeCallback<T>(
		callbacks: Set<(value: T) => void>,
		callback: (value: T) => void,
		start: () => Promise<void>,
		cleanup: () => Promise<void>,
		initial?: () => T | undefined,
	): Promise<() => Promise<void>> {
		let closed = false;
		let initialDelivered = false;
		const pending: T[] = [];
		let flushTimer: ReturnType<typeof setTimeout> | null = null;
		const listener = (value: T) => {
			if (closed) return;
			if (initialDelivered) {
				callback(value);
				return;
			}
			pending.push(value);
			if (flushTimer !== null) return;
			flushTimer = setTimeout(() => {
				flushTimer = null;
				initialDelivered = true;
				for (const next of pending.splice(0)) {
					if (closed) break;
					callback(next);
				}
			}, 0);
		};
		callbacks.add(listener);
		const snapshot = initial?.();
		if (snapshot !== undefined) listener(snapshot);

		let ready: Promise<void>;
		try {
			// Before the session is live, the restore at `synced` establishes it.
			ready = this.conn.status === "connected" ? start() : Promise.resolve();
		} catch (err) {
			ready = Promise.reject(err);
		}

		let closing: Promise<void> | null = null;
		const unsubscribe = () => {
			if (closing) return closing;
			closed = true;
			callbacks.delete(listener);
			if (flushTimer !== null) clearTimeout(flushTimer);
			pending.length = 0;
			closing = cleanup();
			closing.catch(() => {});
			return closing;
		};
		const result = ready.then(
			() => unsubscribe,
			(err) => {
				// The connection dropped first: like before connect, `synced` restores it.
				if (this.conn.status !== "connected") return unsubscribe;
				closed = true;
				callbacks.delete(listener);
				if (flushTimer !== null) clearTimeout(flushTimer);
				pending.length = 0;
				throw err;
			},
		);
		result.catch(() => {});
		return result;
	}

	private fireUserSubscribersOnInitialSnapshot(): void {
		if (this.userCallbacks.size > 0) {
			this.fireUserCallbacks();
		}
	}

	subscribeShared(
		callback: (shared: Record<string, unknown> | null) => void,
	): Promise<() => Promise<void>> {
		return this.subscribeCallback(
			this.sharedCallbacks,
			callback,
			() => this.ensureSharedSubscription(),
			() => this.cleanupSharedSubscription(),
			() => (this.sharedSubId === null ? undefined : this.sharedCache),
		);
	}

	get(userId: string): PresenceEntry | undefined {
		const index = this.userIndexes.get(userId);
		return index === undefined ? undefined : this.userEntries[index];
	}

	getAll(options?: PresenceGetAllOptions): PresenceEntry[] {
		// snapshots stay O(n); add a delta API only if copying profiles hot again.
		const entries = this.userEntries.slice();
		const localUserId = this.conn.userId;
		if (!options?.includeSelf && localUserId) {
			const selfIndex = this.userIndexes.get(localUserId);
			if (selfIndex !== undefined) {
				entries[selfIndex] = entries[entries.length - 1];
				entries.pop();
			}
		}
		return entries;
	}

	getShared(): Record<string, unknown> | null {
		return this.sharedCache;
	}

	remove(): Promise<void> {
		this.clearThrottle(
			new ZyncBaseError("Presence set superseded by remove", {
				code: ErrorCodes.REQUEST_SUPERSEDED,
				category: "state",
				retryable: false,
			}),
		);
		// The server forgets every key: the next layer write resends them all.
		this.layerReapply = true;
		return this.dispatchAccepted(
			{ type: "PresenceRemove" },
			"Presence remove failed",
		);
	}

	invalidate(
		reason = new ZyncBaseError("Presence set superseded by scope change", {
			code: ErrorCodes.REQUEST_SUPERSEDED,
			category: "state",
			retryable: false,
		}),
	): void {
		this.userSubGen++;
		this.sharedSubGen++;
		this.clearUserCache();
		this.sharedCache = null;
		this.userSubId = null;
		this.sharedSubId = null;
		this.userSubPromise = null;
		this.sharedSubPromise = null;
		// Not flushed here: the client reapplies once the new scope is usable,
		// so a failed switch does not send into a scope we cannot write. A write
		// in flight may still settle; the forced reapply resends everything.
		this.layerReapply = true;
		this.clearThrottle(reason);
	}

	layer(initial?: Record<string, unknown>): PresenceLayer {
		const key = Symbol();
		this.layers.set(key, initial);
		this.scheduleLayerFlush();
		let disposed = false;
		return {
			set: (data) => {
				if (disposed) return;
				this.layers.set(key, data);
				this.scheduleLayerFlush();
			},
			dispose: () => {
				if (disposed) return;
				disposed = true;
				this.layers.delete(key);
				this.scheduleLayerFlush();
			},
		};
	}

	/** Internal: resend the layers after a reconnect or presence namespace switch. */
	reapplyLayers(): void {
		if (this.layers.size > 0) this.flushLayers(true);
	}

	/** One flush per microtask: mount/unmount churn in a tick sends one patch. */
	private scheduleLayerFlush(): void {
		if (this.layerFlushScheduled) return;
		this.layerFlushScheduled = true;
		queueMicrotask(() => {
			this.layerFlushScheduled = false;
			this.flushLayers();
		});
	}

	private flushLayers(reapply = false): void {
		if (reapply) this.layerReapply = true;
		if (this.layerWrite !== null) {
			this.layerFlushAgain = true;
			return;
		}
		// No live connection: nothing can be delivered. Keep the baseline so the
		// reconnect reapply clears keys removed meanwhile.
		if (this.conn.status !== "connected") {
			this.layerReapply = true;
			return;
		}
		const desired = mergeLayers(this.layers);
		const force = this.layerReapply;
		this.layerReapply = false;
		const patch = presencePatch(desired, this.appliedDesired, force);
		if (Object.keys(patch).length === 0) return;
		this.layerWrite = this.set(patch)
			.then(
				() => {
					this.appliedDesired = desired;
				},
				() => {
					// set() already reported it on `error`. A lost connection also
					// loses server presence: resend on the next flush.
					if (force || this.conn.status !== "connected") {
						this.layerReapply = true;
					}
				},
			)
			.finally(() => {
				this.layerWrite = null;
				if (this.layerFlushAgain) {
					this.layerFlushAgain = false;
					this.flushLayers();
				}
			});
	}

	async replaySubscriptions(): Promise<void> {
		// Only replays what the current connection is missing: a retry after a
		// partial restore must not re-subscribe an already-established scope.
		if (this.hasUserSubscribers() && this.userSubId === null) {
			await this.ensureUserSubscription();
		}

		if (this.sharedCallbacks.size > 0 && this.sharedSubId === null) {
			await this.ensureSharedSubscription();
		}
	}

	private sendSet(data: Record<string, unknown>, waiters: SetWaiter[]): void {
		const targetNamespace =
			this.pendingSetTargetNs ?? this.conn.getPresenceNamespace?.() ?? null;
		this.dispatchAccepted(
			{ type: "PresenceSet", data, targetNamespace },
			"Presence set failed",
		).then(
			() => {
				for (const waiter of waiters) waiter.resolve();
			},
			(error) => {
				for (const waiter of waiters) waiter.reject(error);
			},
		);
	}

	private dispatchAccepted(
		message: Record<string, unknown>,
		fallback: string,
	): Promise<void> {
		const accepted = this.conn.dispatch(message).then(
			() => {},
			(err) => {
				const error = toZyncError(err, fallback);
				this.emitError(error);
				throw error;
			},
		);
		accepted.catch(() => {});
		return accepted;
	}

	private handleBroadcast(msg: PresenceBroadcast | SharedStateBroadcast): void {
		if (msg.type === "PresenceBroadcast") {
			this.handlePresenceBroadcast(msg);
		} else if (msg.type === "SharedStateBroadcast") {
			this.handleSharedStateBroadcast(msg);
		}
	}

	private isRelevantChange(userId: string): boolean {
		return userId !== this.conn.userId;
	}

	private handlePresenceBroadcast(msg: PresenceBroadcast): void {
		if (msg.subId !== this.userSubId) return;

		let changed = false;
		let selfChanged = false;
		for (const entry of msg.users) {
			if (this.applyBroadcastEntry(entry)) changed = true;
			if (
				this.conn.schemaDictionary.decodeUserId(entry.userId) ===
				this.conn.userId
			) {
				selfChanged = true;
			}
		}

		// Self changes never reach the peers payload, but consumers read the
		// self cache in the same render: notify them too.
		if ((changed || selfChanged) && this.userCallbacks.size > 0) {
			this.fireUserCallbacks();
		}
	}

	private applyBroadcastEntry(entry: PresenceBroadcastEntry): boolean {
		const userId = this.conn.schemaDictionary.decodeUserId(entry.userId);

		if (entry.event === "leave") {
			this.removeUserEntry(userId);
			return this.isRelevantChange(userId);
		}

		if (entry.event === "join") {
			this.applyBroadcastJoin(userId, entry);
		} else {
			this.applyBroadcastUpdate(userId, entry);
		}
		return this.isRelevantChange(userId);
	}

	private applyBroadcastJoin(
		userId: string,
		entry: { data?: Record<string, unknown>; joinedAt?: number },
	): void {
		this.setUserEntry({
			userId,
			data: entry.data ?? {},
			joinedAt: entry.joinedAt ?? 0,
		});
	}

	private applyBroadcastUpdate(
		userId: string,
		entry: { data?: Record<string, unknown>; joinedAt?: number },
	): void {
		const index = this.userIndexes.get(userId);
		if (index !== undefined) {
			const existing = this.userEntries[index];
			this.userEntries[index] = {
				userId,
				joinedAt: existing.joinedAt,
				data: mergePresenceData(existing.data, entry.data ?? {}),
			};
			return;
		}

		this.setUserEntry({
			userId,
			data: entry.data ?? {},
			joinedAt: entry.joinedAt ?? 0,
		});
	}

	private handleSharedStateBroadcast(msg: SharedStateBroadcast): void {
		if (msg.subId !== this.sharedSubId) return;

		for (const patch of msg.data) {
			this.sharedCache = mergePresenceData(this.sharedCache ?? {}, patch);
		}

		this.fireSharedCallbacks();
	}

	private populateUserCacheFromSnapshot(ok: OkResponse): void {
		this.clearUserCache();
		if (!Array.isArray(ok.users)) return;

		for (const user of ok.users) {
			const userId = this.conn.schemaDictionary.decodeUserId(user.userId);
			this.setUserEntry({
				userId,
				data: user.data as Record<string, unknown>,
				joinedAt: user.joinedAt ?? 0,
			});
		}
	}

	private setUserEntry(entry: PresenceEntry): void {
		const index = this.userIndexes.get(entry.userId);
		if (index === undefined) {
			this.userIndexes.set(entry.userId, this.userEntries.length);
			this.userEntries.push(entry);
		} else {
			this.userEntries[index] = entry;
		}
	}

	private removeUserEntry(userId: string): void {
		const index = this.userIndexes.get(userId);
		if (index === undefined) return;

		const lastIndex = this.userEntries.length - 1;
		if (index !== lastIndex) {
			const lastEntry = this.userEntries[lastIndex];
			this.userEntries[index] = lastEntry;
			this.userIndexes.set(lastEntry.userId, index);
		}
		this.userEntries.pop();
		this.userIndexes.delete(userId);
	}

	private clearUserCache(): void {
		this.userEntries.length = 0;
		this.userIndexes.clear();
	}

	private fireUserCallbacks(): void {
		const users = this.getAll();
		for (const cb of this.userCallbacks) {
			cb(users);
		}
	}

	private fireSharedCallbacks(): void {
		for (const cb of this.sharedCallbacks) {
			cb(this.sharedCache);
		}
	}

	private handleDisconnect(): void {
		this.invalidate(
			new ZyncBaseError("Connection closed before presence was accepted", {
				code: ErrorCodes.CONNECTION_FAILED,
				category: "network",
				retryable: true,
			}),
		);
	}

	clearThrottle(reason?: Error): void {
		if (this.throttleTimer !== null) {
			clearTimeout(this.throttleTimer);
			this.throttleTimer = null;
		}
		this.pendingSetData = null;
		if (reason) {
			for (const waiter of this.pendingSetWaiters) waiter.reject(reason);
		}
		this.pendingSetWaiters = [];
		this.lastSetTime = Number.NEGATIVE_INFINITY;
	}
}
