// biome-ignore-all lint/suspicious/noTemplateCurlyInString: generated config strings contain literal `${NAME}` placeholders.

import {
	afterAll,
	describe,
	expect,
	setDefaultTimeout,
	spyOn,
	test,
} from "bun:test";
import { spawn, spawnSync } from "node:child_process";
import {
	chmodSync,
	existsSync,
	mkdirSync,
	mkdtempSync,
	readFileSync,
	rmSync,
	writeFileSync,
} from "node:fs";
import { createServer } from "node:net";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { deployInit, runDeployCli } from "../src/deploy";
import { initProject } from "../src/init";

setDefaultTimeout(30_000);

const pkgRoot = resolve(import.meta.dir, "..");
const builtCli = join(pkgRoot, "dist/cli.js");
const pkgVersion = (
	JSON.parse(readFileSync(join(pkgRoot, "package.json"), "utf8")) as {
		version: string;
	}
).version;

const tempRoot = mkdtempSync(join(tmpdir(), "zyncbase-deploy-test-"));
afterAll(() => {
	rmSync(tempRoot, { recursive: true, force: true });
});

let seq = 0;
function nextAppDir(label = "app"): string {
	const dir = join(tempRoot, `${label}-${++seq}`);
	initProject({ dir, cwd: tempRoot });
	return dir;
}

async function freePort(): Promise<number> {
	return new Promise((resolvePort, reject) => {
		const server = createServer();
		server.once("error", reject);
		server.listen(0, "127.0.0.1", () => {
			const addr = server.address();
			const port = typeof addr === "object" && addr ? addr.port : 0;
			server.close(() => resolvePort(port));
		});
	});
}

function writeExecutable(filePath: string, body: string): void {
	writeFileSync(filePath, body, "utf8");
	chmodSync(filePath, 0o755);
}

async function waitForFileLines(
	filePath: string,
	expectedLines: string | string[],
	timeoutMs = 10_000,
): Promise<string[]> {
	const required = Array.isArray(expectedLines)
		? expectedLines
		: [expectedLines];
	const deadline = Date.now() + timeoutMs;
	while (Date.now() < deadline) {
		if (existsSync(filePath)) {
			const lines = readFileSync(filePath, "utf8")
				.split("\n")
				.filter((line) => line.length > 0);
			if (required.every((line) => lines.includes(line))) return lines;
		}
		await new Promise((r) => setTimeout(r, 50));
	}
	const actual = existsSync(filePath) ? readFileSync(filePath, "utf8") : "";
	throw new Error(
		`timed out waiting for ${JSON.stringify(required)} in ${filePath}; got:\n${actual}`,
	);
}

describe("zyncbase deploy init --fly", () => {
	test("scaffolds default single-container Fly.io files", () => {
		const target = nextAppDir("default-fly");
		const result = deployInit({ target: "fly", dir: target, cwd: tempRoot });

		expect(result.target).toBe("fly");
		expect(result.targetDir).toBe(target);
		expect(result.version).toBe(pkgVersion);
		expect(result.region).toBe("iad");
		expect(result.files).toEqual([
			"Dockerfile",
			".dockerignore",
			"deploy/nginx.conf",
			"deploy/start.ts",
			"fly.toml",
		]);
		expect(existsSync(join(target, "deploy/litestream.yml"))).toBe(false);

		const dockerfile = readFileSync(join(target, "Dockerfile"), "utf8");
		expect(dockerfile).toContain(
			`FROM ghcr.io/mstdokumaci/zyncbase:${pkgVersion} AS zyncbase-bin`,
		);
		expect(dockerfile).not.toContain(`:v${pkgVersion}`);
		expect(dockerfile).toContain("tini nginx-light");
		expect(dockerfile).toContain("# ENV ZYNCBASE_WORKER=src/worker.ts");
		expect(dockerfile).not.toContain("litestream");

		const flyToml = readFileSync(join(target, "fly.toml"), "utf8");
		expect(flyToml).toContain(`app = "${result.appName}"`);
		expect(flyToml).toContain('primary_region = "iad"');
		expect(flyToml).toContain('kill_signal = "SIGTERM"');
		expect(flyToml).toContain('kill_timeout = "35s"');
		expect(flyToml).toContain("cpus = 2");
		expect(flyToml).toContain('strategy = "immediate"');
		expect(flyToml).toContain("[[restart]]");
		expect(flyToml).toContain('policy = "always"');
		expect(flyToml).toContain('auto_stop_machines = "off"');
		expect(flyToml).toContain("auto_start_machines = false");
		expect(flyToml).toContain("min_machines_running = 1");
		expect(flyToml).toContain('destination = "/app/data"');
		expect(flyToml).toContain("snapshot_retention = 7");
		expect(flyToml).toContain("[metrics]");
		expect(flyToml).toContain("port = 8081");
		expect(flyToml).toContain('path = "/metrics"');

		const nginx = readFileSync(join(target, "deploy/nginx.conf"), "utf8");
		expect(nginx).toContain("error_log stderr warn;");
		expect(nginx).toContain("access_log off;");
		expect(nginx).toContain("client_body_temp_path /tmp/nginx-client-body;");
		expect(nginx).toContain("proxy_temp_path       /tmp/nginx-proxy;");
		expect(nginx).toContain("fastcgi_temp_path     /tmp/nginx-fastcgi;");
		expect(nginx).toContain("uwsgi_temp_path       /tmp/nginx-uwsgi;");
		expect(nginx).toContain("scgi_temp_path        /tmp/nginx-scgi;");
		expect(nginx).toContain("listen 8080;");
		expect(nginx).toContain("listen [::]:8080;");
		expect(nginx).toContain("listen 8081;");
		expect(nginx).toContain("listen [::]:8081;");
		expect(nginx).toContain("location = /metrics");
		expect(nginx).toContain("include /tmp/nginx-metrics-auth.conf*;");
		expect(nginx).toContain("return 405;");
		expect(nginx).toContain("limit_req_zone $client_ip zone=zyncbase_edge");
		expect(nginx).toContain("map $http_fly_client_ip");
		expect(nginx).toContain("map $http_cf_connecting_ip");
		expect(nginx).toContain("location ~ ^/(auth/|ws)");
		expect(nginx).toMatch(
			/location = \/health \{[\s\S]*?proxy_http_version 1\.1;[\s\S]*?proxy_set_header Connection "";[\s\S]*?proxy_pass http:\/\/127\.0\.0\.1:3000;[\s\S]*?\}/,
		);
		expect(nginx).toContain("try_files $uri $uri/ /index.html;");
		expect(nginx).toContain("Cloudflare Workers Static Assets");
		expect(nginx).toContain("# location ~ ^/(api|webhooks)(/|$)");
		expect(nginx).not.toMatch(/^\s*proxy_pass http:\/\/127\.0\.0\.1:4000;/m);

		const startTs = readFileSync(join(target, "deploy/start.ts"), "utf8");
		expect(startTs).toContain(
			'["-e", "stderr", "-c", nginxConfig, "-g", "daemon off;"]',
		);
	});

	test("supports --app, --region, --worker, and --litestream", async () => {
		const target = nextAppDir("full-fly");
		const lines: string[] = [];
		const logSpy = spyOn(console, "log").mockImplementation((...args) => {
			lines.push(args.join(" "));
		});
		try {
			await runDeployCli(
				[
					"init",
					"--fly",
					target,
					"--app",
					"my-prod-sync",
					"--region",
					"fra",
					"--worker",
					"./src/worker.ts",
					"--litestream",
				],
				tempRoot,
			);
		} finally {
			logSpy.mockRestore();
		}

		const dockerfile = readFileSync(join(target, "Dockerfile"), "utf8");
		expect(dockerfile).toContain("ENV ZYNCBASE_WORKER=src/worker.ts");
		expect(dockerfile).toContain(
			"FROM litestream/litestream:0.3 AS litestream-bin",
		);
		expect(dockerfile).toContain(
			"COPY --from=litestream-bin /usr/local/bin/litestream /usr/local/bin/litestream",
		);
		expect(dockerfile).toContain(
			"ENV LITESTREAM_CONFIG=/app/deploy/litestream.yml",
		);

		const flyToml = readFileSync(join(target, "fly.toml"), "utf8");
		expect(flyToml).toContain('app = "my-prod-sync"');
		expect(flyToml).toContain('primary_region = "fra"');

		const litestream = readFileSync(
			join(target, "deploy/litestream.yml"),
			"utf8",
		);
		expect(litestream).toContain("path: /app/data/zyncbase.db");
		expect(litestream).toContain("url: ${LITESTREAM_REPLICA_URL}");

		const output = lines.join("\n");
		expect(output).toContain("--snapshot-retention 7");
		expect(output).toContain("security.statsToken");
		expect(output).toContain("ZYNCBASE_STATS_TOKEN");
		const secretsLine = lines.find((line) => line.includes("fly secrets set"));
		expect(secretsLine).toBeDefined();
		expect(secretsLine).not.toContain("ZYNCBASE_STATS_TOKEN");
		expect(output).toContain("LITESTREAM_REPLICA_URL");
		expect(output).toContain(`  cd ${target}\n  fly deploy --ha=false`);
	});

	test("quotes worker paths with spaces and rejects line breaks", () => {
		const target = nextAppDir("worker-quoting");
		deployInit({
			target: "fly",
			dir: target,
			cwd: tempRoot,
			worker: "src/my worker.ts",
		});
		const dockerfile = readFileSync(join(target, "Dockerfile"), "utf8");
		expect(dockerfile).toContain('ENV ZYNCBASE_WORKER="src/my worker.ts"');

		const badTarget = nextAppDir("worker-newline");
		expect(() =>
			deployInit({
				target: "fly",
				dir: badTarget,
				cwd: tempRoot,
				worker: "src/worker.ts\nRUN echo oops",
			}),
		).toThrow(/line breaks/);
		expect(existsSync(join(badTarget, "Dockerfile"))).toBe(false);
		expect(() =>
			deployInit({
				target: "fly",
				dir: badTarget,
				cwd: tempRoot,
				worker: "src/worker.ts\r\nfoo",
			}),
		).toThrow(/line breaks/);
	});

	test("shell-quotes cd for dirs with spaces and omits cd for current dir", async () => {
		const spacedDir = nextAppDir("my app's dir");
		const lines: string[] = [];
		const logSpy = spyOn(console, "log").mockImplementation((...args) => {
			lines.push(args.join(" "));
		});
		try {
			await runDeployCli(["init", "--fly", spacedDir], tempRoot);
			await runDeployCli(["init", "--fly", "--force", "."], spacedDir);
		} finally {
			logSpy.mockRestore();
		}
		const output = lines.join("\n");
		expect(output).toContain(
			`  cd '${spacedDir.replace(/'/g, "'\\''")}'\n  fly deploy --ha=false`,
		);
		const secondCallOutput = output.slice(output.indexOf("Scaffolded fly", 1));
		expect(secondCallOutput).not.toContain("  cd ");
		expect(secondCallOutput).toContain("  fly deploy --ha=false");
	});

	test("rejects blocking ancestor files and directory destinations even with --force", () => {
		const blockedParent = nextAppDir("blocked-parent");
		writeFileSync(join(blockedParent, "deploy"), "not-a-dir\n");
		expect(() =>
			deployInit({ target: "fly", dir: blockedParent, cwd: tempRoot }),
		).toThrow(/non-directory exists/);
		expect(existsSync(join(blockedParent, "Dockerfile"))).toBe(false);
		expect(() =>
			deployInit({
				target: "fly",
				dir: blockedParent,
				cwd: tempRoot,
				force: true,
			}),
		).toThrow(/non-directory exists/);
		expect(existsSync(join(blockedParent, "Dockerfile"))).toBe(false);

		const dirDest = nextAppDir("dir-dest");
		mkdirSync(join(dirDest, "fly.toml"));
		expect(() =>
			deployInit({ target: "fly", dir: dirDest, cwd: tempRoot, force: true }),
		).toThrow(/destination is a directory/);
		expect(existsSync(join(dirDest, "Dockerfile"))).toBe(false);
		expect(existsSync(join(dirDest, "deploy/nginx.conf"))).toBe(false);
	});

	test("derives app name from scoped package.json name or directory name", () => {
		const scopedDir = nextAppDir("raw-dir");
		writeFileSync(
			join(scopedDir, "package.json"),
			JSON.stringify({ name: "@acme/My_Realtime.App" }),
		);
		const scoped = deployInit({
			target: "fly",
			dir: scopedDir,
			cwd: tempRoot,
		});
		expect(scoped.appName).toBe("my-realtime-app");

		const noPkgDir = join(tempRoot, "No_Pkg.App");
		mkdirSync(noPkgDir, { recursive: true });
		const noPkg = deployInit({
			target: "fly",
			dir: noPkgDir,
			cwd: tempRoot,
		});
		expect(noPkg.appName).toBe("no-pkg-app");
	});

	test("refuses to overwrite existing files without --force and leaves no partial writes", () => {
		const target = nextAppDir("no-overwrite");
		writeFileSync(join(target, "fly.toml"), "keep-me\n");

		expect(() =>
			deployInit({ target: "fly", dir: target, cwd: tempRoot }),
		).toThrow(/fly\.toml.*--force/);
		expect(readFileSync(join(target, "fly.toml"), "utf8")).toBe("keep-me\n");
		expect(existsSync(join(target, "Dockerfile"))).toBe(false);
		expect(existsSync(join(target, "deploy/nginx.conf"))).toBe(false);

		deployInit({ target: "fly", dir: target, cwd: tempRoot, force: true });
		expect(readFileSync(join(target, "fly.toml"), "utf8")).toContain(
			'strategy = "immediate"',
		);
	});

	test("validates subcommand, target, flags, paths, and target directory", async () => {
		const target = nextAppDir("validation");
		const missingDir = join(tempRoot, "does-not-exist");
		const filePath = join(tempRoot, "a-file");
		writeFileSync(filePath, "hi");

		await expect(runDeployCli(["bogus"], tempRoot)).rejects.toThrow(
			/unknown deploy command/,
		);
		await expect(runDeployCli(["init", target], tempRoot)).rejects.toThrow(
			/--fly/,
		);
		await expect(
			runDeployCli(["init", "--fly", "--unknown", target], tempRoot),
		).rejects.toThrow(/unknown option/);
		await expect(
			runDeployCli(["init", "--fly", "--app", "BAD_NAME", target], tempRoot),
		).rejects.toThrow(/invalid --app/);
		await expect(
			runDeployCli(["init", "--fly", "--region", "us-east", target], tempRoot),
		).rejects.toThrow(/invalid --region/);
		await expect(
			runDeployCli(
				["init", "--fly", "--worker", "../escape.ts", target],
				tempRoot,
			),
		).rejects.toThrow(/inside the project root/);
		await expect(
			runDeployCli(
				["init", "--fly", "--worker", "/abs/worker.ts", target],
				tempRoot,
			),
		).rejects.toThrow(/relative/);
		await expect(
			runDeployCli(["init", "--fly", "--app"], tempRoot),
		).rejects.toThrow(/missing value/);
		await expect(
			runDeployCli(["init", "--fly", target, "extra"], tempRoot),
		).rejects.toThrow(/unexpected argument/);
		await expect(runDeployCli(["init", "--fly", missingDir])).rejects.toThrow(
			/does not exist/,
		);
		await expect(runDeployCli(["init", "--fly", filePath])).rejects.toThrow(
			/not a directory/,
		);

		const lines: string[] = [];
		const logSpy = spyOn(console, "log").mockImplementation((...args) => {
			lines.push(args.join(" "));
		});
		try {
			await runDeployCli(["--help"], tempRoot);
			await runDeployCli(["init", "--help"], tempRoot);
		} finally {
			logSpy.mockRestore();
		}
		expect(lines.join("\n")).toContain("Usage: zyncbase deploy");
		expect(lines.join("\n")).toContain("Usage: zyncbase deploy init --fly");
		expect(existsSync(join(target, "fly.toml"))).toBe(false);
	});

	test("built CLI runs under Node", () => {
		if (!existsSync(builtCli)) {
			throw new Error("Run bun run --filter zyncbase build before testing");
		}
		const target = nextAppDir("node-deploy");
		const res = spawnSync(
			"node",
			[builtCli, "deploy", "init", "--fly", target],
			{
				cwd: tempRoot,
				encoding: "utf8",
			},
		);
		expect(res.status).toBe(0);
		expect(existsSync(join(target, "fly.toml"))).toBe(true);
		expect(existsSync(join(target, "deploy/nginx.conf"))).toBe(true);
		expect(existsSync(join(target, "deploy/start.ts"))).toBe(true);
	});
});

describe("generated deploy/start.ts supervisor", () => {
	function setupFakeProcesses(target: string) {
		const eventsFile = join(target, "events.log");
		const fakeZync = join(target, "fake-zyncbase");
		const fakeNginx = join(target, "fake-nginx");
		const fakeLitestream = join(target, "fake-litestream");
		const fakeWorker = join(target, "fake-worker.ts");

		writeExecutable(
			fakeZync,
			`#!/usr/bin/env bun
import { appendFileSync } from "node:fs";
process.stderr.write("fake-zync-stderr-ready\\n");
const port = Number(process.env.ZYNCBASE_PORT);
const events = process.env.EVENTS_FILE!;
let server: ReturnType<typeof Bun.serve> | undefined;
process.on("SIGTERM", () => {
  appendFileSync(events, "stop:zyncbase\\n");
  server?.stop(true);
  process.exit(0);
});
let healthy = false;
server = Bun.serve({
  hostname: "127.0.0.1",
  port,
  fetch(req) {
    if (new URL(req.url).pathname === "/health" && healthy) {
      return new Response("ok", { status: 200 });
    }
    return new Response("migrating", { status: 503 });
  },
});
appendFileSync(events, "start:zyncbase\\n");
setTimeout(() => {
  healthy = true;
  appendFileSync(events, "healthy:zyncbase\\n");
}, 120);
setInterval(() => {}, 1000);
`,
		);

		writeExecutable(
			fakeNginx,
			`#!/usr/bin/env bun
import { appendFileSync } from "node:fs";
const events = process.env.EVENTS_FILE!;
process.on("SIGTERM", () => {
  appendFileSync(events, "stop:nginx\\n");
  process.exit(0);
});
appendFileSync(events, "start:nginx\\n");
setInterval(() => {}, 1000);
`,
		);

		writeExecutable(
			fakeLitestream,
			`#!/usr/bin/env bun
import { appendFileSync } from "node:fs";
const events = process.env.EVENTS_FILE!;
process.on("SIGTERM", () => {
  appendFileSync(events, "stop:litestream\\n");
  process.exit(0);
});
appendFileSync(events, "start:litestream\\n");
setInterval(() => {}, 1000);
`,
		);

		writeFileSync(
			fakeWorker,
			`import { appendFileSync, existsSync } from "node:fs";
const events = process.env.EVENTS_FILE!;
process.on("SIGTERM", () => {
  appendFileSync(events, "stop:worker\\n");
  process.exit(0);
});
appendFileSync(events, "start:worker:" + (process.env.ZYNCBASE_URL ?? "") + "\\n");
const crashFile = process.env.CRASH_WORKER_FILE;
if (crashFile) {
  const timer = setInterval(() => {
    if (existsSync(crashFile)) {
      clearInterval(timer);
      process.exit(2);
    }
  }, 20);
}
setInterval(() => {}, 1000);
`,
			"utf8",
		);

		return { eventsFile, fakeZync, fakeNginx, fakeLitestream, fakeWorker };
	}

	test("starts in order and shuts down nginx -> worker -> zyncbase -> litestream", async () => {
		const target = nextAppDir("supervisor-order");
		deployInit({
			target: "fly",
			dir: target,
			cwd: tempRoot,
			litestream: true,
		});
		const port = await freePort();
		const fakes = setupFakeProcesses(target);

		const child = spawn(
			process.execPath,
			["run", join(target, "deploy/start.ts")],
			{
				cwd: target,
				env: {
					...process.env,
					EVENTS_FILE: fakes.eventsFile,
					ZYNCBASE_BIN: fakes.fakeZync,
					ZYNCBASE_CONFIG: join(target, "zyncbase-config.json"),
					ZYNCBASE_PORT: String(port),
					ZYNCBASE_URL: `ws://127.0.0.1:${port}/ws`,
					ZYNCBASE_WORKER: fakes.fakeWorker,
					NGINX_BIN: fakes.fakeNginx,
					NGINX_CONFIG: join(target, "deploy/nginx.conf"),
					NGINX_METRICS_AUTH_PATH: join(target, "nginx-metrics-auth.conf"),
					LITESTREAM_BIN: fakes.fakeLitestream,
					LITESTREAM_CONFIG: join(target, "deploy/litestream.yml"),
					LITESTREAM_REPLICA_URL: "s3://test-bucket/zyncbase",
					HEALTH_POLL_MS: "40",
				},
				stdio: "pipe",
			},
		);

		const exitPromise = new Promise<number | null>((resolveExit) => {
			child.once("exit", (code) => resolveExit(code));
		});

		const workerStart = `start:worker:ws://127.0.0.1:${port}/ws`;
		await waitForFileLines(fakes.eventsFile, [
			"start:litestream",
			workerStart,
			"start:nginx",
		]);
		child.kill("SIGTERM");
		const exitCode = await exitPromise;
		expect(exitCode).toBe(0);

		const events = readFileSync(fakes.eventsFile, "utf8")
			.split("\n")
			.filter(Boolean);
		expect(events.slice(0, 2)).toEqual(["start:zyncbase", "healthy:zyncbase"]);
		expect(new Set(events.slice(2, 5))).toEqual(
			new Set(["start:litestream", workerStart, "start:nginx"]),
		);
		expect(events.slice(5)).toEqual([
			"stop:nginx",
			"stop:worker",
			"stop:zyncbase",
			"stop:litestream",
		]);
	});

	test("runs cleanly with neither worker nor litestream configured", async () => {
		const target = nextAppDir("supervisor-minimal");
		deployInit({ target: "fly", dir: target, cwd: tempRoot });
		const port = await freePort();
		const fakes = setupFakeProcesses(target);

		const child = spawn(
			process.execPath,
			["run", join(target, "deploy/start.ts")],
			{
				cwd: target,
				env: {
					...process.env,
					EVENTS_FILE: fakes.eventsFile,
					ZYNCBASE_BIN: fakes.fakeZync,
					ZYNCBASE_CONFIG: join(target, "zyncbase-config.json"),
					ZYNCBASE_PORT: String(port),
					ZYNCBASE_WORKER: "",
					LITESTREAM_REPLICA_URL: "",
					NGINX_BIN: fakes.fakeNginx,
					NGINX_CONFIG: join(target, "deploy/nginx.conf"),
					NGINX_METRICS_AUTH_PATH: join(target, "nginx-metrics-auth.conf"),
					HEALTH_POLL_MS: "40",
				},
				stdio: "pipe",
			},
		);

		const exitPromise = new Promise<number | null>((resolveExit) => {
			child.once("exit", (code) => resolveExit(code));
		});

		await waitForFileLines(fakes.eventsFile, "start:nginx");
		child.kill("SIGTERM");
		expect(await exitPromise).toBe(0);

		const events = readFileSync(fakes.eventsFile, "utf8")
			.split("\n")
			.filter(Boolean);
		expect(events).toEqual([
			"start:zyncbase",
			"healthy:zyncbase",
			"start:nginx",
			"stop:nginx",
			"stop:zyncbase",
		]);
	});

	test("restarts worker with exponential backoff without tearing down zyncbase or nginx", async () => {
		const target = nextAppDir("supervisor-worker-backoff");
		deployInit({ target: "fly", dir: target, cwd: tempRoot });
		const port = await freePort();
		const fakes = setupFakeProcesses(target);
		const counterFile = join(target, "worker-runs.txt");
		const flakyWorker = join(target, "flaky-worker.ts");
		writeFileSync(
			flakyWorker,
			`import { appendFileSync, readFileSync, existsSync } from "node:fs";
const events = process.env.EVENTS_FILE!;
const counter = process.env.COUNTER_FILE!;
const runs = existsSync(counter) ? readFileSync(counter, "utf8").trim().split("\\n").filter(Boolean).length : 0;
const attempt = runs + 1;
appendFileSync(counter, String(attempt) + "\\n");
if (attempt <= 2) {
  appendFileSync(events, "start:worker:" + attempt + "\\n");
  process.exit(2);
}
process.on("SIGTERM", () => {
  appendFileSync(events, "stop:worker:" + attempt + "\\n");
  process.exit(0);
});
appendFileSync(events, "start:worker:" + attempt + "\\n");
setInterval(() => {}, 1000);
`,
			"utf8",
		);

		const child = spawn(
			process.execPath,
			["run", join(target, "deploy/start.ts")],
			{
				cwd: target,
				env: {
					...process.env,
					EVENTS_FILE: fakes.eventsFile,
					COUNTER_FILE: counterFile,
					ZYNCBASE_BIN: fakes.fakeZync,
					ZYNCBASE_CONFIG: join(target, "zyncbase-config.json"),
					ZYNCBASE_PORT: String(port),
					ZYNCBASE_URL: `ws://127.0.0.1:${port}/ws`,
					ZYNCBASE_WORKER: flakyWorker,
					NGINX_BIN: fakes.fakeNginx,
					NGINX_CONFIG: join(target, "deploy/nginx.conf"),
					NGINX_METRICS_AUTH_PATH: join(target, "nginx-metrics-auth.conf"),
					HEALTH_POLL_MS: "40",
					RESTART_INITIAL_MS: "40",
					RESTART_MAX_MS: "160",
					RESTART_RESET_MS: "60000",
				},
				stdio: "pipe",
			},
		);

		let stderr = "";
		child.stderr?.on("data", (chunk) => {
			stderr += chunk.toString();
		});
		const exitPromise = new Promise<number | null>((resolveExit) => {
			child.once("exit", (code) => resolveExit(code));
		});

		await waitForFileLines(fakes.eventsFile, [
			"start:nginx",
			"start:worker:1",
			"start:worker:2",
			"start:worker:3",
		]);
		const beforeStop = readFileSync(fakes.eventsFile, "utf8")
			.split("\n")
			.filter(Boolean);
		expect(beforeStop).not.toContain("stop:nginx");
		expect(beforeStop).not.toContain("stop:zyncbase");

		child.kill("SIGTERM");
		expect(await exitPromise).toBe(0);

		expect(stderr).toContain(
			"worker exited unexpectedly (code 2); restarting in 40ms (attempt 1)",
		);
		expect(stderr).toContain(
			"worker exited unexpectedly (code 2); restarting in 80ms (attempt 2)",
		);
		expect(stderr).toContain("fake-zync-stderr-ready");

		const events = readFileSync(fakes.eventsFile, "utf8")
			.split("\n")
			.filter(Boolean);
		expect(events).toContain("stop:nginx");
		expect(events).toContain("stop:worker:3");
		expect(events).toContain("stop:zyncbase");
	});

	test("cancels pending worker restart timer cleanly on SIGTERM", async () => {
		const target = nextAppDir("supervisor-cancel-restart");
		deployInit({ target: "fly", dir: target, cwd: tempRoot });
		const port = await freePort();
		const fakes = setupFakeProcesses(target);
		const crashFile = join(target, "crash-worker");

		const child = spawn(
			process.execPath,
			["run", join(target, "deploy/start.ts")],
			{
				cwd: target,
				env: {
					...process.env,
					EVENTS_FILE: fakes.eventsFile,
					ZYNCBASE_BIN: fakes.fakeZync,
					ZYNCBASE_CONFIG: join(target, "zyncbase-config.json"),
					ZYNCBASE_PORT: String(port),
					ZYNCBASE_URL: `ws://127.0.0.1:${port}/ws`,
					ZYNCBASE_WORKER: fakes.fakeWorker,
					CRASH_WORKER_FILE: crashFile,
					NGINX_BIN: fakes.fakeNginx,
					NGINX_CONFIG: join(target, "deploy/nginx.conf"),
					NGINX_METRICS_AUTH_PATH: join(target, "nginx-metrics-auth.conf"),
					HEALTH_POLL_MS: "40",
					RESTART_INITIAL_MS: "5000",
				},
				stdio: "pipe",
			},
		);

		let stderr = "";
		const waitForRestartLog = new Promise<void>((resolveLog) => {
			child.stderr?.on("data", (chunk) => {
				stderr += chunk.toString();
				if (stderr.includes("restarting in 5000ms (attempt 1)")) resolveLog();
			});
		});
		const exitPromise = new Promise<number | null>((resolveExit) => {
			child.once("exit", (code) => resolveExit(code));
		});

		await waitForFileLines(fakes.eventsFile, [
			"start:nginx",
			`start:worker:ws://127.0.0.1:${port}/ws`,
		]);
		writeFileSync(crashFile, "1\n", "utf8");
		await waitForRestartLog;

		const shutdownStart = Date.now();
		child.kill("SIGTERM");
		expect(await exitPromise).toBe(0);
		expect(Date.now() - shutdownStart).toBeLessThan(2_000);

		const events = readFileSync(fakes.eventsFile, "utf8")
			.split("\n")
			.filter(Boolean);
		expect(events.filter((e) => e.startsWith("start:worker"))).toHaveLength(1);
	});

	test("restarts litestream on crash without tearing down zyncbase or nginx", async () => {
		const target = nextAppDir("supervisor-litestream-restart");
		deployInit({
			target: "fly",
			dir: target,
			cwd: tempRoot,
			litestream: true,
		});
		const port = await freePort();
		const fakes = setupFakeProcesses(target);
		const counterFile = join(target, "litestream-runs.txt");
		const flakyLitestream = join(target, "flaky-litestream");
		writeExecutable(
			flakyLitestream,
			`#!/usr/bin/env bun
import { appendFileSync, readFileSync, existsSync } from "node:fs";
const events = process.env.EVENTS_FILE!;
const counter = process.env.COUNTER_FILE!;
const runs = existsSync(counter) ? readFileSync(counter, "utf8").trim().split("\\n").filter(Boolean).length : 0;
const attempt = runs + 1;
appendFileSync(counter, String(attempt) + "\\n");
if (attempt === 1) {
  appendFileSync(events, "start:litestream:" + attempt + "\\n");
  process.exit(1);
}
process.on("SIGTERM", () => {
  appendFileSync(events, "stop:litestream:" + attempt + "\\n");
  process.exit(0);
});
appendFileSync(events, "start:litestream:" + attempt + "\\n");
setInterval(() => {}, 1000);
`,
		);

		const child = spawn(
			process.execPath,
			["run", join(target, "deploy/start.ts")],
			{
				cwd: target,
				env: {
					...process.env,
					EVENTS_FILE: fakes.eventsFile,
					COUNTER_FILE: counterFile,
					ZYNCBASE_BIN: fakes.fakeZync,
					ZYNCBASE_CONFIG: join(target, "zyncbase-config.json"),
					ZYNCBASE_PORT: String(port),
					NGINX_BIN: fakes.fakeNginx,
					NGINX_CONFIG: join(target, "deploy/nginx.conf"),
					NGINX_METRICS_AUTH_PATH: join(target, "nginx-metrics-auth.conf"),
					LITESTREAM_BIN: flakyLitestream,
					LITESTREAM_CONFIG: join(target, "deploy/litestream.yml"),
					LITESTREAM_REPLICA_URL: "s3://test-bucket/zyncbase",
					HEALTH_POLL_MS: "40",
					RESTART_INITIAL_MS: "40",
					RESTART_MAX_MS: "160",
				},
				stdio: "pipe",
			},
		);

		const exitPromise = new Promise<number | null>((resolveExit) => {
			child.once("exit", (code) => resolveExit(code));
		});
		await waitForFileLines(fakes.eventsFile, [
			"start:nginx",
			"start:litestream:1",
			"start:litestream:2",
		]);
		const beforeStop = readFileSync(fakes.eventsFile, "utf8")
			.split("\n")
			.filter(Boolean);
		expect(beforeStop).not.toContain("stop:nginx");
		expect(beforeStop).not.toContain("stop:zyncbase");

		child.kill("SIGTERM");
		expect(await exitPromise).toBe(0);
		const events = readFileSync(fakes.eventsFile, "utf8")
			.split("\n")
			.filter(Boolean);
		expect(events).toContain("stop:litestream:2");
	});

	test("fails fast and tears down siblings when critical nginx crashes", async () => {
		const target = nextAppDir("supervisor-nginx-crash");
		deployInit({ target: "fly", dir: target, cwd: tempRoot });
		const port = await freePort();
		const fakes = setupFakeProcesses(target);
		const crashFile = join(target, "crash-nginx");
		const crashingNginx = join(target, "crashing-nginx");
		writeExecutable(
			crashingNginx,
			`#!/usr/bin/env bun
import { appendFileSync, existsSync } from "node:fs";
const events = process.env.EVENTS_FILE!;
const crashFile = process.env.CRASH_NGINX_FILE!;
process.on("SIGTERM", () => {
  appendFileSync(events, "stop:nginx\\n");
  process.exit(0);
});
appendFileSync(events, "start:nginx\\n");
const timer = setInterval(() => {
  if (existsSync(crashFile)) {
    clearInterval(timer);
    process.exit(2);
  }
}, 20);
setInterval(() => {}, 1000);
`,
		);

		const child = spawn(
			process.execPath,
			["run", join(target, "deploy/start.ts")],
			{
				cwd: target,
				env: {
					...process.env,
					EVENTS_FILE: fakes.eventsFile,
					ZYNCBASE_BIN: fakes.fakeZync,
					ZYNCBASE_CONFIG: join(target, "zyncbase-config.json"),
					ZYNCBASE_PORT: String(port),
					ZYNCBASE_URL: `ws://127.0.0.1:${port}/ws`,
					ZYNCBASE_WORKER: fakes.fakeWorker,
					NGINX_BIN: crashingNginx,
					CRASH_NGINX_FILE: crashFile,
					NGINX_CONFIG: join(target, "deploy/nginx.conf"),
					NGINX_METRICS_AUTH_PATH: join(target, "nginx-metrics-auth.conf"),
					HEALTH_POLL_MS: "40",
				},
				stdio: "pipe",
			},
		);

		const exitPromise = new Promise<number | null>((resolveExit) => {
			child.once("exit", (code) => resolveExit(code));
		});
		await waitForFileLines(fakes.eventsFile, [
			"start:nginx",
			`start:worker:ws://127.0.0.1:${port}/ws`,
		]);
		writeFileSync(crashFile, "1\n", "utf8");
		expect(await exitPromise).toBe(2);

		const events = readFileSync(fakes.eventsFile, "utf8")
			.split("\n")
			.filter(Boolean);
		expect(events).toContain("stop:worker");
		expect(events).toContain("stop:zyncbase");
	});

	test("does not start children if SIGTERM arrives during pending /health fetch", async () => {
		const target = nextAppDir("supervisor-sigterm-race");
		deployInit({
			target: "fly",
			dir: target,
			cwd: tempRoot,
			litestream: true,
		});
		const port = await freePort();
		const fakes = setupFakeProcesses(target);
		const slowHealthZync = join(target, "slow-health-zyncbase");
		writeExecutable(
			slowHealthZync,
			`#!/usr/bin/env bun
import { appendFileSync } from "node:fs";
const port = Number(process.env.ZYNCBASE_PORT);
const events = process.env.EVENTS_FILE!;
let server: ReturnType<typeof Bun.serve> | undefined;
let sigtermReceived = false;
let healthResponded = false;
process.on("SIGTERM", async () => {
  sigtermReceived = true;
  appendFileSync(events, "stop:zyncbase\\n");
  while (!healthResponded) {
    await new Promise((r) => setTimeout(r, 10));
  }
  // Keep alive briefly so start.ts receives the 200 OK before zyncbase exits;
  // without the shuttingDown guards it would spawn litestream/worker/nginx here.
  await new Promise((r) => setTimeout(r, 100));
  server?.stop(true);
  process.exit(0);
});
server = Bun.serve({
  hostname: "127.0.0.1",
  port,
  async fetch(req) {
    if (new URL(req.url).pathname === "/health") {
      appendFileSync(events, "health-request\\n");
      while (!sigtermReceived) {
        await new Promise((r) => setTimeout(r, 10));
      }
      appendFileSync(events, "health-responding\\n");
      healthResponded = true;
      return new Response("ok", { status: 200 });
    }
    return new Response("nope", { status: 404 });
  },
});
appendFileSync(events, "start:zyncbase\\n");
setInterval(() => {}, 1000);
`,
		);

		const child = spawn(
			process.execPath,
			["run", join(target, "deploy/start.ts")],
			{
				cwd: target,
				env: {
					...process.env,
					EVENTS_FILE: fakes.eventsFile,
					ZYNCBASE_BIN: slowHealthZync,
					ZYNCBASE_CONFIG: join(target, "zyncbase-config.json"),
					ZYNCBASE_PORT: String(port),
					ZYNCBASE_WORKER: fakes.fakeWorker,
					NGINX_BIN: fakes.fakeNginx,
					NGINX_CONFIG: join(target, "deploy/nginx.conf"),
					NGINX_METRICS_AUTH_PATH: join(target, "nginx-metrics-auth.conf"),
					LITESTREAM_BIN: fakes.fakeLitestream,
					LITESTREAM_CONFIG: join(target, "deploy/litestream.yml"),
					LITESTREAM_REPLICA_URL: "s3://test-bucket/zyncbase",
					HEALTH_POLL_MS: "20",
				},
				stdio: "pipe",
			},
		);

		const exitPromise = new Promise<number | null>((resolveExit) => {
			child.once("exit", (code) => resolveExit(code));
		});

		await waitForFileLines(fakes.eventsFile, "health-request");
		child.kill("SIGTERM");
		expect(await exitPromise).toBe(0);

		const events = readFileSync(fakes.eventsFile, "utf8")
			.split("\n")
			.filter(Boolean);
		expect(events).toContain("health-request");
		expect(events).toContain("stop:zyncbase");
		expect(events).toContain("health-responding");
		expect(events).not.toContain("start:litestream");
		expect(events.some((e) => e.startsWith("start:worker"))).toBe(false);
		expect(events).not.toContain("start:nginx");
	});

	test("generates a per-boot ZYNCBASE_STATS_TOKEN, writes 0600 nginx auth snippet, and cleans it up", async () => {
		const target = nextAppDir("supervisor-metrics-generated");
		deployInit({ target: "fly", dir: target, cwd: tempRoot });
		const port = await freePort();
		const fakes = setupFakeProcesses(target);
		const authPath = join(target, "nginx-metrics-auth.conf");
		const tokenFile = join(target, "zyncbase-token.txt");
		const snippetAtNginxStart = join(target, "nginx-seen-auth.conf");
		const recordingZync = join(target, "recording-zyncbase");
		const recordingNginx = join(target, "recording-nginx");
		writeExecutable(
			recordingZync,
			`#!/usr/bin/env bun
import { appendFileSync, writeFileSync } from "node:fs";
const port = Number(process.env.ZYNCBASE_PORT);
writeFileSync(process.env.TOKEN_FILE!, process.env.ZYNCBASE_STATS_TOKEN ?? "");
let server: ReturnType<typeof Bun.serve> | undefined;
process.on("SIGTERM", () => {
  appendFileSync(process.env.EVENTS_FILE!, "stop:zyncbase\\n");
  server?.stop(true);
  process.exit(0);
});
server = Bun.serve({
  hostname: "127.0.0.1",
  port,
  fetch: () => new Response("ok", { status: 200 }),
});
appendFileSync(process.env.EVENTS_FILE!, "start:zyncbase\\n");
setInterval(() => {}, 1000);
`,
		);
		writeExecutable(
			recordingNginx,
			`#!/usr/bin/env bun
import { appendFileSync, copyFileSync, statSync } from "node:fs";
const authPath = process.env.NGINX_METRICS_AUTH_PATH!;
const mode = (statSync(authPath).mode & 0o777).toString(8);
copyFileSync(authPath, process.env.SEEN_AUTH_FILE!);
appendFileSync(process.env.EVENTS_FILE!, "start:nginx:" + mode + "\\n");
process.on("SIGTERM", () => {
  appendFileSync(process.env.EVENTS_FILE!, "stop:nginx\\n");
  process.exit(0);
});
setInterval(() => {}, 1000);
`,
		);

		const child = spawn(
			process.execPath,
			["run", join(target, "deploy/start.ts")],
			{
				cwd: target,
				env: {
					...process.env,
					EVENTS_FILE: fakes.eventsFile,
					TOKEN_FILE: tokenFile,
					SEEN_AUTH_FILE: snippetAtNginxStart,
					ZYNCBASE_BIN: recordingZync,
					ZYNCBASE_CONFIG: join(target, "zyncbase-config.json"),
					ZYNCBASE_PORT: String(port),
					ZYNCBASE_STATS_TOKEN: "",
					ZYNCBASE_WORKER: "",
					LITESTREAM_REPLICA_URL: "",
					NGINX_BIN: recordingNginx,
					NGINX_CONFIG: join(target, "deploy/nginx.conf"),
					NGINX_METRICS_AUTH_PATH: authPath,
					HEALTH_POLL_MS: "20",
				},
				stdio: "pipe",
			},
		);

		const exitPromise = new Promise<number | null>((resolveExit) => {
			child.once("exit", (code) => resolveExit(code));
		});

		await waitForFileLines(fakes.eventsFile, "start:nginx:600");
		const token = readFileSync(tokenFile, "utf8");
		expect(token).toMatch(/^[0-9a-f]{64}$/);
		expect(readFileSync(snippetAtNginxStart, "utf8")).toBe(
			`proxy_set_header Authorization "Bearer ${token}";\n`,
		);

		child.kill("SIGTERM");
		expect(await exitPromise).toBe(0);
		expect(existsSync(authPath)).toBe(false);
	});

	test("forwards an explicit valid ZYNCBASE_STATS_TOKEN to zyncbase and nginx snippet", async () => {
		const target = nextAppDir("supervisor-metrics-explicit");
		deployInit({ target: "fly", dir: target, cwd: tempRoot });
		const port = await freePort();
		const fakes = setupFakeProcesses(target);
		const authPath = join(target, "nginx-metrics-auth.conf");
		const tokenFile = join(target, "zyncbase-token.txt");
		const explicitToken = "custom_stats.token-123+abc=";
		const recordingZync = join(target, "recording-zyncbase");
		writeExecutable(
			recordingZync,
			`#!/usr/bin/env bun
import { appendFileSync, writeFileSync } from "node:fs";
const port = Number(process.env.ZYNCBASE_PORT);
writeFileSync(process.env.TOKEN_FILE!, process.env.ZYNCBASE_STATS_TOKEN ?? "");
let server: ReturnType<typeof Bun.serve> | undefined;
process.on("SIGTERM", () => {
  appendFileSync(process.env.EVENTS_FILE!, "stop:zyncbase\\n");
  server?.stop(true);
  process.exit(0);
});
server = Bun.serve({
  hostname: "127.0.0.1",
  port,
  fetch: () => new Response("ok", { status: 200 }),
});
appendFileSync(process.env.EVENTS_FILE!, "start:zyncbase\\n");
setInterval(() => {}, 1000);
`,
		);

		const child = spawn(
			process.execPath,
			["run", join(target, "deploy/start.ts")],
			{
				cwd: target,
				env: {
					...process.env,
					EVENTS_FILE: fakes.eventsFile,
					TOKEN_FILE: tokenFile,
					ZYNCBASE_BIN: recordingZync,
					ZYNCBASE_CONFIG: join(target, "zyncbase-config.json"),
					ZYNCBASE_PORT: String(port),
					ZYNCBASE_STATS_TOKEN: explicitToken,
					ZYNCBASE_WORKER: "",
					LITESTREAM_REPLICA_URL: "",
					NGINX_BIN: fakes.fakeNginx,
					NGINX_CONFIG: join(target, "deploy/nginx.conf"),
					NGINX_METRICS_AUTH_PATH: authPath,
					HEALTH_POLL_MS: "20",
				},
				stdio: "pipe",
			},
		);

		const exitPromise = new Promise<number | null>((resolveExit) => {
			child.once("exit", (code) => resolveExit(code));
		});

		await waitForFileLines(fakes.eventsFile, "start:nginx");
		expect(readFileSync(tokenFile, "utf8")).toBe(explicitToken);
		expect(readFileSync(authPath, "utf8")).toBe(
			`proxy_set_header Authorization "Bearer ${explicitToken}";\n`,
		);

		child.kill("SIGTERM");
		expect(await exitPromise).toBe(0);
		expect(existsSync(authPath)).toBe(false);
	});

	test("rejects ZYNCBASE_STATS_TOKEN with characters unsafe for nginx header config", async () => {
		const target = nextAppDir("supervisor-metrics-invalid");
		deployInit({ target: "fly", dir: target, cwd: tempRoot });
		const port = await freePort();
		const fakes = setupFakeProcesses(target);
		const authPath = join(target, "nginx-metrics-auth.conf");

		const child = spawn(
			process.execPath,
			["run", join(target, "deploy/start.ts")],
			{
				cwd: target,
				env: {
					...process.env,
					EVENTS_FILE: fakes.eventsFile,
					ZYNCBASE_BIN: fakes.fakeZync,
					ZYNCBASE_CONFIG: join(target, "zyncbase-config.json"),
					ZYNCBASE_PORT: String(port),
					ZYNCBASE_STATS_TOKEN: 'bad"; return 200; #',
					ZYNCBASE_WORKER: "",
					LITESTREAM_REPLICA_URL: "",
					NGINX_BIN: fakes.fakeNginx,
					NGINX_CONFIG: join(target, "deploy/nginx.conf"),
					NGINX_METRICS_AUTH_PATH: authPath,
					HEALTH_POLL_MS: "20",
				},
				stdio: "pipe",
			},
		);

		const exitCode = await new Promise<number | null>((resolveExit) => {
			child.once("exit", (code) => resolveExit(code));
		});
		expect(exitCode).toBe(1);
		expect(existsSync(authPath)).toBe(false);
		expect(existsSync(fakes.eventsFile)).toBe(false);
	});
});
