// ZyncBaseError and ErrorCodes
import type { JsonValue } from "./types.js";

export const ErrorCodes = {
	AUTH_FAILED: "AUTH_FAILED",
	TOKEN_EXPIRED: "TOKEN_EXPIRED",
	SESSION_CLAIMS_CHANGED: "SESSION_CLAIMS_CHANGED",
	MAX_CONNECTIONS: "MAX_CONNECTIONS",
	SERVER_SHUTDOWN: "SERVER_SHUTDOWN",
	BACKPRESSURE_LIMIT: "BACKPRESSURE_LIMIT",
	SESSION_NOT_READY: "SESSION_NOT_READY",
	NAMESPACE_UNAUTHORIZED: "NAMESPACE_UNAUTHORIZED",
	PERMISSION_DENIED: "PERMISSION_DENIED",
	PRECONDITION_FAILED: "PRECONDITION_FAILED",
	COLLECTION_NOT_FOUND: "COLLECTION_NOT_FOUND",
	SCHEMA_VALIDATION_FAILED: "SCHEMA_VALIDATION_FAILED",
	UNIQUE_CONSTRAINT_VIOLATED: "UNIQUE_CONSTRAINT_VIOLATED",
	FIELD_NOT_FOUND: "FIELD_NOT_FOUND",
	INVALID_FIELD_NAME: "INVALID_FIELD_NAME",
	INVALID_ARRAY_ELEMENT: "INVALID_ARRAY_ELEMENT",
	INVALID_MESSAGE: "INVALID_MESSAGE",
	RATE_LIMITED: "RATE_LIMITED",
	RESOURCE_EXHAUSTED: "RESOURCE_EXHAUSTED",
	MESSAGE_TOO_LARGE: "MESSAGE_TOO_LARGE",
	CONNECTION_FAILED: "CONNECTION_FAILED",
	CLIENT_DISCONNECT: "CLIENT_DISCONNECT",
	RETRIES_EXHAUSTED: "RETRIES_EXHAUSTED",
	TIMEOUT: "TIMEOUT",
	INTERNAL_ERROR: "INTERNAL_ERROR",
	ENGINE_UNHEALTHY: "ENGINE_UNHEALTHY",
	INVALID_PATH: "INVALID_PATH",
	BATCH_TOO_LARGE: "BATCH_TOO_LARGE",
	RESPONSE_TOO_LARGE: "RESPONSE_TOO_LARGE",
	REQUEST_SUPERSEDED: "REQUEST_SUPERSEDED",
	NAMESPACE_SWITCH_REJECTED: "NAMESPACE_SWITCH_REJECTED",
	IMMUTABLE_FIELD: "IMMUTABLE_FIELD",
	INVALID_MESSAGE_FORMAT: "INVALID_MESSAGE_FORMAT",
	INVALID_MESSAGE_TYPE: "INVALID_MESSAGE_TYPE",
	SUBSCRIPTION_NOT_FOUND: "SUBSCRIPTION_NOT_FOUND",
	NO_ACTION_WORKER: "NO_ACTION_WORKER",
	ACTION_TIMEOUT: "ACTION_TIMEOUT",
	WORKER_DISCONNECTED: "WORKER_DISCONNECTED",
} as const;

interface ZyncBaseErrorOptions {
	code: string;
	category: string;
	retryable: boolean;
	retryAfter?: number;
	requestId?: number;
	path?: string[];
	details?: Record<string, JsonValue>;
}

function deriveCategory(code: string): {
	category: string;
	retryable: boolean;
} {
	switch (code) {
		case ErrorCodes.AUTH_FAILED:
		case ErrorCodes.TOKEN_EXPIRED:
			return { category: "authentication", retryable: false };

		case ErrorCodes.SESSION_CLAIMS_CHANGED:
			// The server closes after replying so the client reconnects and
			// re-authorizes every registration with the new claims.
			return { category: "authentication", retryable: true };

		case ErrorCodes.NAMESPACE_UNAUTHORIZED:
		case ErrorCodes.PERMISSION_DENIED:
			return { category: "authorization", retryable: false };

		case ErrorCodes.SESSION_NOT_READY:
		case ErrorCodes.REQUEST_SUPERSEDED:
		case ErrorCodes.NAMESPACE_SWITCH_REJECTED:
		case ErrorCodes.SUBSCRIPTION_NOT_FOUND:
		case ErrorCodes.NO_ACTION_WORKER:
		case ErrorCodes.PRECONDITION_FAILED:
			return { category: "state", retryable: false };

		case ErrorCodes.MAX_CONNECTIONS:
			return { category: "rate_limit", retryable: true };

		case ErrorCodes.SERVER_SHUTDOWN:
			return { category: "server", retryable: true };

		case ErrorCodes.BACKPRESSURE_LIMIT:
			return { category: "network", retryable: true };

		case ErrorCodes.RATE_LIMITED:
			return { category: "rate_limit", retryable: true };

		case ErrorCodes.ACTION_TIMEOUT:
		case ErrorCodes.WORKER_DISCONNECTED:
			// Server category, but action calls are never auto-retried.
			return { category: "server", retryable: false };

		case ErrorCodes.RESOURCE_EXHAUSTED:
			// A subscription cap stays reached until others are released.
			return { category: "server", retryable: false };

		case ErrorCodes.INTERNAL_ERROR:
			return { category: "server", retryable: true };

		case ErrorCodes.ENGINE_UNHEALTHY:
			return { category: "server", retryable: true };

		case ErrorCodes.SCHEMA_VALIDATION_FAILED:
		case ErrorCodes.UNIQUE_CONSTRAINT_VIOLATED:
		case ErrorCodes.FIELD_NOT_FOUND:
		case ErrorCodes.INVALID_FIELD_NAME:
		case ErrorCodes.INVALID_ARRAY_ELEMENT:
		case ErrorCodes.INVALID_MESSAGE:
		case ErrorCodes.COLLECTION_NOT_FOUND:
		case ErrorCodes.IMMUTABLE_FIELD:
		case ErrorCodes.INVALID_MESSAGE_FORMAT:
		case ErrorCodes.INVALID_MESSAGE_TYPE:
			return { category: "validation", retryable: false };

		case ErrorCodes.CONNECTION_FAILED:
		case ErrorCodes.TIMEOUT:
			return { category: "network", retryable: true };

		case ErrorCodes.CLIENT_DISCONNECT:
		case ErrorCodes.RETRIES_EXHAUSTED:
			return { category: "network", retryable: false };

		case ErrorCodes.INVALID_PATH:
		case ErrorCodes.BATCH_TOO_LARGE:
		case ErrorCodes.MESSAGE_TOO_LARGE:
		case ErrorCodes.RESPONSE_TOO_LARGE:
			return { category: "client", retryable: false };

		default:
			return { category: "unknown", retryable: false };
	}
}

export class ZyncBaseError extends Error {
	code: string;
	category: string;
	retryable: boolean;
	retryAfter?: number;
	requestId?: number;
	path?: string[];
	details?: Record<string, JsonValue>;

	constructor(message: string, options: ZyncBaseErrorOptions) {
		super(message);
		this.name = "ZyncBaseError";
		this.code = options.code;
		this.category = options.category;
		this.retryable = options.retryable;
		this.retryAfter = options.retryAfter;
		this.requestId = options.requestId;
		this.path = options.path;
		this.details = options.details;

		// Restore prototype chain for instanceof checks
		Object.setPrototypeOf(this, new.target.prototype);
	}

	static fromServerResponse(payload: {
		code: string;
		message: string;
		retryAfter?: number;
		requestId?: number;
		path?: string[];
		details?: Record<string, JsonValue>;
	}): ZyncBaseError {
		const { category, retryable } = deriveCategory(payload.code);
		if (payload.code === ErrorCodes.AUTH_FAILED) {
			return new AuthRequiredError(payload.message, {
				retryAfter: payload.retryAfter,
				requestId: payload.requestId,
				path: payload.path,
				details: payload.details,
			});
		}
		return new ZyncBaseError(payload.message, {
			code: payload.code,
			category,
			retryable,
			retryAfter: payload.retryAfter,
			requestId: payload.requestId,
			path: payload.path,
			details: payload.details,
		});
	}
}

/**
 * Authentication is missing or rejected: do not retry until credentials
 * change. Every SDK-produced `AUTH_FAILED` is an `AuthRequiredError`; throw
 * one from a `tokenProvider` during ticket acquisition to stop the client
 * the same way (on refresh, any throw only emits `tokenExpired`).
 */
export class AuthRequiredError extends ZyncBaseError {
	constructor(
		message: string,
		options?: Omit<ZyncBaseErrorOptions, "code" | "category" | "retryable">,
	) {
		super(message, {
			...options,
			code: ErrorCodes.AUTH_FAILED,
			category: "authentication",
			retryable: false,
		});
		this.name = "AuthRequiredError";
	}
}

/** Wrap an unknown thrown value as an INTERNAL_ERROR ZyncBaseError. */
export function toZyncError(
	err: unknown,
	fallback: string,
	retryable = true,
): ZyncBaseError {
	if (err instanceof ZyncBaseError) return err;
	if (err instanceof SchemaError) {
		const code =
			err.code === "TABLE_NOT_FOUND"
				? ErrorCodes.COLLECTION_NOT_FOUND
				: err.code;
		if (
			code === ErrorCodes.FIELD_NOT_FOUND ||
			code === ErrorCodes.COLLECTION_NOT_FOUND ||
			code === ErrorCodes.INVALID_PATH ||
			code === ErrorCodes.INVALID_MESSAGE_FORMAT
		) {
			return new ZyncBaseError(err.message, {
				code,
				category: code === ErrorCodes.INVALID_PATH ? "client" : "validation",
				retryable: false,
			});
		}
	}
	return new ZyncBaseError(err instanceof Error ? err.message : fallback, {
		code: ErrorCodes.INTERNAL_ERROR,
		category: "server",
		retryable,
	});
}

/** Wrap an unknown thrown value as a CONNECTION_FAILED ZyncBaseError. */
export function toConnectionError(
	err: unknown,
	fallback: string,
): ZyncBaseError {
	if (err instanceof ZyncBaseError) return err;
	return new ZyncBaseError(err instanceof Error ? err.message : fallback, {
		code: ErrorCodes.CONNECTION_FAILED,
		category: "network",
		retryable: true,
	});
}

/** Read a failed HTTP response's error body, falling back to the supplied defaults. */
export async function parseErrorResponse(
	response: Response,
	fallback: { code: string; message: string },
): Promise<never> {
	let code = fallback.code;
	let message = fallback.message;
	try {
		const body = (await response.json()) as {
			code?: string;
			message?: string;
		};
		if (body.code) code = body.code;
		if (body.message) message = body.message;
	} catch {}
	throw ZyncBaseError.fromServerResponse({ code, message });
}

/** True when a conditional write lost a race (`PRECONDITION_FAILED`). */
export function isConflict(
	error: unknown,
): error is ZyncBaseError & { code: typeof ErrorCodes.PRECONDITION_FAILED } {
	return (
		error instanceof ZyncBaseError &&
		error.code === ErrorCodes.PRECONDITION_FAILED
	);
}

/** True when a write violated a schema unique constraint. */
export function isUniqueViolation(error: unknown): error is ZyncBaseError & {
	code: typeof ErrorCodes.UNIQUE_CONSTRAINT_VIOLATED;
} {
	return (
		error instanceof ZyncBaseError &&
		error.code === ErrorCodes.UNIQUE_CONSTRAINT_VIOLATED
	);
}

/** Error thrown by SchemaDictionary when a lookup fails. */
export class SchemaError extends Error {
	constructor(
		message: string,
		public readonly code:
			| "TABLE_NOT_FOUND"
			| "FIELD_NOT_FOUND"
			| "ACTION_NOT_FOUND"
			| "INVALID_PATH"
			| "INVALID_MESSAGE_FORMAT",
	) {
		super(message);
		this.name = "SchemaError";
		Object.setPrototypeOf(this, SchemaError.prototype);
	}
}

// Action errors

/** No connected worker is registered for the action in the bound namespace. */
export class NoActionWorkerError extends ZyncBaseError {
	constructor(message: string, requestId?: number) {
		super(message, {
			code: ErrorCodes.NO_ACTION_WORKER,
			category: "state",
			retryable: false,
			requestId,
		});
		this.name = "NoActionWorkerError";
	}
}

/** Worker failed to reply before the server deadline; the action may still execute. */
export class ActionTimeoutError extends ZyncBaseError {
	constructor(message: string, requestId?: number) {
		super(message, {
			code: ErrorCodes.ACTION_TIMEOUT,
			category: "server",
			retryable: false,
			requestId,
		});
		this.name = "ActionTimeoutError";
	}
}

/** Worker disconnected while processing a sync action; it may have partially executed. */
export class WorkerDisconnectedError extends ZyncBaseError {
	constructor(message: string, requestId?: number) {
		super(message, {
			code: ErrorCodes.WORKER_DISCONNECTED,
			category: "server",
			retryable: false,
			requestId,
		});
		this.name = "WorkerDisconnectedError";
	}
}

/** Input params or worker return payload violated schema constraints. */
export class ActionValidationError extends ZyncBaseError {
	constructor(message: string, requestId?: number) {
		super(message, {
			code: ErrorCodes.SCHEMA_VALIDATION_FAILED,
			category: "validation",
			retryable: false,
			requestId,
		});
		this.name = "ActionValidationError";
	}
}

/** Worker threw an application-level ActionError carrying a custom code. */
export class ActionExecutionError extends ZyncBaseError {
	constructor(code: string, message: string, requestId?: number) {
		super(message, {
			code,
			category: "server",
			retryable: false,
			requestId,
		});
		this.name = "ActionExecutionError";
	}
}

/**
 * Lifecycle listeners are application callbacks. A throw must not break the
 * connection state machine or re-enter the error event.
 */
export function reportListenerError(event: string, err: unknown): void {
	console.error(`[ZyncBase] "${event}" listener failed:`, err);
}

/** Error thrown by worker handlers to send a structured error back to the caller. */
export class ActionError extends Error {
	readonly code: string;

	constructor(code: string, message: string) {
		super(message);
		this.name = "ActionError";
		this.code = code;
		Object.setPrototypeOf(this, ActionError.prototype);
	}
}
