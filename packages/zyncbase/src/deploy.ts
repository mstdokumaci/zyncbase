// biome-ignore-all lint/suspicious/noTemplateCurlyInString: generated config and supervisor strings contain literal `${NAME}` placeholders.
import {
	existsSync,
	mkdirSync,
	readFileSync,
	statSync,
	writeFileSync,
} from "node:fs";
import path from "node:path";

export type DeployTarget = "fly";

export const DEPLOY_USAGE = [
	"Usage: zyncbase deploy <command> [options]",
	"",
	"Commands:",
	"  init       Scaffold single-container production deployment files",
	"",
	"Run `zyncbase deploy init --help` for options.",
].join("\n");

export const DEPLOY_INIT_USAGE = [
	"Usage: zyncbase deploy init --fly [dir] [options]",
	"",
	"Scaffold a single-container production deployment (nginx-light + ZyncBase +",
	"optional Bun action worker + optional Litestream replication).",
	"",
	"Targets:",
	"  --fly              Generate Fly.io configuration (fly.toml)",
	"",
	"Options:",
	"  --app <name>       Target app name (default: package.json name or dir name)",
	"  --region <code>    Primary Fly.io 3-letter region code (default: iad)",
	"  --worker <path>    Relative path to the Bun action worker entrypoint",
	"  --litestream       Include optional Litestream replication config and binary",
	"  --force            Overwrite existing deployment files",
	"  -h, --help         Show this help text",
].join("\n");

export interface DeployInitOptions {
	target: DeployTarget;
	dir?: string;
	cwd?: string;
	app?: string;
	region?: string;
	worker?: string;
	litestream?: boolean;
	force?: boolean;
}

export interface DeployInitResult {
	target: DeployTarget;
	targetDir: string;
	version: string;
	appName: string;
	region: string;
	files: string[];
}

interface ParsedDeployInitArgs {
	target?: DeployTarget;
	dir: string;
	app?: string;
	region?: string;
	worker?: string;
	litestream: boolean;
	force: boolean;
	help: boolean;
}

const FLY_APP_NAME_RE = /^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$/;
const FLY_REGION_RE = /^[a-z]{3}$/;

function readPackageVersion(): string {
	const raw = readFileSync(new URL("../package.json", import.meta.url), "utf8");
	const parsed = JSON.parse(raw) as { version?: unknown };
	if (typeof parsed.version !== "string" || !parsed.version) {
		throw new Error("could not read zyncbase package version");
	}
	return parsed.version;
}

function sanitizeAppName(raw: string): string {
	const withoutScope = raw.replace(/^@[^/]+\//, "");
	const cleaned = withoutScope
		.toLowerCase()
		.replace(/[^a-z0-9-]+/g, "-")
		.replace(/-+/g, "-")
		.replace(/^-+|-+$/g, "")
		.slice(0, 63)
		.replace(/-+$/g, "");
	return cleaned || "my-zyncbase-app";
}

function resolveAppName(targetDir: string, explicit?: string): string {
	if (explicit !== undefined) {
		if (!FLY_APP_NAME_RE.test(explicit)) {
			throw new Error(
				`invalid --app "${explicit}": must be 1-63 lowercase letters, digits, or hyphens, starting and ending with a letter or digit`,
			);
		}
		return explicit;
	}
	const pkgPath = path.join(targetDir, "package.json");
	if (existsSync(pkgPath)) {
		try {
			const parsed = JSON.parse(readFileSync(pkgPath, "utf8")) as {
				name?: unknown;
			};
			if (typeof parsed.name === "string" && parsed.name.trim().length > 0) {
				return sanitizeAppName(parsed.name.trim());
			}
		} catch {
			// Fall back to directory basename if package.json is unreadable or invalid JSON.
		}
	}
	return sanitizeAppName(path.basename(targetDir));
}

function validateRegion(region: string): string {
	if (!FLY_REGION_RE.test(region)) {
		throw new Error(
			`invalid --region "${region}": expected a 3-letter lowercase Fly.io region code (for example: iad, fra, sin)`,
		);
	}
	return region;
}

function validateWorkerPath(worker: string): string {
	if (/[\r\n\0]/.test(worker)) {
		throw new Error(
			`invalid --worker: path must not contain line breaks or NUL bytes`,
		);
	}
	const trimmed = worker.trim();
	if (!trimmed) {
		throw new Error("--worker must be a non-empty relative path");
	}
	if (path.isAbsolute(trimmed) || path.win32.isAbsolute(trimmed)) {
		throw new Error(
			`invalid --worker "${worker}": path must be relative to the project root`,
		);
	}
	const normalized = path.posix.normalize(trimmed.replace(/\\/g, "/"));
	if (
		normalized === "." ||
		normalized === ".." ||
		normalized.startsWith("../")
	) {
		throw new Error(
			`invalid --worker "${worker}": path must stay inside the project root`,
		);
	}
	return normalized;
}

function formatDockerEnvValue(value: string): string {
	if (/^[A-Za-z0-9_./:-]+$/.test(value)) return value;
	return `"${value.replace(/([\\"$])/g, "\\$1")}"`;
}

function shellQuote(arg: string): string {
	if (/^[A-Za-z0-9_./:@%+=,-]+$/.test(arg)) return arg;
	return `'${arg.replace(/'/g, "'\\''")}'`;
}

function readOptionValue(
	args: string[],
	index: number,
	flag: string,
): { value: string; nextIndex: number } {
	const next = args[index + 1];
	if (next === undefined || next.startsWith("-")) {
		throw new Error(`missing value for ${flag}\n\n${DEPLOY_INIT_USAGE}`);
	}
	return { value: next, nextIndex: index + 1 };
}

// biome-ignore lint/complexity/noExcessiveCognitiveComplexity: flat CLI option parsing.
function parseDeployInitArgs(args: string[]): ParsedDeployInitArgs {
	if (args.includes("--help") || args.includes("-h")) {
		return {
			dir: ".",
			litestream: false,
			force: false,
			help: true,
		};
	}

	let target: DeployTarget | undefined;
	let dir: string | undefined;
	let app: string | undefined;
	let region: string | undefined;
	let worker: string | undefined;
	let litestream = false;
	let force = false;

	for (let i = 0; i < args.length; i++) {
		const arg = args[i] as string;
		if (arg === "--fly") {
			target = "fly";
		} else if (arg === "--app") {
			const res = readOptionValue(args, i, arg);
			app = res.value;
			i = res.nextIndex;
		} else if (arg === "--region") {
			const res = readOptionValue(args, i, arg);
			region = res.value;
			i = res.nextIndex;
		} else if (arg === "--worker") {
			const res = readOptionValue(args, i, arg);
			worker = res.value;
			i = res.nextIndex;
		} else if (arg === "--litestream") {
			litestream = true;
		} else if (arg === "--force") {
			force = true;
		} else if (arg.startsWith("-")) {
			throw new Error(`unknown option ${arg}\n\n${DEPLOY_INIT_USAGE}`);
		} else if (dir !== undefined) {
			throw new Error(`unexpected argument ${arg}\n\n${DEPLOY_INIT_USAGE}`);
		} else {
			dir = arg;
		}
	}

	if (!target) {
		throw new Error(
			`missing deployment target; pass --fly\n\n${DEPLOY_INIT_USAGE}`,
		);
	}

	return {
		target,
		dir: dir ?? ".",
		app,
		region,
		worker,
		litestream,
		force,
		help: false,
	};
}

function validateExistingTargetDir(targetDir: string, dirArg: string): void {
	if (!existsSync(targetDir)) {
		throw new Error(
			`${dirArg}: directory does not exist (run \`zyncbase init\` first or pass an existing project directory)`,
		);
	}
	if (!statSync(targetDir).isDirectory()) {
		throw new Error(`${dirArg}: path exists and is not a directory`);
	}
}

function buildDockerfile(
	version: string,
	worker: string | undefined,
	litestream: boolean,
): string {
	const litestreamStage = litestream
		? ["", "FROM litestream/litestream:0.3 AS litestream-bin"]
		: [];
	const litestreamCopy = litestream
		? [
				"COPY --from=litestream-bin /usr/local/bin/litestream /usr/local/bin/litestream",
			]
		: [];
	const litestreamEnv = litestream
		? ["ENV LITESTREAM_CONFIG=/app/deploy/litestream.yml"]
		: [];
	const workerEnv = worker
		? `ENV ZYNCBASE_WORKER=${formatDockerEnvValue(worker)}`
		: "# ENV ZYNCBASE_WORKER=src/worker.ts";

	return [
		`FROM ghcr.io/mstdokumaci/zyncbase:${version} AS zyncbase-bin`,
		...litestreamStage,
		"",
		"FROM oven/bun:1-debian AS deps-prod",
		"WORKDIR /app",
		"COPY package.json bun.lock* ./",
		"RUN if [ -f bun.lock ] || [ -f bun.lockb ]; then bun install --frozen-lockfile --production; else bun install --production; fi",
		"",
		"FROM oven/bun:1-debian AS builder",
		"WORKDIR /app",
		"COPY package.json bun.lock* ./",
		"RUN if [ -f bun.lock ] || [ -f bun.lockb ]; then bun install --frozen-lockfile; else bun install; fi",
		"COPY . .",
		`RUN if bun -e "const p = JSON.parse(await Bun.file('package.json').text()); process.exit(p.scripts?.build ? 0 : 1)"; then bun run build; fi && mkdir -p dist`,
		"",
		"FROM oven/bun:1-debian AS runtime",
		"RUN apt-get update \\",
		"  && apt-get install -y --no-install-recommends tini nginx-light \\",
		"  && rm -rf /var/lib/apt/lists/*",
		"WORKDIR /app",
		"COPY --from=zyncbase-bin /usr/local/bin/zyncbase /usr/local/bin/zyncbase",
		...litestreamCopy,
		"COPY --from=deps-prod /app/node_modules ./node_modules",
		"COPY . .",
		"COPY --from=builder /app/dist ./dist",
		"",
		"ENV NODE_ENV=production",
		"ENV ZYNCBASE_CONFIG=/app/zyncbase-config.json",
		"ENV ZYNCBASE_URL=ws://127.0.0.1:3000/ws",
		workerEnv,
		...litestreamEnv,
		"",
		"EXPOSE 8080",
		'HEALTHCHECK --interval=15s --timeout=3s --start-period=15s --retries=3 CMD ["/usr/local/bin/zyncbase", "healthcheck", "--url", "http://127.0.0.1:8080/health"]',
		'ENTRYPOINT ["/usr/bin/tini", "--"]',
		'CMD ["sh", "-c", "if [ \\"$(id -u)\\" = \\"0\\" ]; then mkdir -p /app/data && chown -R bun:bun /app/data && exec setpriv --reuid=$(id -u bun) --regid=$(id -g bun) --init-groups bun run deploy/start.ts; else exec bun run deploy/start.ts; fi"]',
		"",
	].join("\n");
}

function buildDockerignore(): string {
	return [
		".git",
		".gitignore",
		".env",
		".env.*",
		"node_modules",
		"data",
		"dist",
		"test",
		"**/*.test.ts",
		"**/*.test.tsx",
		"*.db",
		"*.db-wal",
		"*.db-shm",
		"",
	].join("\n");
}

function buildNginxConf(): string {
	return [
		"# Debian nginx-light configuration for a single-container ZyncBase deployment.",
		"# Runs cleanly as a non-root user (all PID/temp paths live under /tmp).",
		"worker_processes auto;",
		"pid /tmp/nginx.pid;",
		"error_log /dev/stderr warn;",
		"",
		"events {",
		"  worker_connections 4096;",
		"}",
		"",
		"http {",
		"  include /etc/nginx/mime.types;",
		"  default_type application/octet-stream;",
		"  access_log /dev/stdout;",
		"",
		"  sendfile on;",
		"  tcp_nodelay on;",
		"  keepalive_timeout 65;",
		"",
		"  # Only temp paths for modules compiled into Debian nginx-light.",
		"  client_body_temp_path /tmp/nginx-client-body;",
		"  proxy_temp_path /tmp/nginx-proxy;",
		"",
		"  # WebSocket Connection header handling.",
		"  map $http_upgrade $connection_upgrade {",
		"    default upgrade;",
		"    ''      close;",
		"  }",
		"",
		"  # Extract the real client IP behind Fly Proxy, Cloudflare, or generic proxies",
		"  # so per-IP rate limits never throttle the shared proxy address.",
		"  map $http_x_forwarded_for $first_forwarded_ip {",
		'    default "";',
		'    "~^([^,]+)" $1;',
		"  }",
		"",
		"  map $http_cf_connecting_ip $edge_client_ip {",
		"    default $http_cf_connecting_ip;",
		'    ""      $first_forwarded_ip;',
		"  }",
		"",
		"  map $http_fly_client_ip $client_ip_candidate {",
		"    default $http_fly_client_ip;",
		'    ""      $edge_client_ip;',
		"  }",
		"",
		"  map $client_ip_candidate $client_ip {",
		"    default $client_ip_candidate;",
		'    ""      $remote_addr;',
		"  }",
		"",
		"  limit_req_zone $client_ip zone=zyncbase_edge:10m rate=30r/m;",
		"  limit_req_status 429;",
		"",
		"  server {",
		"    listen 8080;",
		"    server_name _;",
		"",
		"    # Liveness probe forwarded to ZyncBase (returns 503 if write engine degraded).",
		"    location = /health {",
		"      access_log off;",
		"      proxy_pass http://127.0.0.1:3000;",
		"    }",
		"",
		"    # Keep internal telemetry off the public listener. Query over loopback/SSH.",
		"    location ~ ^/(stats|metrics)$ {",
		"      return 404;",
		"    }",
		"",
		"    # ZyncBase ticket exchange and WebSocket endpoint.",
		"    location ~ ^/(auth/ticket|ws) {",
		"      limit_req zone=zyncbase_edge burst=30 nodelay;",
		"      proxy_http_version 1.1;",
		"      proxy_buffering off;",
		"      tcp_nodelay on;",
		"      proxy_read_timeout 3600s;",
		"      proxy_send_timeout 3600s;",
		"      proxy_set_header Upgrade $http_upgrade;",
		"      proxy_set_header Connection $connection_upgrade;",
		"      proxy_set_header Host $host;",
		"      proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;",
		"      proxy_set_header X-Forwarded-Proto $scheme;",
		"      proxy_pass http://127.0.0.1:3000;",
		"    }",
		"",
		"    # Optional custom HTTP routes (disabled by default).",
		"    # Most ZyncBase apps do not need a custom Bun HTTP server — prefer ZyncBase",
		"    # actions plus an external JWKS provider or anonymous auth. Uncomment only if",
		"    # you genuinely need webhooks, OAuth callbacks, or custom HTTP endpoints.",
		"    # location ~ ^/(api|webhooks)(/|$) {",
		"    #   proxy_http_version 1.1;",
		"    #   proxy_set_header Host $host;",
		"    #   proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;",
		"    #   proxy_set_header X-Forwarded-Proto $scheme;",
		"    #   proxy_pass http://127.0.0.1:4000;",
		"    # }",
		"",
		"    # Day-1 static SPA hosting from /app/dist.",
		"    # Strongly recommended: once traffic grows, move dist/ to a CDN such as",
		"    # Cloudflare Workers Static Assets or Vercel so static assets never hit",
		"    # your database container.",
		"    root /app/dist;",
		"    index index.html;",
		"",
		"    location = /index.html {",
		'      add_header Cache-Control "no-cache";',
		"    }",
		"",
		"    location /assets/ {",
		'      add_header Cache-Control "public, max-age=31536000, immutable";',
		"      try_files $uri =404;",
		"    }",
		"",
		"    location / {",
		"      try_files $uri $uri/ /index.html;",
		"    }",
		"  }",
		"}",
		"",
	].join("\n");
}

function buildStartScript(): string {
	return [
		'import { type ChildProcess, spawn } from "node:child_process";',
		'import { existsSync } from "node:fs";',
		"",
		"interface ManagedProcess {",
		"\tname: string;",
		"\tchild: ChildProcess;",
		"\tstopTimeoutMs: number;",
		"\texited: boolean;",
		"\texitPromise: Promise<{ code: number | null; signal: NodeJS.Signals | null }>;",
		"}",
		"",
		"function envInt(name: string, fallback: number): number {",
		"\tconst raw = process.env[name];",
		"\tif (!raw) return fallback;",
		"\tconst value = Number.parseInt(raw, 10);",
		"\tif (!Number.isFinite(value) || value <= 0) {",
		"\t\tthrow new Error(`${name} must be a positive integer, got ${raw}`);",
		"\t}",
		"\treturn value;",
		"}",
		"",
		'const zyncbaseBin = process.env.ZYNCBASE_BIN || "/usr/local/bin/zyncbase";',
		"const zyncbaseConfig =",
		'\tprocess.env.ZYNCBASE_CONFIG || "/app/zyncbase-config.json";',
		'const zyncbasePort = envInt("ZYNCBASE_PORT", 3000);',
		"const zyncbaseUrl =",
		"\tprocess.env.ZYNCBASE_URL || `ws://127.0.0.1:${zyncbasePort}/ws`;",
		'const zyncbaseWorker = (process.env.ZYNCBASE_WORKER || "").trim();',
		'const nginxBin = process.env.NGINX_BIN || "nginx";',
		'const nginxConfig = process.env.NGINX_CONFIG || "/app/deploy/nginx.conf";',
		'const healthTimeoutMs = envInt("HEALTH_TIMEOUT_MS", 60_000);',
		'const healthPollMs = envInt("HEALTH_POLL_MS", 250);',
		"const litestreamBin =",
		'\tprocess.env.LITESTREAM_BIN || "/usr/local/bin/litestream";',
		"const litestreamConfig =",
		'\tprocess.env.LITESTREAM_CONFIG || "/app/deploy/litestream.yml";',
		"const litestreamReplicaUrl = (",
		'\tprocess.env.LITESTREAM_REPLICA_URL || ""',
		").trim();",
		"",
		"function log(message: string): void {",
		"\tconsole.log(`[start] ${message}`);",
		"}",
		"",
		"function logError(message: string): void {",
		"\tconsole.error(`[start] ${message}`);",
		"}",
		"",
		"function delay(ms: number): Promise<void> {",
		"\treturn new Promise((resolve) => setTimeout(resolve, ms));",
		"}",
		"",
		"let shuttingDown = false;",
		"let zyncbaseProc: ManagedProcess | undefined;",
		"let litestreamProc: ManagedProcess | undefined;",
		"let workerProc: ManagedProcess | undefined;",
		"let nginxProc: ManagedProcess | undefined;",
		"let shutdownPromise: Promise<void> | undefined;",
		"",
		"function spawnManaged(",
		"\tname: string,",
		"\tcmd: string,",
		"\targs: string[],",
		"\tstopTimeoutMs: number,",
		"\tenv: NodeJS.ProcessEnv = process.env,",
		"): ManagedProcess {",
		'\tconst child = spawn(cmd, args, { stdio: "inherit", env });',
		"\tconst entry: ManagedProcess = {",
		"\t\tname,",
		"\t\tchild,",
		"\t\tstopTimeoutMs,",
		"\t\texited: false,",
		"\t\texitPromise: Promise.resolve({ code: null, signal: null }),",
		"\t};",
		"\tentry.exitPromise = new Promise((resolve) => {",
		'\t\tchild.once("error", (error) => {',
		"\t\t\tentry.exited = true;",
		"\t\t\tlogError(`${name} failed to start: ${error.message}`);",
		"\t\t\tresolve({ code: 1, signal: null });",
		"\t\t});",
		'\t\tchild.once("exit", (code, signal) => {',
		"\t\t\tentry.exited = true;",
		"\t\t\tresolve({ code, signal });",
		"\t\t});",
		"\t});",
		"\tentry.exitPromise.then(({ code, signal }) => {",
		"\t\tif (shuttingDown) return;",
		"\t\tconst detail = signal ? `signal ${signal}` : `code ${code ?? 1}`;",
		"\t\tlogError(`${name} exited unexpectedly (${detail}); shutting down`);",
		"\t\tconst exitCode = code && code !== 0 ? code : 1;",
		"\t\tvoid shutdown(exitCode);",
		"\t});",
		"\treturn entry;",
		"}",
		"",
		"async function stopProcess(proc: ManagedProcess | undefined): Promise<void> {",
		"\tif (!proc || proc.exited) return;",
		"\tlog(`stopping ${proc.name}`);",
		"\ttry {",
		'\t\tproc.child.kill("SIGTERM");',
		"\t} catch {",
		"\t\treturn;",
		"\t}",
		"\tconst timer = setTimeout(() => {",
		"\t\tif (!proc.exited) {",
		"\t\t\tlogError(`${proc.name} did not exit in time; sending SIGKILL`);",
		"\t\t\ttry {",
		'\t\t\t\tproc.child.kill("SIGKILL");',
		"\t\t\t} catch {",
		"\t\t\t\t// Process already exited.",
		"\t\t\t}",
		"\t\t}",
		"\t}, proc.stopTimeoutMs);",
		"\tawait proc.exitPromise;",
		"\tclearTimeout(timer);",
		"}",
		"",
		"function shutdown(exitCode: number): Promise<void> {",
		"\tif (shutdownPromise) return shutdownPromise;",
		"\tshuttingDown = true;",
		"\tshutdownPromise = (async () => {",
		"\t\t// Stop ingress first, then worker, then ZyncBase so SQLite checkpoints cleanly,",
		"\t\t// and finally Litestream so final WAL frames flush to object storage.",
		"\t\tawait stopProcess(nginxProc);",
		"\t\tawait stopProcess(workerProc);",
		"\t\tawait stopProcess(zyncbaseProc);",
		"\t\tawait stopProcess(litestreamProc);",
		"\t\tprocess.exit(exitCode);",
		"\t})();",
		"\treturn shutdownPromise;",
		"}",
		"",
		"async function waitForHealth(proc: ManagedProcess): Promise<void> {",
		"\tconst url = `http://127.0.0.1:${zyncbasePort}/health`;",
		"\tconst deadline = Date.now() + healthTimeoutMs;",
		"\twhile (Date.now() < deadline) {",
		"\t\tif (proc.exited || shuttingDown) {",
		'\t\t\tthrow new Error("zyncbase exited before /health became ready");',
		"\t\t}",
		"\t\ttry {",
		"\t\t\tconst response = await fetch(url);",
		"\t\t\tif (shuttingDown) return;",
		"\t\t\tif (response.ok) return;",
		"\t\t} catch {",
		"\t\t\t// Server is still running startup migrations or binding its port.",
		"\t\t}",
		"\t\tawait delay(healthPollMs);",
		"\t}",
		"\tthrow new Error(`timed out waiting for ${url} after ${healthTimeoutMs}ms`);",
		"}",
		"",
		'process.on("SIGTERM", () => {',
		'\tlog("received SIGTERM");',
		"\tvoid shutdown(0);",
		"});",
		'process.on("SIGINT", () => {',
		'\tlog("received SIGINT");',
		"\tvoid shutdown(0);",
		"});",
		"",
		"async function main(): Promise<void> {",
		"\tlog(`starting zyncbase (${zyncbaseConfig})`);",
		"\tzyncbaseProc = spawnManaged(",
		'\t\t"zyncbase",',
		"\t\tzyncbaseBin,",
		'\t\t["--config", zyncbaseConfig],',
		"\t\t10_000,",
		"\t);",
		"",
		"\tawait waitForHealth(zyncbaseProc);",
		"\tif (shuttingDown) return;",
		"\tlog(`zyncbase healthy on 127.0.0.1:${zyncbasePort}`);",
		"",
		"\tif (litestreamReplicaUrl) {",
		"\t\tif (existsSync(litestreamBin) && existsSync(litestreamConfig)) {",
		"\t\t\tlog(`starting litestream (${litestreamConfig})`);",
		"\t\t\tlitestreamProc = spawnManaged(",
		'\t\t\t\t"litestream",',
		"\t\t\t\tlitestreamBin,",
		'\t\t\t\t["replicate", "-config", litestreamConfig],',
		"\t\t\t\t10_000,",
		"\t\t\t);",
		"\t\t} else {",
		"\t\t\tlogError(",
		'\t\t\t\t"LITESTREAM_REPLICA_URL is set, but litestream binary or config is missing; skipping replication",',
		"\t\t\t);",
		"\t\t}",
		"\t} else {",
		'\t\tlog("litestream disabled (LITESTREAM_REPLICA_URL is unset)");',
		"\t}",
		"",
		"\tif (zyncbaseWorker) {",
		"\t\tlog(`starting worker (${zyncbaseWorker})`);",
		"\t\tworkerProc = spawnManaged(",
		'\t\t\t"worker",',
		"\t\t\tprocess.execPath,",
		'\t\t\t["run", zyncbaseWorker],',
		"\t\t\t5_000,",
		"\t\t\t{ ...process.env, ZYNCBASE_URL: zyncbaseUrl },",
		"\t\t);",
		"\t} else {",
		'\t\tlog("worker disabled (ZYNCBASE_WORKER is unset)");',
		"\t}",
		"",
		"\tlog(`starting nginx (${nginxConfig})`);",
		"\tnginxProc = spawnManaged(",
		'\t\t"nginx",',
		"\t\tnginxBin,",
		'\t\t["-c", nginxConfig, "-g", "daemon off;"],',
		"\t\t5_000,",
		"\t);",
		"}",
		"",
		"main().catch((error) => {",
		"\tlogError(error instanceof Error ? error.message : String(error));",
		"\tvoid shutdown(1);",
		"});",
		"",
	].join("\n");
}

function buildFlyToml(appName: string, region: string): string {
	return [
		`app = "${appName}"`,
		`primary_region = "${region}"`,
		'kill_signal = "SIGTERM"',
		"# Covers sequential shutdown timeouts (nginx 5s + worker 5s + zyncbase 10s + litestream 10s) + margin.",
		'kill_timeout = "35s"',
		"",
		"[build]",
		'  dockerfile = "Dockerfile"',
		"",
		"[deploy]",
		"  # SQLite single-writer safety: stop the old machine before starting the new one.",
		'  strategy = "immediate"',
		"",
		"[env]",
		'  PORT = "8080"',
		"",
		"[mounts]",
		'  source = "zyncbase_data"',
		'  destination = "/app/data"',
		"  snapshot_retention = 7",
		"",
		"[[vm]]",
		'  cpu_kind = "shared"',
		"  # ZyncBase ThreadBudget requires at least 2 vCPUs.",
		"  cpus = 2",
		'  memory = "1gb"',
		"",
		"[[restart]]",
		"  # Recover from unintended exits without a retry cap; explicit `fly machine stop` still stops the Machine.",
		'  policy = "always"',
		'  processes = ["app"]',
		"",
		"[http_service]",
		"  internal_port = 8080",
		"  force_https = true",
		'  auto_stop_machines = "off"',
		"  # Keep explicitly stopped machines down during maintenance/restore.",
		"  auto_start_machines = false",
		"  min_machines_running = 1",
		'  processes = ["app"]',
		"",
		"  [[http_service.checks]]",
		'    grace_period = "30s"',
		'    interval = "15s"',
		'    method = "GET"',
		'    timeout = "5s"',
		'    path = "/health"',
		"",
	].join("\n");
}

function buildLitestreamConfig(): string {
	return [
		"dbs:",
		"  - path: /app/data/zyncbase.db",
		"    replicas:",
		"      - url: ${LITESTREAM_REPLICA_URL}",
		"",
	].join("\n");
}

function validateAncestorDirs(targetDir: string, relPath: string): void {
	const segments = relPath.split("/");
	for (let i = 1; i < segments.length; i++) {
		const relAncestor = segments.slice(0, i).join("/");
		const ancestor = path.join(targetDir, relAncestor);
		if (existsSync(ancestor) && !statSync(ancestor).isDirectory()) {
			throw new Error(
				`cannot create directory "${relAncestor}": a non-directory exists at that path`,
			);
		}
	}
}

function preflightOutputs(
	targetDir: string,
	outputs: Array<[string, string]>,
	force: boolean,
): void {
	const conflicts: string[] = [];
	for (const [relPath] of outputs) {
		validateAncestorDirs(targetDir, relPath);
		const dest = path.join(targetDir, relPath);
		if (!existsSync(dest)) continue;
		if (statSync(dest).isDirectory()) {
			throw new Error(`cannot write "${relPath}": destination is a directory`);
		}
		if (!force) conflicts.push(relPath);
	}
	if (conflicts.length > 0) {
		throw new Error(
			`refusing to overwrite existing file(s): ${conflicts.join(", ")} (pass --force to replace)`,
		);
	}
}

/** Scaffolds single-container deployment files for the given platform target. */
export function deployInit(options: DeployInitOptions): DeployInitResult {
	const dirArg = options.dir ?? ".";
	const cwd = options.cwd ?? process.cwd();
	const force = options.force === true;
	const litestream = options.litestream === true;
	const targetDir = path.resolve(cwd, dirArg);

	validateExistingTargetDir(targetDir, dirArg);

	const appName = resolveAppName(targetDir, options.app);
	const region = validateRegion(options.region ?? "iad");
	const worker =
		options.worker !== undefined
			? validateWorkerPath(options.worker)
			: undefined;
	const version = readPackageVersion();

	const outputs: Array<[string, string]> = [
		["Dockerfile", buildDockerfile(version, worker, litestream)],
		[".dockerignore", buildDockerignore()],
		["deploy/nginx.conf", buildNginxConf()],
		["deploy/start.ts", buildStartScript()],
	];

	if (options.target === "fly") {
		outputs.push(["fly.toml", buildFlyToml(appName, region)]);
	}

	if (litestream) {
		outputs.push(["deploy/litestream.yml", buildLitestreamConfig()]);
	}

	// Preflight every ancestor directory and destination path before writing so
	// invalid paths or missing --force never leave partial files.
	preflightOutputs(targetDir, outputs, force);

	for (const [relPath, content] of outputs) {
		const dest = path.join(targetDir, relPath);
		mkdirSync(path.dirname(dest), { recursive: true });
		writeFileSync(dest, content, "utf8");
	}

	return {
		target: options.target,
		targetDir,
		version,
		appName,
		region,
		files: outputs.map(([relPath]) => relPath),
	};
}

/** CLI entry for `zyncbase deploy`. */
export async function runDeployCli(
	args: string[],
	cwd: string = process.cwd(),
): Promise<void> {
	const subcommand = args[0];
	if (!subcommand || subcommand === "--help" || subcommand === "-h") {
		console.log(DEPLOY_USAGE);
		return;
	}
	if (subcommand !== "init") {
		throw new Error(
			`unknown deploy command "${subcommand}"\n\n${DEPLOY_USAGE}`,
		);
	}

	const parsed = parseDeployInitArgs(args.slice(1));
	if (parsed.help) {
		console.log(DEPLOY_INIT_USAGE);
		return;
	}

	const result = deployInit({
		target: parsed.target as DeployTarget,
		dir: parsed.dir,
		cwd,
		app: parsed.app,
		region: parsed.region,
		worker: parsed.worker,
		litestream: parsed.litestream,
		force: parsed.force,
	});

	console.log(
		`Scaffolded ${result.target} deployment files in ${result.targetDir}:`,
	);
	for (const file of result.files) {
		console.log(`  ${file}`);
	}
	console.log("");
	console.log("Before deploying:");
	console.log(
		'  - Set "server.host": "127.0.0.1" in zyncbase-config.json so clients connect only through nginx.',
	);
	console.log(
		`  - Set "security.allowedOrigins": ["https://${result.appName}.fly.dev"] and "security.allowLocalhost": false.`,
	);
	console.log("");
	console.log("Next steps (Fly.io):");
	console.log(`  fly apps create ${result.appName}`);
	console.log(
		`  fly volumes create zyncbase_data --app ${result.appName} --region ${result.region} --size 3 --count 1 --snapshot-retention 7 -y`,
	);
	const secretFlags = [
		'ZYNCBASE_JWT_SECRET="$(openssl rand -hex 32)"',
		'ZYNCBASE_SERVICE_SECRET="$(openssl rand -hex 32)"',
	];
	if (parsed.litestream) {
		secretFlags.push(
			'LITESTREAM_REPLICA_URL="s3://<bucket>/zyncbase"',
			'LITESTREAM_ACCESS_KEY_ID="<key>"',
			'LITESTREAM_SECRET_ACCESS_KEY="<secret>"',
		);
	}
	console.log(
		`  fly secrets set --app ${result.appName} ${secretFlags.join(" ")}`,
	);
	if (result.targetDir !== path.resolve(cwd)) {
		console.log(`  cd ${shellQuote(parsed.dir)}`);
	}
	console.log("  fly deploy --ha=false");
}
