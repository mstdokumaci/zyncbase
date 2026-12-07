// Cursor pagination shared by the real store and the in-memory test fake.

import { ErrorCodes, toZyncError, ZyncBaseError } from "./errors.js";
import type { JsonValue, QueryAllControls, QueryOptions } from "./types.js";

/** Rows requested per page when a caller does not choose a page size. */
export const DEFAULT_QUERY_ALL_PAGE_SIZE = 1_000;
/** Server-side cap for one query's row limit. */
export const MAX_QUERY_LIMIT = 10_000;

/** One query page: rows plus the cursor for the next page, if any. */
export type QueryPage = JsonValue[] & { nextCursor: string | null };

type ErrorHandler = (err: unknown) => never;

/**
 * Fetches every page of a query and returns all rows.
 *
 * `onError` receives failures that are not recovered from or caused by an
 * abort: the real store routes them through `client.on("error")`, the fake
 * rethrows. `RESPONSE_TOO_LARGE` halves the page size and retries the same
 * cursor; an aborted signal rejects with `signal.reason` and never calls
 * `onError`.
 */
export async function collectQueryPages(
	fetchPage: (options: QueryOptions) => Promise<QueryPage>,
	options: QueryOptions & QueryAllControls = {},
	onError: ErrorHandler = (err) => {
		throw err;
	},
): Promise<JsonValue[]> {
	const { pageSize, maxRows, signal } = readControls(options, onError);
	const base = pickQueryOptions(options);
	const rows: JsonValue[] = [];
	let currentPageSize = pageSize;
	let after: string | undefined;

	for (;;) {
		signal?.throwIfAborted();
		const limit = pageLimit(currentPageSize, maxRows, rows.length);
		if (limit < 1) {
			onError(invalidQueryAll("maxRows must allow at least one row"));
		}

		let page: QueryPage;
		try {
			page = await raceWithAbort(
				fetchPage({
					...base,
					limit,
					...(after === undefined ? {} : { after }),
				}),
				signal,
			);
		} catch (err) {
			const retrySize = retryPageSize(err, signal, limit);
			if (retrySize === null) return onError(err);
			currentPageSize = retrySize;
			continue;
		}

		rows.push(...page);
		const next = page.nextCursor;
		if (next === null) return rows;
		assertPageProgress(page, after, maxRows, rows.length, onError);
		after = next;
	}
}

function readControls(
	options: QueryOptions & QueryAllControls,
	onError: ErrorHandler,
): { pageSize: number; maxRows: number; signal: AbortSignal | undefined } {
	const {
		pageSize = DEFAULT_QUERY_ALL_PAGE_SIZE,
		maxRows = Number.POSITIVE_INFINITY,
		signal,
	} = options;
	if (
		!Number.isInteger(pageSize) ||
		pageSize < 1 ||
		pageSize > MAX_QUERY_LIMIT
	) {
		onError(
			invalidQueryAll(
				`pageSize must be an integer between 1 and ${MAX_QUERY_LIMIT}`,
			),
		);
	}
	if (
		maxRows !== Number.POSITIVE_INFINITY &&
		(!Number.isInteger(maxRows) || maxRows < 1)
	) {
		onError(invalidQueryAll("maxRows must be a positive integer or Infinity"));
	}
	return { pageSize, maxRows, signal };
}

/** Keeps only the filter and sort options; caller limit/after never leak. */
function pickQueryOptions(options: QueryOptions): QueryOptions {
	const base: QueryOptions = {};
	// Copy once so later caller mutation cannot change pages already planned.
	if (options.where !== undefined) base.where = { ...options.where };
	if (options.orderBy !== undefined) {
		base.orderBy = options.orderBy.map((clause) => ({ ...clause }));
	}
	return base;
}

function pageLimit(
	currentPageSize: number,
	maxRows: number,
	rowCount: number,
): number {
	return maxRows === Number.POSITIVE_INFINITY
		? currentPageSize
		: Math.min(currentPageSize, maxRows - rowCount);
}

function assertPageProgress(
	page: QueryPage,
	after: string | undefined,
	maxRows: number,
	rowCount: number,
	onError: ErrorHandler,
): void {
	if (page.length === 0 || page.nextCursor === after) {
		onError(
			new ZyncBaseError("Query cursor did not advance", {
				code: ErrorCodes.INTERNAL_ERROR,
				category: "client",
				retryable: false,
			}),
		);
	}
	if (rowCount >= maxRows) {
		onError(
			new ZyncBaseError(
				`queryAll would return more than maxRows (${maxRows}) rows`,
				{
					code: ErrorCodes.RESOURCE_EXHAUSTED,
					category: "client",
					retryable: false,
				},
			),
		);
	}
}

function isResponseTooLarge(err: unknown): boolean {
	return (
		toZyncError(err, "Query failed").code === ErrorCodes.RESPONSE_TOO_LARGE
	);
}

/**
 * Next page size after a failed page fetch, or `null` when the failure is
 * final. An abort is a cancellation, not a query failure: it is rethrown so
 * the caller can skip error reporting.
 */
function retryPageSize(
	err: unknown,
	signal: AbortSignal | undefined,
	limit: number,
): number | null {
	if (signal?.aborted) throw signal.reason;
	if (!isResponseTooLarge(err) || limit <= 1) return null;
	return Math.max(1, Math.floor(limit / 2));
}

function invalidQueryAll(message: string): ZyncBaseError {
	return new ZyncBaseError(message, {
		code: ErrorCodes.INVALID_MESSAGE,
		category: "client",
		retryable: false,
	});
}

/** Settles like `promise`, or rejects with the signal's reason on abort. */
function raceWithAbort<T>(
	promise: Promise<T>,
	signal: AbortSignal | undefined,
): Promise<T> {
	if (signal === undefined) return promise;
	signal.throwIfAborted();
	return new Promise<T>((resolve, reject) => {
		const onAbort = (): void => reject(signal.reason);
		signal.addEventListener("abort", onAbort, { once: true });
		promise.then(
			(value) => {
				signal.removeEventListener("abort", onAbort);
				resolve(value);
			},
			(err) => {
				signal.removeEventListener("abort", onAbort);
				reject(err);
			},
		);
	});
}
