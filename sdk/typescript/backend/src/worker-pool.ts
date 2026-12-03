export interface ActionWorkerHandle {
	stop(): Promise<void>;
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
	const workers = new Map<K, Promise<W>>();
	const lastSeen = new Map<K, number>();
	const maxWorkers = options.maxWorkers ?? Number.POSITIVE_INFINITY;
	const idleMs = options.idleMs ?? 10 * 60_000;
	let stopping = false;

	function report(error: unknown, key: K): void {
		options.onError?.(error, key);
	}

	async function acquire(key: K): Promise<W> {
		if (stopping) throw new Error("Worker pool is stopped");
		lastSeen.set(key, Date.now());
		const existing = workers.get(key);
		if (existing) return existing;
		if (workers.size >= maxWorkers) {
			throw new Error(`Worker pool limit reached (${maxWorkers})`);
		}
		const started = Promise.resolve().then(() => options.start(key));
		workers.set(key, started);
		try {
			return await started;
		} catch (error) {
			workers.delete(key);
			lastSeen.delete(key);
			throw error;
		}
	}

	// biome-ignore lint/complexity/noExcessiveCognitiveComplexity: explicit lifecycle guards keep the sweep readable.
	async function sweep(): Promise<void> {
		const cutoff = Date.now() - idleMs;
		for (const [key, pending] of workers) {
			if ((lastSeen.get(key) ?? 0) > cutoff) continue;
			const worker = await pending.catch((error) => {
				report(error, key);
				return null;
			});
			if (!worker) {
				workers.delete(key);
				lastSeen.delete(key);
				continue;
			}
			try {
				if (options.canEvict && !(await options.canEvict(key, worker))) {
					continue;
				}
			} catch (error) {
				report(error, key);
				continue;
			}
			// A concurrent acquire refreshed the timer or replaced the entry.
			if ((lastSeen.get(key) ?? 0) > cutoff || workers.get(key) !== pending) {
				continue;
			}
			workers.delete(key);
			lastSeen.delete(key);
			await worker.stop().catch((error) => report(error, key));
		}
	}

	async function stop(): Promise<void> {
		if (stopping) return;
		stopping = true;
		if (timer) clearInterval(timer);
		const pending = [...workers.values()];
		workers.clear();
		lastSeen.clear();
		await Promise.allSettled(
			pending.map(async (entry) => {
				const worker = await entry;
				await worker.stop();
			}),
		);
	}

	const timer =
		(options.sweepIntervalMs ?? 60_000) > 0
			? setInterval(() => void sweep(), options.sweepIntervalMs ?? 60_000)
			: undefined;
	(timer as { unref?: () => void } | undefined)?.unref?.();

	return {
		acquire,
		sweep,
		stop,
		get size() {
			return workers.size;
		},
	};
}
