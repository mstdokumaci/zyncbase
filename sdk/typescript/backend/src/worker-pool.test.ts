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

		await pool.acquire("room:1");
		await tick(15);
		await pool.acquire("room:1");
		await tick(15);
		await pool.sweep();
		expect(pool.size).toBe(1);
		expect(workers[0]?.stopped).toBe(false);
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
		await pool.stop();
		expect(workers.every((worker) => worker.stopped)).toBe(true);
		await expect(pool.acquire("room:3")).rejects.toThrow("stopped");
	});
});
