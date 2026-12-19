// Wire protocol type definitions
// Source of truth: specs/implementation/wire-protocol.md (ADR-008)
import type { ZyncBaseError } from "./errors";

// ─── Primitive / utility types ───────────────────────────────────────────────

export type JsonValue =
	| string
	| number
	| boolean
	| null
	| Uint8Array
	| JsonValue[]
	| { [key: string]: JsonValue };

/** A data address: dot-notation string or string array. */
export type Path = string | string[];

// ─── Schema-derived types ────────────────────────────────────────────────────

/**
 * Permissive schema fallback: any collection, any field, any value.
 * Generated schema types (see `bunx -p @zyncbase/client zyncbase-generate`) satisfy it.
 */
export type SchemaLike = Record<string, Record<string, unknown>>;

/** True when `S` is the permissive fallback rather than a generated schema. */
export type IsLooseSchema<S> = string extends keyof S ? true : false;

/** Collection names declared by a schema. */
export type CollectionsOf<S> = keyof S & string;

/** Document shape declared by a schema, without server-issued columns. */
export type DocumentOf<S, C extends keyof S & string> = S[C];

/** Document row as returned by reads: schema fields plus the server-issued columns. */
export type DocumentRowOf<S, C extends keyof S & string> = S[C] & {
	id: string;
	/** `users.id` of the connection that created the row; a user row owns itself. */
	owner_id: string;
	/** Unix time in microseconds. Provisional on an optimistic row. */
	created_at: number;
	/** Unix time in microseconds. Provisional on an optimistic row. */
	updated_at: number;
};

/** Types written as whole values — field paths never descend into these. */
type WholeValue = readonly unknown[] | Uint8Array;

/** Whether a field's value is an addressable nested object. */
type IsNested<T> =
	NonNullable<T> extends WholeValue
		? false
		: NonNullable<T> extends object
			? true
			: false;

/** Dot-joined field paths beneath a document shape ("address.city"). */
type DotFieldPaths<T> = {
	[K in keyof T & string]:
		| K
		| (IsNested<T[K]> extends true
				? `${K}.${DotFieldPaths<NonNullable<T[K]>>}`
				: never);
}[keyof T & string];

/** Every addressable path in a typed schema: dot strings and 3-segment tuples. */
type SchemaPath<S> = {
	[C in CollectionsOf<S>]:
		| C
		| `${C}.${string}`
		| [C, string]
		| `${C}.${string}.${DotFieldPaths<S[C]>}`
		| [C, string, DotFieldPaths<S[C]>];
}[CollectionsOf<S>];

type GetPath<S> = IsLooseSchema<S> extends true ? Path : SchemaPath<S>;

/** Paths addressing a document or field (writes need depth 2 or more). */
type WritePath<S> =
	IsLooseSchema<S> extends true
		? Path
		: Exclude<SchemaPath<S>, CollectionsOf<S>>;

/** Paths addressing exactly one document (collection + id). */
type DocumentPath<S> =
	IsLooseSchema<S> extends true
		? Path
		: {
				[C in CollectionsOf<S>]: `${C}.${string}` | [C, string];
			}[CollectionsOf<S>];

/** Marker for a dot-string path with more segments than the operation accepts. */
type InvalidPathError = { readonly __zyncbaseInvalidPath: true };

/**
 * Rejects dot-string paths with three or more segments. Document ids cannot
 * contain dots, so a second dot is always a field path, never an id.
 */
type CheckDocumentDepth<P> = [
	Extract<P, `${string}.${string}.${string}`>,
] extends [never]
	? unknown
	: InvalidPathError;

/**
 * Rejects dot-string increment paths whose id segment is not a single segment
 * or whose remaining field path does not resolve to a number.
 */
type CheckIncrementPath<S extends object, P> =
	IsLooseSchema<S> extends true
		? unknown
		: P extends `${infer C}.${infer Id}.${infer F}`
			? C extends keyof S
				? Id extends `${string}.${string}`
					? InvalidPathError
					: [DotValue<S[C], F>] extends [never]
						? InvalidPathError
						: number extends NonNullable<DotValue<S[C], F>>
							? unknown
							: InvalidPathError
				: InvalidPathError
			: unknown;

/** Value type at a dot-joined field path. */
type DotValue<T, P extends string> = P extends `${infer H}.${infer R}`
	? H extends keyof T
		? IsNested<T[H]> extends true
			? DotValue<NonNullable<T[H]>, R>
			: never
		: never
	: P extends keyof T
		? T[P]
		: never;

/** Value returned by `get` at a path. */
type GetValue<S, P> =
	IsLooseSchema<S> extends true
		? JsonValue | null | undefined
		: P extends readonly [
					infer C extends string,
					string,
					infer F extends string,
				]
			? C extends keyof S
				? DotValue<S[C], F> | undefined
				: never
			: P extends readonly [infer C extends string, string]
				? C extends keyof S
					? DocumentRowOf<S, C> | null
					: never
				: P extends string
					? P extends `${infer C}.${infer R}`
						? C extends keyof S
							? R extends `${string}.${infer F}`
								? [DotValue<S[C], F>] extends [never]
									? PathError
									: DotValue<S[C], F> | undefined
								: DocumentRowOf<S, C> | null
							: never
						: P extends keyof S
							? DocumentRowOf<S, P>[]
							: never
					: never;

/**
 * Marker for a dot-string path whose field segment does not resolve. The call
 * itself still compiles (`${collection}.${string}` covers doc-level ids), but
 * the result is unusable — assigning it forces the typo into the open.
 */
type PathError = { readonly __zyncbaseUnknownFieldPath: true };

/** Recursively optional value; whole values (arrays, bytes) stay intact. */
type DeepPartial<T> = T extends WholeValue
	? T
	: T extends object
		? { [K in keyof T]?: DeepPartial<T[K]> }
		: T;

/** Value accepted by a document-level `set`: a partial upsert on an existing row. */
type DocumentSetValue<S, C extends keyof S & string> = DeepPartial<
	DocumentOf<S, C>
>;

/** Value accepted by `set` at a path. */
type SetValue<S, P> =
	IsLooseSchema<S> extends true
		? JsonValue
		: P extends readonly [
					infer C extends string,
					string,
					infer F extends string,
				]
			? C extends keyof S
				? DotValue<S[C], F> | null
				: never
			: P extends readonly [infer C extends string, string]
				? C extends keyof S
					? DocumentSetValue<S, C>
					: never
				: P extends string
					? P extends `${infer C}.${infer R}`
						? C extends keyof S
							? R extends `${string}.${infer F}`
								? DotValue<S[C], F> | null
								: DocumentSetValue<S, C>
							: never
						: never
					: never;

/** Value accepted by `create` for a collection. */
type CreateValue<S, C extends keyof S & string> =
	IsLooseSchema<S> extends true ? JsonValue : S[C];

/** Row shape returned by `query`, `queryOne`, `queryAll`, and `subscribe`. */
export type RowOf<S, C extends string> =
	IsLooseSchema<S> extends true
		? JsonValue
		: C extends keyof S
			? DocumentRowOf<S, C>
			: JsonValue;

/** Connection lifecycle status as exposed by `client.status` and `statusChange`. */
export type ConnectionStatus =
	| "connecting"
	| "connected"
	| "reconnecting"
	| "disconnected";

/** Payload of the `disconnected` event — why the connection ended and what comes next. */
export interface DisconnectDetail {
	/** Machine-readable cause; always set. */
	code: string;
	/** Human-readable text from the server, when it sent one. */
	reason: string;
	/** ZyncBaseError category, for existing retry logic. */
	category: string;
	/** Whether the SDK reconnects on normal backoff. */
	retryable: boolean;
	/** Reconnect attempts made before giving up. */
	attempt: number;
}

/** Connection state plus restore completion, emitted as `syncStatus`. */
export interface SyncStatus {
	status: ConnectionStatus;
	/** Restored and current; implies `status === "connected"`. */
	synced: boolean;
}

/** Typed event map — `client.on` and `client.off` are keyed by this. */
export interface ClientEvents {
	connected: () => void;
	reconnected: () => void;
	synced: () => void;
	/** Fires when `status` or `synced` changes; never twice with the same value. */
	syncStatus: (status: SyncStatus) => void;
	disconnected: (detail: DisconnectDetail) => void;
	reconnecting: (attempt: number, delayMs: number) => void;
	schemaChange: (detail: SchemaChangeDetail) => void;
	error: (error: ZyncBaseError) => void;
	tokenExpired: () => void;
	statusChange: (status: ConnectionStatus, detail: StatusDetail) => void;
}

/** Lifecycle events emitted by the Connection Manager. */
export type LifecycleEvent = keyof ClientEvents;

// ─── Client configuration ────────────────────────────────────────────────────

/**
 * `tokenProvider` supplies the token for every ticket and in-place refresh.
 * Resolving `null` means the user has no session: at ticket acquisition the
 * client stops with a non-retryable `AuthRequiredError` (`AUTH_FAILED`), and
 * on refresh it ends the session at once instead of waiting out the grace
 * window. Throwing an `AuthRequiredError` stops ticket acquisition the same
 * way; on refresh any throw only emits `tokenExpired`. At ticket acquisition
 * a plain `Error` is transient (`CONNECTION_FAILED`, retried on backoff),
 * while a thrown `ZyncBaseError` is used as-is, keeping its `retryable`
 * value. Call `client.signOut()` to disconnect and forget the anonymous
 * subject. A `token` next to a provider covers the first ticket only.
 */
export type AuthConfig =
	| { token: string }
	| { tokenProvider: () => Promise<string | null>; token?: string }
	| { anonymous: true };

export interface TicketResponse {
	ticket: string;
	expiresAt: number;
}

export interface ClientOptions {
	/**
	 * Server URL: `ws:`/`wss:`, or `http:`/`https:`, which map to them. In a
	 * browser it may be relative (for example `"/ws"`) and resolves against the
	 * page, with `/auth/ticket` on the same origin. Outside a browser a relative
	 * URL fails at `connect()`, so server-side rendering can still import a
	 * module that creates the client.
	 */
	url: string;
	auth?: AuthConfig;
	storeNamespace?: string | null; // default: 'public'; null skips the store scope
	presenceNamespace?: string | null; // default: same as storeNamespace
	reconnect?: boolean; // default: true
	reconnectDelay?: number; // ms, default: 1000
	maxReconnectDelay?: number; // ms, default: 30_000
	maxReconnectAttempts?: number; // default: Infinity
	reconnectJitter?: boolean; // default: true
	liveness?: {
		enabled?: boolean; // default: true
		intervalMs?: number; // default: 15_000; minimum: 1_000
		timeoutMs?: number; // default: 10_000; range: 1..2_147_483_647
	};
	writeTimeoutMs?: number; // default: 30_000; range: 1..2_147_483_647 — reject a write whose outcome has not arrived
	retryRateLimits?: boolean; // default: true — auto-retry RATE_LIMITED
	retryServerErrors?: boolean; // default: true — auto-retry INTERNAL_ERROR, ENGINE_UNHEALTHY
	maxServerRetries?: number; // default: 3 — max attempts for server errors
	debug?: boolean; // default: false
}

/**
 * Options for `client.connect()`. A second call while an attempt is in flight
 * joins the same attempt.
 */
export interface ConnectOptions {
	/**
	 * Give up after this many milliseconds: `connect()` rejects with `TIMEOUT`
	 * and the client disconnects instead of retrying in the background.
	 */
	timeoutMs?: number;
	/** Aborting rejects `connect()` with the signal's reason and disconnects. */
	signal?: AbortSignal;
}

/** Detail of a `schemaChange` event: the server's schema changed between connections. */
export interface SchemaChangeDetail {
	/** Schema version of the previous connection. */
	previousVersion: string;
	/** Schema version the server sent now. A higher major version means stored data changed shape. */
	version: string;
}

export interface StatusDetail {
	previousStatus: ConnectionStatus;
	retryCount: number;
	retryIn: number | null;
	error?: ZyncBaseError;
}

// ─── SDK-side query types (Prisma-style, encoded to wire tuples before sending) ──

export type SortDirection = "asc" | "desc";

/** A single sort clause with exactly one field and one direction. */
export type SortClause = Readonly<Record<string, SortDirection>>;

export interface QueryOptions {
	where?: Record<string, JsonValue | Record<string, JsonValue> | JsonValue[]>; // e.g. { age: { gte: 18 }, or: [...] }
	orderBy?: readonly SortClause[]; // e.g. [{ created_at: 'desc' }] — array order defines precedence
	limit?: number;
	after?: string; // opaque cursor token
}

// ─── Schema-checked query types ──────────────────────────────────────────────

/** Operand object for one field predicate; operators are filtered by value type. */
export type WhereOperators<V> = {
	eq?: V;
	ne?: V;
	in?: readonly V[];
	notIn?: readonly V[];
	isNull?: boolean;
	isNotNull?: boolean;
} & (V extends number ? { gt?: V; gte?: V; lt?: V; lte?: V } : unknown) &
	(V extends string
		? { contains?: string; startsWith?: string; endsWith?: string }
		: unknown) &
	(V extends readonly unknown[] ? { contains?: unknown } : unknown);

/** Dot-joined leaf field paths beneath a document shape (objects are containers). */
type LeafDotFieldPaths<T> = {
	[K in keyof T & string]: IsNested<T[K]> extends true
		? `${K}.${LeafDotFieldPaths<NonNullable<T[K]>>}`
		: K;
}[keyof T & string];

/** Leaf field paths whose value is a mutable number, eligible for `increment`. */
export type NumericLeafFieldPaths<T> = {
	[K in LeafDotFieldPaths<T>]: [NonNullable<DotValue<T, K>>] extends [never]
		? never
		: number extends NonNullable<DotValue<T, K>>
			? K
			: never;
}[LeafDotFieldPaths<T>];

/** Paths addressing one numeric field of one document. */
type NumericPath<S> =
	IsLooseSchema<S> extends true
		? Path
		: {
				[C in CollectionsOf<S>]: NumericLeafFieldPaths<S[C]> extends never
					? never
					:
							| `${C}.${string}.${NumericLeafFieldPaths<S[C]>}`
							| [C, string, NumericLeafFieldPaths<S[C]>];
			}[CollectionsOf<S>];

/** System columns present on every stored document and therefore queryable. */
type ImplicitQueryFields = {
	id: string;
	created_at: number;
	updated_at: number;
};

/** The document as seen by `where`/`orderBy`: schema fields plus system columns. */
type TypedQueryDocument<S extends object, C extends keyof S & string> = S[C] &
	ImplicitQueryFields;

/** Doc ids support equality/membership only; text operators are server-rejected. */
type IdOperators = {
	eq?: string;
	ne?: string;
	in?: readonly string[];
	notIn?: readonly string[];
	isNull?: boolean;
	isNotNull?: boolean;
};

/** Schema fields cannot be named "id" (schema-grammar), so this key is unambiguous. */
type WhereCondition<T, P extends string> = P extends "id"
	? IdOperators
	: WhereOperators<NonNullable<DotValue<T, P>>>;

/** Field predicates for a collection, keyed by dot path. */
export type TypedWhere<S extends object, C extends keyof S & string> = {
	[P in LeafDotFieldPaths<TypedQueryDocument<S, C>>]?:
		| NonNullable<DotValue<TypedQueryDocument<S, C>, P>>
		| null
		| WhereCondition<TypedQueryDocument<S, C>, P>;
} & { or?: TypedWhere<S, C>[] };

/** Extract the collection name from a write path. */
type CollectionOfPath<S, P> = P extends readonly [
	infer C extends string,
	...unknown[],
]
	? C
	: P extends `${infer C}.${string}`
		? C
		: CollectionsOf<S>;

/** Options every store write accepts. */
export type WriteOptions = {
	/**
	 * Show the write in subscriptions and listens before it commits, marked
	 * pending, and revert it if it fails. Default true; writes with `if` are
	 * never shown early.
	 */
	optimistic?: boolean;
};

/** Options for conditional writes; `if` is checked against the stored row at commit. */
export type ConditionalWriteOptions<
	S extends object = SchemaLike,
	P = Path,
> = WriteOptions & {
	if?: IsLooseSchema<S> extends true
		? QueryOptions["where"]
		: TypedWhere<S, Extract<CollectionOfPath<S, P>, keyof S & string>>;
};

/** Options for atomic increments. */
export type IncrementOptions<
	S extends object = SchemaLike,
	P = Path,
> = WriteOptions & {
	if?: IsLooseSchema<S> extends true
		? QueryOptions["where"]
		: TypedWhere<S, Extract<CollectionOfPath<S, P>, keyof S & string>>;
};

/** One sort clause: exactly one leaf field path and one direction. */
export type TypedOrderClause<S extends object, C extends keyof S & string> = {
	[P in LeafDotFieldPaths<TypedQueryDocument<S, C>>]: {
		[K in P]: SortDirection;
	} & {
		[K in Exclude<LeafDotFieldPaths<TypedQueryDocument<S, C>>, P>]?: never;
	};
}[LeafDotFieldPaths<TypedQueryDocument<S, C>>];

/** Query options checked against a collection's fields. */
export type TypedQueryOptions<S extends object, C extends keyof S & string> = {
	where?: TypedWhere<S, C>;
	orderBy?: readonly TypedOrderClause<S, C>[];
	limit?: number;
	after?: string;
};

export type QueryOptionsFor<S extends object, C extends keyof S & string> =
	IsLooseSchema<S> extends true ? QueryOptions : TypedQueryOptions<S, C>;

/** Query options without pagination controls. */
export type QueryOneOptions = Omit<QueryOptions, "limit" | "after">;

/** Schema-checked query options without pagination controls. */
export type QueryOneOptionsFor<
	S extends object,
	C extends keyof S & string,
> = Omit<QueryOptionsFor<S, C>, "limit" | "after">;

/** Pagination and cancellation controls added by `store.queryAll`. */
export type QueryAllControls = {
	/**
	 * Rows requested per page (`1..10_000`; default `1_000`). Halved
	 * automatically when the server answers `RESPONSE_TOO_LARGE`.
	 */
	pageSize?: number;
	/**
	 * Maximum total rows allowed before throwing `RESOURCE_EXHAUSTED`
	 * (default `Infinity`).
	 */
	maxRows?: number;
	/** Cancels pagination; the promise rejects with the signal's reason. */
	signal?: AbortSignal;
};

/** Options accepted by `store.queryAll`. */
export type QueryAllOptions = QueryOneOptions & QueryAllControls;

/** Schema-checked options accepted by `store.queryAll`. */
export type QueryAllOptionsFor<
	S extends object,
	C extends keyof S & string,
> = QueryOneOptionsFor<S, C> & QueryAllControls;

/** Untyped batch operation used by the permissive `SchemaLike` fallback. */
type LooseBatchOperation =
	| { op: "set"; path: Path; value?: JsonValue; if?: QueryOptions["where"] }
	| { op: "remove"; path: Path; if?: QueryOptions["where"] }
	| { op: "increment"; path: Path; by: number; if?: QueryOptions["where"] };

/** Batch operations for one collection, checked against its document shape. */
type CollectionBatchOperation<S extends object, C extends CollectionsOf<S>> = (
	| {
			op: "set";
			path: readonly [C, string] | `${C}.${string}`;
			value: DocumentSetValue<S, C>;
	  }
	| (DotFieldPaths<S[C]> extends never
			? never
			: {
					[F in DotFieldPaths<S[C]>]: {
						op: "set";
						path: readonly [C, string, F] | `${C}.${string}.${F}`;
						value: DotValue<S[C], F> | null;
					};
				}[DotFieldPaths<S[C]>])
	| {
			op: "remove";
			path: readonly [C, string] | `${C}.${string}`;
	  }
	| (NumericLeafFieldPaths<S[C]> extends never
			? never
			: {
					op: "increment";
					path:
						| readonly [C, string, NumericLeafFieldPaths<S[C]>]
						| `${C}.${string}.${NumericLeafFieldPaths<S[C]>}`;
					by: number;
				})
) & { if?: TypedWhere<S, C> };

type StrictBatchOperation<S extends object> = {
	[C in CollectionsOf<S>]: CollectionBatchOperation<S, C>;
}[CollectionsOf<S>];

/** One atomic batch write, constrained by `S` when it is a generated schema. */
export type BatchOperation<S extends object = SchemaLike> =
	IsLooseSchema<S> extends true ? LooseBatchOperation : StrictBatchOperation<S>;

/** Rewrites an op whose dot-string path cannot address a document or field. */
type ValidateBatchOp<S extends object, Op> =
	IsLooseSchema<S> extends true
		? Op
		: Op extends {
					op: "remove";
					path: infer P;
				}
			? P extends `${string}.${string}.${string}`
				? { op: "remove"; path: InvalidPathError }
				: Op
			: Op extends { op: "set"; path: infer P; value: infer V }
				? P extends `${infer C}.${infer R}`
					? C extends keyof S
						? R extends `${string}.${infer F}`
							? [DotValue<S[C], F>] extends [never]
								? { op: "set"; path: InvalidPathError }
								: V extends DotValue<S[C], F> | null
									? Op
									: { op: "set"; path: InvalidPathError }
							: Op
						: { op: "set"; path: InvalidPathError }
					: Op
				: Op extends { op: "increment"; path: infer P }
					? CheckIncrementPath<S, P> extends InvalidPathError
						? { op: "increment"; path: InvalidPathError }
						: Op
					: Op;

/** Marker returned by the batch path check when an operation path cannot resolve. */
type InvalidBatchError = { readonly __zyncbaseInvalidBatchPath: true };

/**
 * Validates every element once, at the union level: a single pass over
 * `Ops[number]` keeps big-schema typechecking cheap.
 */
type CheckBatchOps<
	S extends object,
	Ops extends readonly BatchOperation<S>[],
> = [ValidateBatchOp<S, Ops[number]>] extends [Ops[number]]
	? Ops
	: InvalidBatchError;

/** Consumer lifecycle controls for `store.subscribe` and `store.listen`. */
export interface SubscriptionOptions {
	/** Aborting detaches this consumer (idempotent; resolves `ready` without calling `onError`). */
	signal?: AbortSignal;
	/** Called on initial registration failure, `client.disconnect()` while pending, or fatal replay drop. */
	onError?: (error: ZyncBaseError) => void;
}

/** Handle returned by `store.subscribe`. */
export interface SubscriptionHandle<
	S extends object = SchemaLike,
	C extends string = string,
> {
	/** Detach this consumer; its callback stops firing synchronously. Idempotent. */
	unsubscribe(): void;
	/** Appends the next page; waits for `ready` if still establishing. No-op when disposed. */
	loadMore(): Promise<void>;
	/** Whether more pages exist; `false` before ack. */
	readonly hasMore: boolean;
	/** Current sorted results; `[]` before the first delivery. */
	getSnapshot(): RowOf<S, C>[];
	/** Ids of rows in the current results that show a write not yet committed. */
	readonly pendingIds: ReadonlySet<string>;
	/** True once detached by `unsubscribe()`, `signal`, failure, `disconnect()`, or replay drop. */
	readonly disposed: boolean;
	/** Last registration, disconnect, or replay error for this handle, or `null`. */
	readonly error: ZyncBaseError | null;
	/**
	 * Resolves on ack or early `unsubscribe()`/`abort`; rejects on definitive
	 * establishment failure (after `establishLoop` stops retrying) or
	 * `client.disconnect()` while pending. Interim retries across scope switches
	 * or reconnects keep `ready` pending. Marked handled internally so
	 * `onError`-only callers never hit unhandled rejections.
	 */
	readonly ready: Promise<void>;
}

/** Handle returned by `store.listen`. */
export interface ListenHandle<S extends object = SchemaLike, P = Path> {
	/** Detach this consumer; its callback stops firing synchronously. Idempotent. */
	unlisten(): void;
	/** Last value delivered to callbacks for this path; `undefined` before the first. */
	getSnapshot(): GetValue<S, P> | undefined;
	/** Whether the current value shows a write not yet committed. */
	readonly isPending: boolean;
	/** True once detached by `unlisten()`, `signal`, failure, `disconnect()`, or replay drop. */
	readonly disposed: boolean;
	/** Last registration, disconnect, or replay error for this handle, or `null`. */
	readonly error: ZyncBaseError | null;
	/** Same settlement semantics as `SubscriptionHandle.ready`. */
	readonly ready: Promise<void>;
}

/** Second callback argument of `store.subscribe`. */
export interface SubscriptionMeta {
	/** Ids of delivered rows that show a write not yet committed. */
	pending: ReadonlySet<string>;
}

/** Second callback argument of `store.listen`. */
export interface ListenMeta {
	/** Whether the delivered value shows a write not yet committed. */
	pending: boolean;
}

// ─── Store interface ──────────────────────────────────────────────────────────

export interface Store<S extends object = SchemaLike> {
	/** Set a value at a specific path. Resolves when the write commits. */
	set<const P extends WritePath<S>>(
		path: P,
		value: SetValue<S, P>,
		options?: ConditionalWriteOptions<S, P>,
	): Promise<void>;
	/** Remove a document. Resolves when the write commits. */
	remove<const P extends DocumentPath<S>>(
		path: P & CheckDocumentDepth<P>,
		options?: ConditionalWriteOptions<S, P>,
	): Promise<void>;
	/**
	 * Atomically add `by` to an integer field. Resolves when the write commits.
	 * Use `if` to make the update conditional on the current row.
	 */
	increment<const P extends NumericPath<S>>(
		path: P & CheckIncrementPath<S, P>,
		by: number,
		options?: IncrementOptions<S, P>,
	): Promise<void>;
	/** Create a document with an auto-generated UUIDv7. Resolves with the ID when the write commits. */
	create<C extends CollectionsOf<S>>(
		collection: C,
		value: CreateValue<S, C>,
		options?: WriteOptions,
	): Promise<string>;
	/** Get the committed value(s) in a one-off read; local pending writes are not applied. */
	get<const P extends GetPath<S>>(path: P): Promise<GetValue<S, P>>;
	/** Listen for changes at a path; returns the handle synchronously, `handle.ready` settles with registration. */
	listen<const P extends WritePath<S>>(
		path: P,
		callback: (value: GetValue<S, P>, meta: ListenMeta) => void,
		controls?: SubscriptionOptions,
	): ListenHandle<S, P>;
	/** Subscribe to a collection with complex queries; returns the handle synchronously, `handle.ready` settles on server acknowledgement. */
	subscribe<C extends CollectionsOf<S>>(
		collection: C,
		options: QueryOptionsFor<S, C>,
		callback: (results: RowOf<S, C>[], meta: SubscriptionMeta) => void,
		controls?: SubscriptionOptions,
	): SubscriptionHandle<S, C>;
	/** Apply operations atomically. Resolves when the batch commits. */
	batch<
		Ops extends
			| readonly BatchOperation<S>[]
			| readonly [BatchOperation<S>, ...BatchOperation<S>[]],
	>(
		operations: Ops & CheckBatchOps<S, Ops>,
		options?: WriteOptions,
	): Promise<void>;
	/** Query the committed rows once; local pending writes are not applied. */
	query<C extends CollectionsOf<S>>(
		collection: C,
		options?: QueryOptionsFor<S, C>,
	): Promise<RowOf<S, C>[] & { nextCursor: string | null }>;
	/** Query at most one committed row; resolves `null` when nothing matches. */
	queryOne<C extends CollectionsOf<S>>(
		collection: C,
		options?: QueryOneOptionsFor<S, C>,
	): Promise<RowOf<S, C> | null>;
	/**
	 * Fetch all matching committed rows across cursor pages. Not a snapshot:
	 * each page reads committed state when it runs.
	 */
	queryAll<C extends CollectionsOf<S>>(
		collection: C,
		options?: QueryAllOptionsFor<S, C>,
	): Promise<RowOf<S, C>[]>;
}

// ─── Outbound wire messages: auth ─────────────────────────────────────────────

export interface AuthRefresh {
	type: "AuthRefresh";
	id: number;
	token: string;
}

export interface Ping {
	type: "Ping";
	id: number;
}

// ─── Outbound wire messages: writes ──────────────────────────────────────────

/** Encoded write precondition: conditions with field names, before integer encoding. */
export type WireConditionTuple = [field: string, op: number, value?: JsonValue];

export interface IfWire {
	conditions?: WireConditionTuple[];
	orConditions?: WireConditionTuple[];
}

export interface StoreSet {
	type: "StoreSet";
	id: number;
	path: string[];
	value: JsonValue;
	if?: IfWire;
}

export interface StoreRemove {
	type: "StoreRemove";
	id: number;
	path: string[];
	if?: IfWire;
}

/** `StoreBatch` wire tags; permanent protocol values. */
export const WireBatchOp = { set: 0, remove: 1, increment: 2 } as const;

/**
 * ops are positional tuples:
 * - [0, path, value] or [0, path, value, if]
 * - [1, path] or [1, path, if]
 * - [2, path, fieldPath, by] or [2, path, fieldPath, by, if]
 */
export interface StoreBatch {
	type: "StoreBatch";
	id: number;
	ops: (
		| [0, string[], JsonValue, IfWire?]
		| [1, string[], IfWire?]
		| [2, string[], string, number, IfWire?]
	)[];
}

export interface StoreSetNamespace {
	type: "StoreSetNamespace";
	id: number;
	namespace: string;
}

// ─── Outbound wire messages: reads (one-shot) ─────────────────────────────────

export interface StoreQuery {
	type: "StoreQuery";
	id: number;
	table_index: string | number;
	conditions?: [field: string, op: number, value?: JsonValue][];
	orConditions?: [field: string, op: number, value?: JsonValue][];
	orderBy?: [field: string, descFlag: number][]; // ordered sort clauses; array order = precedence
	limit?: number;
	after?: string; // opaque Base64 cursor
}

// ─── Outbound wire messages: subscriptions (ongoing) ─────────────────────────

export interface StoreSubscribe {
	type: "StoreSubscribe";
	id: number;
	table_index: string | number;
	conditions?: [field: string, op: number, value?: JsonValue][];
	orConditions?: [field: string, op: number, value?: JsonValue][];
	orderBy?: [field: string, descFlag: number][]; // ordered sort clauses; array order = precedence
	limit?: number;
}

export interface StoreUnsubscribe {
	type: "StoreUnsubscribe";
	id: number;
	subId: number;
}

export interface StoreLoadMore {
	type: "StoreLoadMore";
	id: number;
	subId: number;
	nextCursor: string;
}

// ─── Outbound wire messages: presence ─────────────────────────────────────────

export interface PresenceSetNamespace {
	type: "PresenceSetNamespace";
	id: number;
	namespace: string;
}

export interface PresenceSet {
	type: "PresenceSet";
	id: number;
	data: Record<string, unknown>; // User-facing string-keyed data
}

export interface PresenceSetShared {
	type: "PresenceSetShared";
	id: number;
	data: Record<string, unknown>; // User-facing string-keyed data
}

export interface PresenceSubscribe {
	type: "PresenceSubscribe";
	id: number;
}

export interface PresenceUnsubscribe {
	type: "PresenceUnsubscribe";
	id: number;
	subId: number;
}

export interface PresenceSubscribeShared {
	type: "PresenceSubscribeShared";
	id: number;
}

export interface PresenceUnsubscribeShared {
	type: "PresenceUnsubscribeShared";
	id: number;
	subId: number;
}

export interface PresenceRemove {
	type: "PresenceRemove";
	id: number;
}

// ─── Outbound wire messages: actions ─────────────────────────────────────────

export interface ActionCall {
	type: "ActionCall";
	id: number;
	/** Action name; the wire codec encodes it to the SchemaSync integer id. */
	action_id: string | number;
	timeoutMs?: number;
	params?: Record<string, unknown>;
}

export interface ActionReply {
	type: "ActionReply";
	id: number;
	execId: number;
	ok: boolean;
	/** Pre-encoded sparse field array (returns) or [code, message] error tuple. */
	payload: unknown;
}

export interface ActionRegister {
	type: "ActionRegister";
	id: number;
	action_ids: (string | number)[];
	/** Namespace pattern; omitted registers for the connection's bound namespace. */
	pattern?: string;
}

export interface ActionUnregister {
	type: "ActionUnregister";
	id: number;
	/** Omitted unregisters every action of this connection. */
	action_ids?: (string | number)[];
}

/** Union of all outbound message types. */
export type OutboundMessage =
	| AuthRefresh
	| Ping
	| StoreSet
	| StoreRemove
	| StoreBatch
	| StoreSetNamespace
	| StoreQuery
	| StoreSubscribe
	| StoreUnsubscribe
	| StoreLoadMore
	| PresenceSetNamespace
	| PresenceSet
	| PresenceSetShared
	| PresenceSubscribe
	| PresenceUnsubscribe
	| PresenceSubscribeShared
	| PresenceUnsubscribeShared
	| PresenceRemove
	| ActionCall
	| ActionReply
	| ActionRegister
	| ActionUnregister;

// ─── Inbound wire messages ────────────────────────────────────────────────────

/** Success response for unknown request. Extra fields present depending on request type. */
export interface OkResponse {
	type: "ok";
	id: number;
	// StoreSetNamespace / PresenceSetNamespace response field (bin16 on wire):
	userId?: Uint8Array;
	// StoreQuery response fields:
	value?: JsonValue[];
	nextCursor?: string | null;
	// StoreSubscribe response fields:
	subId?: number;
	hasMore?: boolean;
	namespace_id?: number;
	// PresenceSubscribe response fields:
	users?: PresenceUserSnapshot[];
	// PresenceSubscribeShared response fields:
	shared?: Record<string, unknown> | null;
	// ActionCall sync response: decoded returns object.
	actionResult?: Record<string, JsonValue>;
}

/** User entry in PresenceSubscribe snapshot. */
export interface PresenceUserSnapshot {
	userId: Uint8Array; // bin16 on wire
	data: Record<string, unknown>; // Decoded string-keyed field map
	joinedAt: number; // Unix timestamp ms
}

export interface ErrorResponse {
	type: "error";
	id?: number;
	code: string;
	message: string;
	category?: string;
	retryAfter?: number;
	details?: Record<string, JsonValue>;
}

export interface ServerDisconnect {
	type: "ServerDisconnect";
	code: string;
	message: string;
}

/** Server push — record-level delta for an active subscription. No request id. */
export interface StoreDelta {
	type: "StoreDelta";
	subId: number;
	ops: Array<
		| { op: "set"; path: string[]; value: JsonValue }
		| { op: "remove"; path: string[] }
	>;
}

export interface SchemaSync {
	type: "SchemaSync";
	/** The server's `schema.json` version (`X.Y.Z`). */
	version: string;
	tables: string[];
	fields: string[][];
	fieldFlags: number[][];
	fieldEnums?: (string[] | null)[][];
	presenceUserFields?: string[];
	presenceSharedFields?: string[];
	actions?: string[];
	actionParams?: string[][];
	actionReturns?: string[][];
	actionFlags?: number[];
}

/** A write committed; `id` is the write's request id. */
export interface WriteCommitted {
	type: "WriteCommitted";
	id: number;
}

/** A write failed in the writer; `id` is the write's request id. */
export interface WriteError {
	type: "WriteError";
	id: number;
	code: string;
	message: string;
	/** Index of the failing operation within a StoreBatch, when identifiable. */
	batchIndex?: number;
}

/** Server push — batched user presence changes. No request id. */
export interface PresenceBroadcast {
	type: "PresenceBroadcast";
	subId: number;
	users: PresenceBroadcastEntry[];
}

/** Single user entry in a PresenceBroadcast. */
export interface PresenceBroadcastEntry {
	userId: Uint8Array; // bin16 on wire
	event: "join" | "update" | "leave";
	data?: Record<string, unknown>; // Decoded string-keyed field map; present for join/update
	joinedAt?: number; // Unix timestamp ms; present only for join
}

/** Server push — shared state changes. No request id. */
export interface SharedStateBroadcast {
	type: "SharedStateBroadcast";
	subId: number;
	data: Record<string, unknown>[]; // Array of decoded patches
}

/** Flat sparse field array: `[field_index, value, field_index, value, ...]`. */
export type SparseFieldArray = unknown[];

/** Server push — forward an action call to a registered worker. */
export interface ActionForward {
	type: "ActionForward";
	execId: number;
	/** Canonical UUIDv7 string decoded from the wire bin16 user id. */
	userId: string;
	action_id: number;
	params: SparseFieldArray;
	/**
	 * Session claims projected through the action's schema `claims` list at
	 * forward time. Keys are session variable names; absent claims are omitted.
	 */
	claims: Readonly<Record<string, JsonValue>>;
	/** Caller's namespace in the action's bound scope. */
	namespace: string;
}

/** Presence user payload for a generated presence schema. */
type PresenceUserOf<P> = [P] extends [never]
	? Record<string, unknown>
	: P extends { user: infer U }
		? U
		: Record<string, unknown>;

/** Presence shared payload for a generated presence schema. */
type PresenceSharedOf<P> = [P] extends [never]
	? Record<string, unknown>
	: P extends { shared: infer S }
		? S
		: Record<string, unknown>;

/** Decoded presence entry exposed to SDK consumers. */
export interface PresenceEntry<P = never> {
	userId: string; // Decoded UUID string
	data: PresenceUserOf<P>; // Unflattened, string-keyed
	joinedAt: number; // Unix timestamp ms
}

/** Options for presence.getAll(). */
export interface PresenceGetAllOptions {
	includeSelf?: boolean;
}

/** Handle for a declarative presence layer owned by one component or module. */
export interface PresenceLayer<P = never> {
	/** Replace this layer's data without changing its precedence; `undefined` clears its keys. */
	set(data: PresenceUserOf<P> | undefined): void;
	/** Remove this layer; keys no other layer still declares are cleared. Idempotent. */
	dispose(): void;
}

/** Public Presence API interface. */
export interface Presence<P = never> {
	/** Set your user presence data. Resolves when the server accepts it; throttled to ~60fps. */
	set(data: PresenceUserOf<P>): Promise<void>;
	/** Merge fields into namespace-level shared state. Resolves when the server accepts it. */
	setShared(data: PresenceSharedOf<P>): Promise<void>;
	/**
	 * Subscribe to unordered user presence snapshots, excluding self. Fires when any
	 * user joins, updates, or leaves. Resolves with an unsubscribe function after server
	 * acknowledgement; while not connected, or if the connection drops first, it
	 * resolves and the subscription is established at `synced`.
	 */
	subscribe(
		callback: (users: PresenceEntry<P>[]) => void,
	): Promise<() => Promise<void>>;
	/** Subscribe to shared state changes; resolves like `subscribe`. */
	subscribeShared(
		callback: (shared: PresenceSharedOf<P> | null) => void,
	): Promise<() => Promise<void>>;
	/** Synchronous local lookup of a specific user's presence. */
	get(userId: string): PresenceEntry<P> | undefined;
	/** Synchronous local lookup of all users' presence. Result order is unspecified. */
	getAll(options?: PresenceGetAllOptions): PresenceEntry<P>[];
	/** Synchronous local lookup of current shared state. */
	getShared(): PresenceSharedOf<P> | null;
	/** Scope-resolved internal users.id, or null before scope setup. */
	readonly localUserId: string | null;
	/**
	 * Remove this connection's presence contribution; resolves after the server accepts it.
	 * The user leaves only when the last connection for that user in the namespace removes it.
	 */
	remove(): Promise<void>;
	/**
	 * Declare part of your presence. Layers merge per top-level key, later layers
	 * winning; the merged state is kept in sync with the server, including after
	 * reconnects and presence namespace switches.
	 */
	layer(initial?: PresenceUserOf<P>): PresenceLayer<P>;
}

// ─── Actions interface ────────────────────────────────────────────────────────

export type ActionScope = "store" | "presence";

export interface ActionCallOptions {
	/**
	 * Upper bound (ms) on how long the server may wait for a sync action reply.
	 * Defaults to 10000ms on the server; a smaller value only shortens the deadline.
	 */
	timeoutMs?: number;
}

/** Verified request metadata injected by the server for every worker invocation. */
export interface ActionContext {
	/** Canonical UUIDv7 string of the authenticated user resolved by the bound scope. */
	readonly userId: string;
	/** Caller's namespace in the action's bound scope, carried by the forward. */
	readonly namespace: string;
	/** Server-assigned execution id for this invocation. */
	readonly execId: number;
	/**
	 * Caller session claims projected through the action's schema `claims`
	 * list. Keys are session variable names — the same names `$session.<field>`
	 * resolves in authorization rules. Projected at forward time; a claim
	 * absent from the caller's session is omitted, not `null`. `{}` when the
	 * action declares no `claims`.
	 */
	readonly claims: Readonly<Record<string, JsonValue>>;
}

export type ActionHandler = (
	ctx: ActionContext,
	params: Record<string, unknown>,
) => unknown | Promise<unknown>;

/** Action names declared by a generated action map (any string when loose). */
export type ActionName<A> = [A] extends [never] ? string : keyof A & string;

/** Params accepted by an action. */
export type ActionParams<A, K extends string> = [A] extends [never]
	? Record<string, unknown>
	: K extends keyof A
		? A[K] extends { params: infer P }
			? P
			: Record<string, never>
		: never;

/** Value returned by a sync action; async actions are generated as `undefined`. */
export type ActionReturns<A, K extends string> = [A] extends [never]
	? unknown
	: K extends keyof A
		? A[K] extends { returns: infer R }
			? R
			: unknown
		: never;

/** Public Actions API interface. */
export interface Actions<A = never> {
	/**
	 * Invoke an action. Async actions resolve to `undefined` on admission;
	 * sync actions resolve to the validated returns object.
	 * Action calls are never auto-retried.
	 */
	call<K extends ActionName<A>>(
		name: K,
		...args: [A] extends [never]
			? [params?: Record<string, unknown>, options?: ActionCallOptions]
			: [params: ActionParams<A, K>, options?: ActionCallOptions]
	): Promise<ActionReturns<A, K>>;
	/**
	 * Register a handler for an action. Only service sessions may register.
	 * Without `pattern`, registers for the connection's namespace in the
	 * action's bound scope and throws `SESSION_NOT_READY` when that scope is
	 * not ready. With `pattern`, registers for every matching namespace.
	 * One handler serves every target of an action: a different handler for
	 * an action registered under another target rejects with
	 * `ActionValidationError`. Registrations and `drain()` run one at a time,
	 * in call order.
	 * Resolves when the server accepts the registration.
	 */
	handle<K extends ActionName<A>>(
		name: K,
		handler: TypedActionHandler<A, K>,
		options?: ActionRegisterOptions,
	): Promise<void>;
	/** Register several handlers with one `ActionRegister`. */
	handleAll(
		handlers: ActionHandlers<A>,
		options?: ActionRegisterOptions,
	): Promise<void>;
	/**
	 * Stop receiving forwards (`ActionUnregister`) and resolve once in-flight
	 * handlers settle or `timeoutMs` (default 10000) passes after the server
	 * confirms the unregister. Handlers are not registered again after a
	 * reconnect. Rejects when the server refuses the unregister on a live
	 * connection; disconnect to end the registrations.
	 */
	drain(options?: { timeoutMs?: number }): Promise<void>;
}

export interface ActionRegisterOptions {
	/** Namespace pattern (`room:*`, `tenant:{id}`); `*` and `{name}` match one segment. */
	pattern?: string;
}

/** Handler type for one action, typed by a generated action map. */
export type TypedActionHandler<A, K extends string> = [A] extends [never]
	? ActionHandler
	: (
			ctx: ActionContext,
			params: ActionParams<A, K>,
			// biome-ignore lint/suspicious/noConfusingVoidType: async action handlers may return nothing.
		) => ActionReturns<A, K> | Promise<ActionReturns<A, K>> | void;

/** Handler map accepted by `handleAll`. */
export type ActionHandlers<A> = {
	[K in ActionName<A>]?: TypedActionHandler<A, K>;
};

/** Union of all inbound message types. */
export type InboundMessage =
	| OkResponse
	| ErrorResponse
	| ServerDisconnect
	| StoreDelta
	| SchemaSync
	| WriteCommitted
	| WriteError
	| PresenceBroadcast
	| SharedStateBroadcast
	| ActionForward;
