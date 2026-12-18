import { describe, expect, test } from "bun:test";
import { type ActionWorkerHandle, createActionWorkerPool } from "./worker-pool";

interface FakeWorker extends ActionWorkerHandle {
	key: string;
	stopped: boolean;
}

function fakeWorker(key: string): FakeWorker {
	return {
		key,
		stopped: false,
		async stop() {
			this.stopped = true;
		},
	};
}

async function tick(ms = 5): Promise<void> {
	await Bun.sleep(ms);
}

describe("createActionWorkerPool", () => {
	test("shares one start across concurrent acquisitions", async () => {
		let starts = 0;
		const pool = createActionWorkerPool<string, FakeWorker>({
			sweepIntervalMs: 0,
			start: async (key) => {
				starts++;
				await tick();
				return fakeWorker(key);
			},
		});

		const [a, b] = await Promise.all([
			pool.acquire("room:1"),
			pool.acquire("room:1"),
		]);
		expect(starts).toBe(1);
		expect(a).toBe(b);
		await pool.stop();
	});

	test("enforces maxWorkers", async () => {
		const pool = createActionWorkerPool<string, FakeWorker>({
			sweepIntervalMs: 0,
			maxWorkers: 1,
			start: async (key) => fakeWorker(key),
		});

		await pool.acquire("room:1");
		await expect(pool.acquire("room:2")).rejects.toThrow("limit");
		await pool.stop();
	});

	test("removes a failed start so a retry can start", async () => {
		let attempts = 0;
		const pool = createActionWorkerPool<string, FakeWorker>({
			sweepIntervalMs: 0,
			start: async (key) => {
				attempts++;
				if (attempts === 1) throw new Error("boom");
				return fakeWorker(key);
			},
		});

		await expect(pool.acquire("room:1")).rejects.toThrow("boom");
		expect(pool.size).toBe(0);
		await pool.acquire("room:1");
		expect(attempts).toBe(2);
		await pool.stop();
	});

	test("evicts only idle workers that pass canEvict", async () => {
		const workers: FakeWorker[] = [];
		let allowed = false;
		const pool = createActionWorkerPool<string, FakeWorker>({
			sweepIntervalMs: 0,
			idleMs: 1,
			start: async (key) => {
				const worker = fakeWorker(key);
				workers.push(worker);
				return worker;
			},
			canEvict: async () => allowed,
		});

		await pool.acquire("room:1");
		await tick();
		await pool.sweep();
		expect(pool.size).toBe(1);
		expect(workers[0]?.stopped).toBe(false);

		allowed = true;
		await pool.sweep();
		expect(pool.size).toBe(0);
		expect(workers[0]?.stopped).toBe(true);
		await pool.stop();
	});

	test("a fresh acquire protects an idle worker from the sweep", async () => {
		const workers: FakeWorker[] = [];
		const pool = createActionWorkerPool<string, FakeWorker>({
			sweepIntervalMs: 0,
			idleMs: 20,
			start: async (key) => {
				const worker = fakeWorker(key);
				workers.push(worker);
				return worker;
			},
		});
		const realNow = Date.now;
		let now = 1_000;
		Date.now = () => now;
		try {
			await pool.acquire("room:1");
			now += 15;
			await pool.acquire("room:1");
			now += 15; // original acquisition expired, refreshed one is fresh
			await pool.sweep();
			expect(pool.size).toBe(1);
			expect(workers[0]?.stopped).toBe(false);
		} finally {
			Date.now = realNow;
			await pool.stop();
		}
	});

	test("retiring workers count against capacity until stop completes", async () => {
		let releaseStop: (() => void) | undefined;
		const workers: FakeWorker[] = [];
		const pool = createActionWorkerPool<string, FakeWorker>({
			sweepIntervalMs: 0,
			idleMs: 0,
			maxWorkers: 1,
			start: async (key) => {
				const worker = fakeWorker(key);
				if (workers.length === 0) {
					worker.stop = () =>
						new Promise((resolveStop) => {
							releaseStop = resolveStop;
						});
				}
				workers.push(worker);
				return worker;
			},
		});

		await pool.acquire("room:1");
		const sweeping = pool.sweep();
		await tick();
		await expect(pool.acquire("room:2")).rejects.toThrow("limit");
		releaseStop?.();
		await sweeping;
		await pool.acquire("room:2");
		await pool.stop();
	});

	test("an acquire during canEvict preserves the worker with a frozen clock", async () => {
		const workers: FakeWorker[] = [];
		let releaseEviction: (() => void) | undefined;
		let evictionStarted: (() => void) | undefined;
		const started = new Promise<void>((resolveStarted) => {
			evictionStarted = resolveStarted;
		});
		const gate = new Promise<void>((resolveGate) => {
			releaseEviction = resolveGate;
		});
		const pool = createActionWorkerPool<string, FakeWorker>({
			sweepIntervalMs: 0,
			idleMs: 0,
			start: async (key) => {
				const worker = fakeWorker(key);
				workers.push(worker);
				return worker;
			},
			canEvict: async () => {
				evictionStarted?.();
				await gate;
				return true;
			},
		});
		const realNow = Date.now;
		Date.now = () => 1_000;
		try {
			await pool.acquire("room:1");
			const sweeping = pool.sweep();
			await started;
			await pool.acquire("room:1");
			releaseEviction?.();
			await sweeping;
			expect(pool.size).toBe(1);
			expect(workers[0]?.stopped).toBe(false);
		} finally {
			Date.now = realNow;
			releaseEviction?.();
			await pool.stop();
		}
	});

	test("an acquire of a later worker during a sweep preserves it", async () => {
		const workers: FakeWorker[] = [];
		let releaseEviction: (() => void) | undefined;
		let evictionStarted: (() => void) | undefined;
		const started = new Promise<void>((resolveStarted) => {
			evictionStarted = resolveStarted;
		});
		const gate = new Promise<void>((resolveGate) => {
			releaseEviction = resolveGate;
		});
		const pool = createActionWorkerPool<string, FakeWorker>({
			sweepIntervalMs: 0,
			idleMs: 0,
			start: async (key) => {
				const worker = fakeWorker(key);
				workers.push(worker);
				return worker;
			},
			canEvict: async (key) => {
				if (key === "room:1") {
					evictionStarted?.();
					await gate;
				}
				return true;
			},
		});
		const realNow = Date.now;
		Date.now = () => 1_000;
		try {
			await Promise.all([pool.acquire("room:1"), pool.acquire("room:2")]);
			const sweeping = pool.sweep();
			await started;
			await pool.acquire("room:2");
			releaseEviction?.();
			await sweeping;
			const later = workers.find((worker) => worker.key === "room:2");
			expect(later?.stopped).toBe(false);
			expect(pool.size).toBe(1);
		} finally {
			Date.now = realNow;
			releaseEviction?.();
			await pool.stop();
		}
	});

	test("a closed worker is stopped and replaced on the next acquire", async () => {
		const workers: (FakeWorker & { close(): void })[] = [];
		const pool = createActionWorkerPool<string, FakeWorker>({
			sweepIntervalMs: 0,
			start: async (key) => {
				let close = () => {};
				const closed = new Promise<void>((resolveClosed) => {
					close = resolveClosed;
				});
				const worker = { ...fakeWorker(key), closed, close };
				workers.push(worker);
				return worker;
			},
		});

		const first = await pool.acquire("room:1");
		workers[0]?.close();
		await tick();
		expect(pool.size).toBe(0);
		expect(workers[0]?.stopped).toBe(true);
		const second = await pool.acquire("room:1");
		expect(second).not.toBe(first);
		await pool.stop();
	});

	test("stop stops every worker and rejects new acquisitions", async () => {
		const workers: FakeWorker[] = [];
		const pool = createActionWorkerPool<string, FakeWorker>({
			sweepIntervalMs: 0,
			start: async (key) => {
				const worker = fakeWorker(key);
				workers.push(worker);
				return worker;
			},
		});

		await Promise.all([pool.acquire("room:1"), pool.acquire("room:2")]);
		const firstStop = pool.stop();
		const secondStop = pool.stop();
		expect(secondStop).toBe(firstStop);
		await firstStop;
		expect(workers.every((worker) => worker.stopped)).toBe(true);
		await expect(pool.acquire("room:3")).rejects.toThrow("stopped");
	});
});
