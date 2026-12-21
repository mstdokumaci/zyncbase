import { type ChildProcess, spawn } from "node:child_process";
import { randomBytes } from "node:crypto";
import { existsSync, rmSync, writeFileSync } from "node:fs";

interface ManagedProcess {
	name: string;
	child: ChildProcess;
	stopTimeoutMs: number;
	exited: boolean;
	exitPromise: Promise<{ code: number | null; signal: NodeJS.Signals | null }>;
}

function envInt(name: string, fallback: number): number {
	const raw = process.env[name];
	if (!raw) return fallback;
	const value = Number.parseInt(raw, 10);
	if (!Number.isFinite(value) || value <= 0) {
		throw new Error(`${name} must be a positive integer, got ${raw}`);
	}
	return value;
}

const zyncbaseBin = process.env.ZYNCBASE_BIN || "/usr/local/bin/zyncbase";
const zyncbaseConfig =
	process.env.ZYNCBASE_CONFIG || "/app/zyncbase-config.json";
const zyncbasePort = envInt("ZYNCBASE_PORT", 3000);
const zyncbaseUrl =
	process.env.ZYNCBASE_URL || `ws://127.0.0.1:${zyncbasePort}/ws`;
const zyncbaseWorker = (process.env.ZYNCBASE_WORKER || "").trim();
const nginxBin = process.env.NGINX_BIN || "nginx";
const nginxConfig = process.env.NGINX_CONFIG || "/app/deploy/nginx.conf";
const nginxMetricsAuthPath =
	process.env.NGINX_METRICS_AUTH_PATH || "/tmp/nginx-metrics-auth.conf";
const STATS_TOKEN_RE = /^[A-Za-z0-9._~+/=-]+$/;

function resolveStatsToken(): string {
	const raw = (process.env.ZYNCBASE_STATS_TOKEN || "").trim();
	if (!raw) return randomBytes(32).toString("hex");
	if (!STATS_TOKEN_RE.test(raw)) {
		throw new Error(
			"ZYNCBASE_STATS_TOKEN contains characters not allowed in an HTTP bearer token",
		);
	}
	return raw;
}
const healthTimeoutMs = envInt("HEALTH_TIMEOUT_MS", 60_000);
const healthPollMs = envInt("HEALTH_POLL_MS", 250);
const litestreamBin = process.env.LITESTREAM_BIN || "/usr/local/bin/litestream";
const litestreamConfig =
	process.env.LITESTREAM_CONFIG || "/app/deploy/litestream.yml";
const litestreamReplicaUrl = (process.env.LITESTREAM_REPLICA_URL || "").trim();

function log(message: string): void {
	console.log(`[start] ${message}`);
}

function logError(message: string): void {
	console.error(`[start] ${message}`);
}

function delay(ms: number): Promise<void> {
	return new Promise((resolve) => setTimeout(resolve, ms));
}

let shuttingDown = false;
let zyncbaseProc: ManagedProcess | undefined;
let litestreamProc: ManagedProcess | undefined;
let workerProc: ManagedProcess | undefined;
let nginxProc: ManagedProcess | undefined;
let shutdownPromise: Promise<void> | undefined;

function spawnManaged(
	name: string,
	cmd: string,
	args: string[],
	stopTimeoutMs: number,
	env: NodeJS.ProcessEnv = process.env,
): ManagedProcess {
	const child = spawn(cmd, args, { stdio: "inherit", env });
	const entry: ManagedProcess = {
		name,
		child,
		stopTimeoutMs,
		exited: false,
		exitPromise: Promise.resolve({ code: null, signal: null }),
	};
	entry.exitPromise = new Promise((resolve) => {
		child.once("error", (error) => {
			entry.exited = true;
			logError(`${name} failed to start: ${error.message}`);
			resolve({ code: 1, signal: null });
		});
		child.once("exit", (code, signal) => {
			entry.exited = true;
			resolve({ code, signal });
		});
	});
	entry.exitPromise.then(({ code, signal }) => {
		if (shuttingDown) return;
		const detail = signal ? `signal ${signal}` : `code ${code ?? 1}`;
		logError(`${name} exited unexpectedly (${detail}); shutting down`);
		const exitCode = code && code !== 0 ? code : 1;
		void shutdown(exitCode);
	});
	return entry;
}

async function stopProcess(proc: ManagedProcess | undefined): Promise<void> {
	if (!proc || proc.exited) return;
	log(`stopping ${proc.name}`);
	try {
		proc.child.kill("SIGTERM");
	} catch {
		return;
	}
	const timer = setTimeout(() => {
		if (!proc.exited) {
			logError(`${proc.name} did not exit in time; sending SIGKILL`);
			try {
				proc.child.kill("SIGKILL");
			} catch {
				// Process already exited.
			}
		}
	}, proc.stopTimeoutMs);
	await proc.exitPromise;
	clearTimeout(timer);
}

function removeMetricsAuthFile(): void {
	try {
		rmSync(nginxMetricsAuthPath, { force: true });
	} catch {
		// Best-effort cleanup.
	}
}

function shutdown(exitCode: number): Promise<void> {
	if (shutdownPromise) return shutdownPromise;
	shuttingDown = true;
	shutdownPromise = (async () => {
		// Stop ingress first, then worker, then ZyncBase so SQLite checkpoints cleanly,
		// and finally Litestream so final WAL frames flush to object storage.
		await stopProcess(nginxProc);
		await stopProcess(workerProc);
		await stopProcess(zyncbaseProc);
		await stopProcess(litestreamProc);
		removeMetricsAuthFile();
		process.exit(exitCode);
	})();
	return shutdownPromise;
}

async function waitForHealth(proc: ManagedProcess): Promise<void> {
	const url = `http://127.0.0.1:${zyncbasePort}/health`;
	const deadline = Date.now() + healthTimeoutMs;
	while (Date.now() < deadline) {
		if (proc.exited || shuttingDown) {
			throw new Error("zyncbase exited before /health became ready");
		}
		try {
			const response = await fetch(url);
			if (shuttingDown) return;
			if (response.ok) return;
		} catch {
			// Server is still running startup migrations or binding its port.
		}
		await delay(healthPollMs);
	}
	throw new Error(`timed out waiting for ${url} after ${healthTimeoutMs}ms`);
}

process.on("SIGTERM", () => {
	log("received SIGTERM");
	void shutdown(0);
});
process.on("SIGINT", () => {
	log("received SIGINT");
	void shutdown(0);
});

async function main(): Promise<void> {
	const statsToken = resolveStatsToken();
	log(`starting zyncbase (${zyncbaseConfig})`);
	zyncbaseProc = spawnManaged(
		"zyncbase",
		zyncbaseBin,
		["--config", zyncbaseConfig],
		10_000,
		{ ...process.env, ZYNCBASE_STATS_TOKEN: statsToken },
	);

	await waitForHealth(zyncbaseProc);
	if (shuttingDown) return;
	log(`zyncbase healthy on 127.0.0.1:${zyncbasePort}`);

	if (litestreamReplicaUrl) {
		if (existsSync(litestreamBin) && existsSync(litestreamConfig)) {
			log(`starting litestream (${litestreamConfig})`);
			litestreamProc = spawnManaged(
				"litestream",
				litestreamBin,
				["replicate", "-config", litestreamConfig],
				10_000,
			);
		} else {
			logError(
				"LITESTREAM_REPLICA_URL is set, but litestream binary or config is missing; skipping replication",
			);
		}
	} else {
		log("litestream disabled (LITESTREAM_REPLICA_URL is unset)");
	}

	if (zyncbaseWorker) {
		log(`starting worker (${zyncbaseWorker})`);
		workerProc = spawnManaged(
			"worker",
			process.execPath,
			["run", zyncbaseWorker],
			5_000,
			{ ...process.env, ZYNCBASE_URL: zyncbaseUrl },
		);
	} else {
		log("worker disabled (ZYNCBASE_WORKER is unset)");
	}

	rmSync(nginxMetricsAuthPath, { force: true });
	writeFileSync(
		nginxMetricsAuthPath,
		`proxy_set_header Authorization "Bearer ${statsToken}";\n`,
		{ mode: 0o600 },
	);

	log(`starting nginx (${nginxConfig})`);
	nginxProc = spawnManaged(
		"nginx",
		nginxBin,
		["-e", "stderr", "-c", nginxConfig, "-g", "daemon off;"],
		5_000,
	);
}

main().catch((error) => {
	logError(error instanceof Error ? error.message : String(error));
	void shutdown(1);
});
