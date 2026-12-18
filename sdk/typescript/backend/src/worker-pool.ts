export interface ActionWorkerHandle {
	stop(): Promise<void>;
	/** Settles when the worker can no longer serve; the pool then drops and stops it. */
	readonly closed?: Promise<unknown>;
}

export interface ActionWorkerPoolOptions<K, W extends ActionWorkerHandle> {
	start: (key: K) => Promise<W>;
	/** Maximum workers held at once. Defaults to unbounded. */
	maxWorkers?: number;
	/** Idle time before a worker becomes evictable. Defaults to 10 minutes. */
	idleMs?: number;
	/** Sweep interval. Set to 0 to sweep manually. Defaults to 60 seconds. */
	sweepIntervalMs?: number;
	/** Re-check whether an idle worker can be stopped. Defaults to true. */
	canEvict?: (key: K, worker: W) => boolean | Promise<boolean>;
	onError?: (error: unknown, key: K) => void;
}

export interface ActionWorkerPool<K, W extends ActionWorkerHandle> {
	/** Returns an existing worker or starts one. Refreshes its idle timer. */
	acquire(key: K): Promise<W>;
	/** Stops workers that are idle and pass `canEvict`. */
	sweep(): Promise<void>;
	/** Stops every worker and prevents new acquisitions. */
	stop(): Promise<void>;
	readonly size: number;
}

/**
 * Lazy per-namespace worker connections. A worker is shared by concurrent
 * acquisitions of the same key; a failed start removes the entry so a retry
 * can create a new one.
 */
export function createActionWorkerPool<K, W extends ActionWorkerHandle>(
	options: ActionWorkerPoolOptions<K, W>,
): ActionWorkerPool<K, W> {
	interface PooledWorker {
		pending: Promise<W>;
		generation: number;
	}
	const workers = new Map<K, PooledWorker>();
	const lastSeen = new Map<K, number>();
	const retiring = new Set<Promise<void>>();
	const maxWorkers = options.maxWorkers ?? Number.POSITIVE_INFINITY;
	const idleMs = options.idleMs ?? 10 * 60_000;
	let stopping = false;
	let stopPromise: Promise<void> | undefined;
	let timer: ReturnType<typeof setInterval> | undefined;

	function report(error: unknown, key: K): void {
		options.onError?.(error, key);
	}

	/** Stop a closed worker that is still current; the next acquire starts a new one. */
	function dropClosed(key: K, entry: PooledWorker, worker: W): void {
		if (workers.get(key) !== entry) return;
		workers.delete(key);
		lastSeen.delete(key);
		void retire(worker, key);
	}

	function atCapacity(): boolean {
		return workers.size + retiring.size >= maxWorkers;
	}

	async function retire(worker: W, key: K): Promise<void> {
		const stopped = worker.stop().catch((error) => report(error, key));
		retiring.add(stopped);
		try {
			await stopped;
		} finally {
			retiring.delete(stopped);
		}
	}

	async function acquire(key: K): Promise<W> {
		if (stopping) throw new Error("Worker pool is stopped");
		const existing = workers.get(key);
		if (existing) {
			existing.generation++;
			lastSeen.set(key, Date.now());
			return existing.pending;
		}
		if (atCapacity()) {
			throw new Error(`Worker pool limit reached (${maxWorkers})`);
		}
		lastSeen.set(key, Date.now());
		const entry: PooledWorker = {
			pending: Promise.resolve().then(() => options.start(key)),
			generation: 1,
		};
		workers.set(key, entry);
		try {
			const worker = await entry.pending;
			const drop = () => dropClosed(key, entry, worker);
			worker.closed?.then(drop, drop);
			return worker;
		} catch (error) {
			if (workers.get(key) === entry) {
				workers.delete(key);
				lastSeen.delete(key);
			}
			throw error;
		}
	}

	async function resolvePending(
		pending: Promise<W>,
		key: K,
	): Promise<W | null> {
		try {
			return await pending;
		} catch (error) {
			report(error, key);
			return null;
		}
	}

	async function canRetire(key: K, worker: W): Promise<boolean> {
		try {
			return !options.canEvict || (await options.canEvict(key, worker));
		} catch (error) {
			report(error, key);
			return false;
		}
	}

	async function retireIdle(
		key: K,
		entry: PooledWorker,
		cutoff: number,
		generation: number,
	): Promise<void> {
		if ((lastSeen.get(key) ?? 0) > cutoff) return;
		const worker = await resolvePending(entry.pending, key);
		if (!worker) {
			if (workers.get(key) === entry) {
				workers.delete(key);
				lastSeen.delete(key);
			}
			return;
		}
		if (!(await canRetire(key, worker))) return;
		if (
			entry.generation !== generation ||
			workers.get(key) !== entry ||
			(lastSeen.get(key) ?? 0) > cutoff
		) {
			return;
		}
		workers.delete(key);
		lastSeen.delete(key);
		await retire(worker, key);
	}

	async function sweep(): Promise<void> {
		if (stopping) return;
		const cutoff = Date.now() - idleMs;
		const snapshot = [...workers].map(
			([key, entry]) => [key, entry, entry.generation] as const,
		);
		for (const [key, entry, generation] of snapshot) {
			await retireIdle(key, entry, cutoff, generation);
		}
	}

	function stop(): Promise<void> {
		if (stopPromise) return stopPromise;
		stopping = true;
		if (timer) clearInterval(timer);
		const active = [...workers.entries()];
		workers.clear();
		lastSeen.clear();
		stopPromise = (async () => {
			await Promise.allSettled(
				active.map(async ([key, entry]) => {
					try {
						const worker = await entry.pending;
						await worker.stop();
					} catch (error) {
						report(error, key);
					}
				}),
			);
			// A sweep may have started a stop after the snapshot above.
			while (retiring.size > 0) {
				await Promise.allSettled([...retiring]);
			}
		})();
		return stopPromise;
	}

	if ((options.sweepIntervalMs ?? 60_000) > 0) {
		timer = setInterval(() => void sweep(), options.sweepIntervalMs ?? 60_000);
		(timer as { unref?: () => void }).unref?.();
	}

	return {
		acquire,
		sweep,
		stop,
		get size() {
			return workers.size;
		},
	};
}
