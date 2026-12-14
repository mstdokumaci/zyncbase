import type {
	ClientEvents,
	CollectionsOf,
	DocumentRowOf,
	LifecycleEvent,
	PresenceEntry,
	QueryOptionsFor,
	ZyncBaseClient,
} from "@zyncbase/client";

const DEFAULT_TIMEOUT_MS = 10_000;
const POLL_INTERVAL_MS = 50;

const sleep = (ms: number): Promise<void> =>
	new Promise((resolve) => setTimeout(resolve, ms));

const toError = (error: unknown): Error =>
	error instanceof Error ? error : new Error(String(error));

export interface WaitOptions {
	timeoutMs?: number;
}

/** Polls a check until it returns a truthy value. */
export async function eventually<T>(
	label: string,
	check: () => T | Promise<T>,
	timeoutMs = DEFAULT_TIMEOUT_MS,
): Promise<T> {
	const deadline = Date.now() + timeoutMs;
	let timer: ReturnType<typeof setTimeout> | undefined;
	// Settles at the deadline, so a check that never settles cannot outlive it.
	const expired = new Promise<undefined>((resolve) => {
		timer = setTimeout(() => resolve(undefined), timeoutMs);
	});
	try {
		while (Date.now() < deadline) {
			const value = await Promise.race([check(), expired]);
			if (value) return value;
			await sleep(POLL_INTERVAL_MS);
		}
	} finally {
		clearTimeout(timer);
	}
	throw new Error(`Timed out: ${label}`);
}

export interface RowsHandle<Row> {
	/** Latest delivered snapshot. */
	readonly rows: readonly Row[];
	/** Resolves with the next snapshot matching `predicate` (or the current one). */
	next(
		predicate?: (rows: readonly Row[]) => boolean,
		options?: WaitOptions,
	): Promise<readonly Row[]>;
	/** Detaches synchronously and rejects pending `next()` waiters. */
	unsubscribe(): void;
}

/** Subscribes to a live query and exposes awaitable snapshots. */
export async function subscribeRows<
	S extends object,
	C extends CollectionsOf<S>,
	A,
	P,
>(
	client: ZyncBaseClient<S, A, P>,
	collection: C,
	options: QueryOptionsFor<S, C> = {} as QueryOptionsFor<S, C>,
	wait: WaitOptions = {},
): Promise<RowsHandle<DocumentRowOf<S, C>>> {
	type Row = DocumentRowOf<S, C>;
	const defaultTimeout = wait.timeoutMs ?? DEFAULT_TIMEOUT_MS;

	interface Waiter {
		predicate: (rows: readonly Row[]) => boolean;
		resolve: (rows: readonly Row[]) => void;
		reject: (error: Error) => void;
		timer: ReturnType<typeof setTimeout>;
	}
	const waiters = new Set<Waiter>();

	const settle = (rows: readonly Row[]): void => {
		for (const waiter of [...waiters]) {
			let matches: boolean;
			try {
				matches = waiter.predicate(rows);
			} catch (error) {
				clearTimeout(waiter.timer);
				waiters.delete(waiter);
				waiter.reject(toError(error));
				continue;
			}
			if (!matches) continue;
			clearTimeout(waiter.timer);
			waiters.delete(waiter);
			waiter.resolve(rows);
		}
	};

	const handle = client.store.subscribe(collection, options, (rows) =>
		settle(rows as Row[]),
	);
	await handle.ready;
	const current = () => handle.getSnapshot() as Row[];

	return {
		get rows() {
			return current();
		},
		// async: a closed handle or a throwing predicate rejects instead of throwing.
		async next(predicate = () => true, nextOptions: WaitOptions = {}) {
			if (handle.disposed) {
				throw (
					handle.error ??
					new Error(`subscribeRows("${collection}"): unsubscribed`)
				);
			}
			const rows = current();
			if (predicate(rows)) return rows;
			const timeout = nextOptions.timeoutMs ?? defaultTimeout;
			return new Promise<readonly Row[]>((resolve, reject) => {
				const waiter: Waiter = {
					predicate,
					resolve,
					reject,
					timer: setTimeout(() => {
						waiters.delete(waiter);
						reject(
							new Error(
								`Timed out after ${timeout}ms waiting for rows in "${collection}" (last: ${current().length} rows)`,
							),
						);
					}, timeout),
				};
				waiters.add(waiter);
			});
		},
		unsubscribe() {
			for (const waiter of waiters) {
				clearTimeout(waiter.timer);
				waiter.reject(
					new Error(`subscribeRows("${collection}"): unsubscribed`),
				);
			}
			waiters.clear();
			handle.unsubscribe();
		},
	};
}

/**
 * Resolves with the next server presence snapshot matching `predicate` (or
 * the current one). Only subscription snapshots count: the local cache is
 * empty until the server answers, so it is never checked.
 */
export function nextPresence<S extends object, A, P>(
	client: ZyncBaseClient<S, A, P>,
	predicate: (users: PresenceEntry<P>[]) => boolean = () => true,
	options: WaitOptions = {},
): Promise<PresenceEntry<P>[]> {
	const timeout = options.timeoutMs ?? DEFAULT_TIMEOUT_MS;
	let users: PresenceEntry<P>[] = [];

	return new Promise<PresenceEntry<P>[]>((resolve, reject) => {
		let unsubscribe: (() => Promise<void>) | undefined;
		let settled = false;
		let timer: ReturnType<typeof setTimeout>;

		const finish = (error?: Error): void => {
			if (settled) return;
			settled = true;
			clearTimeout(timer);
			void unsubscribe?.().catch(() => {});
			if (error) reject(error);
			else resolve(users);
		};

		timer = setTimeout(() => {
			finish(
				new Error(
					`Timed out after ${timeout}ms waiting for presence (last: ${users.length} users)`,
				),
			);
		}, timeout);

		void client.presence
			.subscribe((next) => {
				if (settled) return;
				users = next;
				try {
					if (predicate(users)) finish();
				} catch (error) {
					finish(toError(error));
				}
			})
			.then(
				(stop) => {
					unsubscribe = stop;
					if (settled) void stop().catch(() => {});
				},
				(error: unknown) => finish(toError(error)),
			);
	});
}

/** Resolves with the args of the next lifecycle event. */
export function once<E extends LifecycleEvent>(
	client: Pick<ZyncBaseClient, "on" | "off">,
	event: E,
	options: WaitOptions = {},
): Promise<Parameters<ClientEvents[E]>> {
	const timeout = options.timeoutMs ?? DEFAULT_TIMEOUT_MS;
	return new Promise<Parameters<ClientEvents[E]>>((resolve, reject) => {
		let timer: ReturnType<typeof setTimeout>;
		const handler = ((...args: Parameters<ClientEvents[E]>) => {
			clearTimeout(timer);
			client.off(event, handler);
			resolve(args);
		}) as ClientEvents[E];
		timer = setTimeout(() => {
			client.off(event, handler);
			reject(new Error(`Timed out after ${timeout}ms waiting for "${event}"`));
		}, timeout);
		client.on(event, handler);
	});
}
