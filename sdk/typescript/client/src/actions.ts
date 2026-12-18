// Actions API — schema-validated client-to-worker calls and worker handlers.

import type { OutboundRequest } from "./connection_wire.js";
import {
	ActionError,
	ActionExecutionError,
	ActionTimeoutError,
	ActionValidationError,
	ErrorCodes,
	NoActionWorkerError,
	SchemaError,
	toZyncError,
	WorkerDisconnectedError,
	ZyncBaseError,
} from "./errors.js";
import type {
	ActionSchemaEntry,
	SchemaDictionary,
} from "./schema_dictionary.js";
import type {
	ActionCallOptions,
	ActionContext,
	ActionForward,
	ActionHandler,
	ActionRegisterOptions,
	Actions,
	JsonValue,
	OkResponse,
} from "./types.js";

/** The subset of ConnectionManager that ActionsImpl depends on. */
export interface ActionsConnection {
	/** Send a request with automatic retry (e.g. registration). */
	dispatch?(msg: OutboundRequest): Promise<OkResponse>;
	/** Send a request without automatic retry (action calls are never retried). */
	dispatchNoRetry(msg: OutboundRequest): Promise<OkResponse>;
	/** Encode a one-way outbound message (ActionReply). */
	encodeOutbound(msg: OutboundRequest): Uint8Array;
	send(data: Uint8Array): void;
	onActionForward(handler: (msg: ActionForward) => void): void;
	isSchemaReady(): boolean;
	readonly schemaDictionary: SchemaDictionary;
}

/** Matches the server's maximum action deadline, after which no sync caller waits. */
const DEFAULT_DRAIN_TIMEOUT_MS = 10_000;

interface HandlerEntry {
	handler: ActionHandler;
	/** Registered targets: pattern strings, or undefined for the bound namespace. */
	targets: Set<string | undefined>;
}

export class ActionsImpl implements Actions {
	private readonly handlers = new Map<string, HandlerEntry>();
	private readonly conn: ActionsConnection;
	private readonly emitError: (err: ZyncBaseError) => void;
	/** Forwards whose handler has not settled, counted from arrival. */
	private inFlight = 0;
	private readonly idleWaiters = new Set<() => void>();
	/** Last queued registration or drain; null when none is pending. */
	private tail: Promise<void> | null = null;
	/** True while a drain's unregister is in flight: replays must not re-add registrations. */
	private draining = false;

	constructor(
		conn: ActionsConnection,
		emitError: (err: ZyncBaseError) => void = () => {},
	) {
		this.conn = conn;
		this.emitError = emitError;
		this.conn.onActionForward((msg) => {
			void this.handleForward(msg);
		});
	}

	async call(
		name: string,
		params: Record<string, unknown> = {},
		options?: ActionCallOptions,
	): Promise<unknown> {
		const action = this.requireAction(name);
		this.requireReady();

		try {
			const message: OutboundRequest = {
				type: "ActionCall",
				action_id: name,
				params,
			};
			if (options?.timeoutMs !== undefined) {
				Object.assign(message, { timeoutMs: options.timeoutMs });
			}
			const ok = await this.conn.dispatchNoRetry(message);
			if (!action.hasReturns) return undefined;
			return ok.actionResult ?? {};
		} catch (err) {
			throw mapActionError(err);
		}
	}

	handle(
		name: string,
		handler: ActionHandler,
		options: ActionRegisterOptions = {},
	): Promise<void> {
		return this.handleAll({ [name]: handler }, options);
	}

	handleAll(
		handlers: Record<string, ActionHandler | undefined>,
		options: ActionRegisterOptions = {},
	): Promise<void> {
		const entries = Object.entries(handlers).filter(
			(entry): entry is [string, ActionHandler] =>
				typeof entry[1] === "function",
		);
		for (const [name] of entries) this.requireAction(name);
		this.requireReady();
		if (entries.length === 0) return Promise.resolve();
		const registered = this.serial(() =>
			this.install(entries, options.pattern),
		);
		registered.catch(() => {});
		return registered;
	}

	async drain(options: { timeoutMs?: number } = {}): Promise<void> {
		await this.serial(async () => {
			// shortcut: drain is a shutdown step; replays skipped while draining are not re-sent if
			// the unregister is refused. Reconcile them if drain() must survive namespace switches.
			this.draining = true;
			try {
				if (this.handlers.size > 0 && this.conn.isSchemaReady()) {
					try {
						await this.conn.dispatchNoRetry({ type: "ActionUnregister" });
					} catch (err) {
						// Still connected: the server kept the registrations, so keep their handlers.
						if (this.conn.isSchemaReady()) throw err;
					}
				}
				// No forward for these registrations follows the unregister `ok`.
				this.handlers.clear();
			} finally {
				this.draining = false;
			}
		});
		await this.waitForIdle(options.timeoutMs ?? DEFAULT_DRAIN_TIMEOUT_MS);
	}

	/** Runs registrations and drains one at a time, starting at once when idle. */
	private serial<T>(step: () => Promise<T>): Promise<T> {
		const run = this.tail ? this.tail.then(step) : step();
		const tail: Promise<void> = run
			.catch(() => {})
			.then(() => {
				if (this.tail === tail) this.tail = null;
			});
		this.tail = tail;
		return run;
	}

	/** Adds `target` to each action's entry and registers; a failure restores the entries. */
	private async install(
		entries: [string, ActionHandler][],
		target: string | undefined,
	): Promise<void> {
		const previous = new Map<string, HandlerEntry | undefined>();
		for (const [name, handler] of entries) {
			const prev = this.handlers.get(name);
			// A forward does not say which target matched, so one handler serves them all.
			if (
				prev &&
				prev.handler !== handler &&
				[...prev.targets].some((registered) => registered !== target)
			) {
				throw new ActionValidationError(
					`"${name}" already has a different handler for another target`,
				);
			}
			previous.set(name, prev);
		}
		for (const [name, handler] of entries) {
			const targets = new Set(previous.get(name)?.targets).add(target);
			this.handlers.set(name, { handler, targets });
		}
		try {
			await this.register(
				entries.map(([name]) => name),
				target,
			);
		} catch (err) {
			for (const [name, prev] of previous) {
				if (prev) this.handlers.set(name, prev);
				else this.handlers.delete(name);
			}
			throw err;
		}
	}

	/**
	 * Re-register handlers after reconnect, or one scope's namespace-bound
	 * handlers after a bound-scope namespace switch. Pattern registrations
	 * survive scope switches, so only a full replay sends them.
	 */
	replayRegistrations(scope?: "store" | "presence"): {
		store: Promise<void>;
		presence: Promise<void>;
		patterns: Promise<void>;
	} {
		const none = {
			store: Promise.resolve(),
			presence: Promise.resolve(),
			patterns: Promise.resolve(),
		};
		if (this.draining || this.handlers.size === 0) return none;
		if (!this.conn.isSchemaReady()) return none;

		const groups = this.registrationGroups();
		return {
			store:
				scope !== "presence"
					? this.registerIfAny(groups.store)
					: Promise.resolve(),
			presence:
				scope !== "store"
					? this.registerIfAny(groups.presence)
					: Promise.resolve(),
			patterns:
				scope === undefined
					? Promise.all(
							[...groups.patterns].map(([pattern, names]) =>
								this.register(names, pattern),
							),
						).then(() => {})
					: Promise.resolve(),
		};
	}

	/** Group handler names by registration message; drops handlers for removed actions. */
	private registrationGroups(): {
		store: string[];
		presence: string[];
		patterns: Map<string, string[]>;
	} {
		const groups = {
			store: [] as string[],
			presence: [] as string[],
			patterns: new Map<string, string[]>(),
		};
		for (const [name, entry] of this.handlers) {
			const actionScope = this.actionScopeFor(name);
			if (actionScope === null) {
				this.handlers.delete(name);
				continue;
			}
			for (const target of entry.targets) {
				if (target !== undefined) {
					const names = groups.patterns.get(target) ?? [];
					names.push(name);
					groups.patterns.set(target, names);
				} else {
					groups[actionScope].push(name);
				}
			}
		}
		return groups;
	}

	/** null when the schema no longer declares the action. */
	private actionScopeFor(name: string): "store" | "presence" | null {
		try {
			return this.conn.schemaDictionary.getAction(name).scope;
		} catch {
			return null;
		}
	}

	private registerIfAny(names: string[]): Promise<void> {
		return names.length > 0 ? this.register(names) : Promise.resolve();
	}

	private waitForIdle(timeoutMs: number): Promise<void> {
		if (this.inFlight === 0) return Promise.resolve();
		return new Promise((resolve) => {
			let timer: ReturnType<typeof setTimeout> | undefined;
			const done = (): void => {
				clearTimeout(timer);
				this.idleWaiters.delete(done);
				resolve();
			};
			timer = setTimeout(done, timeoutMs);
			this.idleWaiters.add(done);
		});
	}

	private async register(names: string[], pattern?: string): Promise<void> {
		try {
			const dispatch = this.conn.dispatch
				? (msg: OutboundRequest) => this.conn.dispatch?.(msg)
				: (msg: OutboundRequest) => this.conn.dispatchNoRetry(msg);
			await dispatch({
				type: "ActionRegister",
				action_ids: names,
				...(pattern !== undefined ? { pattern } : {}),
			});
		} catch (err) {
			const error =
				err instanceof ZyncBaseError && err.retryable
					? err
					: mapActionError(err);
			this.emitError(error);
			throw error;
		}
	}

	private requireAction(name: string): ActionSchemaEntry {
		try {
			return this.conn.schemaDictionary.getAction(name);
		} catch (err) {
			if (err instanceof SchemaError) {
				throw new ActionValidationError(err.message);
			}
			throw err;
		}
	}

	private requireReady(): void {
		if (!this.conn.isSchemaReady()) {
			throw new ZyncBaseError("Scoped session is not ready", {
				code: ErrorCodes.SESSION_NOT_READY,
				category: "state",
				retryable: false,
			});
		}
	}

	private async handleForward(msg: ActionForward): Promise<void> {
		const name = this.actionNameFor(msg.action_id);
		if (name === null) return;
		const entry = this.handlers.get(name);
		if (!entry) return;
		// Counted before the first await, so drain() sees every forward that
		// arrived ahead of the unregister confirmation.
		this.inFlight++;
		try {
			await this.runForward(msg, name, entry.handler);
		} finally {
			this.inFlight--;
			if (this.inFlight === 0) {
				for (const done of [...this.idleWaiters]) done();
			}
		}
	}

	private async runForward(
		msg: ActionForward,
		name: string,
		handler: ActionHandler,
	): Promise<void> {
		const action = this.conn.schemaDictionary.getAction(name);
		let params: Record<string, JsonValue>;
		try {
			params = this.conn.schemaDictionary.decodeActionParams(
				action,
				msg.params,
			);
		} catch (err) {
			this.emitError(toZyncError(err, "Invalid action params", false));
			return;
		}

		const ctx = this.buildContext(msg);

		// Async actions are fire-and-forget: no reply is sent.
		if (!action.hasReturns) {
			await this.runAsyncHandler(handler, ctx, params);
			return;
		}

		const reply = await this.runSyncHandler(action, handler, ctx, params);
		this.sendReply(msg.execId, reply.ok, reply.payload);
	}

	private actionNameFor(actionId: number): string | null {
		try {
			return this.conn.schemaDictionary.getActionName(actionId);
		} catch {
			return null;
		}
	}

	private buildContext(msg: ActionForward): ActionContext {
		return {
			userId: msg.userId,
			namespace: msg.namespace,
			execId: msg.execId,
			claims: msg.claims,
		};
	}

	private async runAsyncHandler(
		handler: ActionHandler,
		ctx: ActionContext,
		params: Record<string, JsonValue>,
	): Promise<void> {
		try {
			await handler(ctx, params);
		} catch (err) {
			this.emitError(toZyncError(err, "Async action handler failed", false));
		}
	}

	private async runSyncHandler(
		action: ActionSchemaEntry,
		handler: ActionHandler,
		ctx: ActionContext,
		params: Record<string, JsonValue>,
	): Promise<{ ok: boolean; payload: unknown }> {
		try {
			const result = await handler(ctx, params);
			return {
				ok: true,
				payload: this.conn.schemaDictionary.encodeActionReturns(
					action,
					(result ?? {}) as Record<string, JsonValue>,
				),
			};
		} catch (err) {
			// Keep internal failure details worker-local; callers get a generic error.
			if (!(err instanceof ActionError)) {
				this.emitError(toZyncError(err, "Sync action failed", false));
			}
			return { ok: false, payload: actionErrorPayload(err) };
		}
	}

	private sendReply(execId: number, ok: boolean, payload: unknown): void {
		try {
			const bytes = this.conn.encodeOutbound({
				type: "ActionReply",
				execId,
				ok,
				payload,
			});
			this.conn.send(bytes);
		} catch (err) {
			this.emitError(toZyncError(err, "Failed to send action reply", false));
		}
	}
}

/**
 * Map a raw request error into the public action error classes.
 * Passes transport/authorization/readiness errors through unchanged.
 */
export function mapActionError(err: unknown): ZyncBaseError {
	if (!(err instanceof ZyncBaseError)) {
		return toZyncError(err, "Action failed", false);
	}

	switch (err.code) {
		case ErrorCodes.NO_ACTION_WORKER:
			return new NoActionWorkerError(err.message, err.requestId);
		case ErrorCodes.ACTION_TIMEOUT:
			return new ActionTimeoutError(err.message, err.requestId);
		case ErrorCodes.WORKER_DISCONNECTED:
			return new WorkerDisconnectedError(err.message, err.requestId);
		case ErrorCodes.SCHEMA_VALIDATION_FAILED:
			return new ActionValidationError(err.message, err.requestId);
		case ErrorCodes.PERMISSION_DENIED:
		case ErrorCodes.SESSION_NOT_READY:
		case ErrorCodes.REQUEST_SUPERSEDED:
		case ErrorCodes.CONNECTION_FAILED:
		case ErrorCodes.RATE_LIMITED:
		case ErrorCodes.RESOURCE_EXHAUSTED:
		case ErrorCodes.AUTH_FAILED:
		case ErrorCodes.TOKEN_EXPIRED:
			return err;
		default:
			if (err.category === "server" || err.category === "unknown") {
				return new ActionExecutionError(err.code, err.message, err.requestId);
			}
			return err;
	}
}

function actionErrorPayload(err: unknown): unknown {
	if (err instanceof ActionError) {
		return [err.code, err.message];
	}
	return [ErrorCodes.INTERNAL_ERROR, "Action handler failed"];
}
