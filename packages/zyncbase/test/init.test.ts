// biome-ignore-all lint/suspicious/noTemplateCurlyInString: config and docs placeholders are literal `${NAME}` strings.

import {
	afterAll,
	describe,
	expect,
	setDefaultTimeout,
	spyOn,
	test,
} from "bun:test";
import { spawnSync } from "node:child_process";
import {
	existsSync,
	mkdirSync,
	mkdtempSync,
	readFileSync,
	rmSync,
	writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { startZyncBase } from "../src/dev";
import { initProject, runInitCli } from "../src/init";

setDefaultTimeout(30_000);

const pkgRoot = resolve(import.meta.dir, "..");
const repoRoot = resolve(pkgRoot, "../..");
const rootDocsDir = join(repoRoot, "docs");
const generateCli = join(repoRoot, "sdk/typescript/client/cli/bin.ts");
const builtCli = join(pkgRoot, "dist/cli.js");
const realServerBin = join(repoRoot, "zig-out/bin/zyncbase");
const pkgVersion = (
	JSON.parse(readFileSync(join(pkgRoot, "package.json"), "utf8")) as {
		version: string;
	}
).version;

const tempRoot = mkdtempSync(join(tmpdir(), "zyncbase-init-test-"));
afterAll(() => {
	rmSync(tempRoot, { recursive: true, force: true });
});

let seq = 0;
function nextDir(label = "app"): string {
	return join(tempRoot, `${label}-${++seq}`);
}

describe("zyncbase init", () => {
	test("scaffolds a fresh directory with lockstep devDependencies and bare config", () => {
		const target = nextDir("My Zync App");
		const result = initProject({ dir: target, cwd: tempRoot });

		expect(result.targetDir).toBe(target);
		expect(result.version).toBe(pkgVersion);
		expect(result.files).toEqual([
			"zyncbase-config.json",
			"schema.json",
			"authorization.json",
			"package.json",
			"tsconfig.json",
			".gitignore",
			".env.example",
			"AGENTS.md",
			"test/smoke.test.ts",
		]);

		const pkg = JSON.parse(
			readFileSync(join(target, "package.json"), "utf8"),
		) as {
			name: string;
			private: boolean;
			type: string;
			scripts: Record<string, string>;
			dependencies: Record<string, string>;
			devDependencies: Record<string, string>;
		};
		expect(pkg.name).toMatch(/^my-zync-app-\d+$/);
		expect(pkg.private).toBe(true);
		expect(pkg.type).toBe("module");
		expect(pkg.dependencies).toEqual({
			"@zyncbase/client": pkgVersion,
			"@zyncbase/backend": pkgVersion,
		});
		expect(pkg.devDependencies).toEqual({
			zyncbase: pkgVersion,
			"@zyncbase/testing": pkgVersion,
			"@types/bun": "^1.3.11",
			"@types/node": "^22.0.0",
			typescript: "^7.1.2",
		});
		expect(pkg.scripts).toEqual({
			dev: "zyncbase dev --config zyncbase-config.json --watch",
			types:
				"zyncbase-generate --schema schema.json --out src/zyncbase-schema.ts",
			"types:check":
				"zyncbase-generate --schema schema.json --out src/zyncbase-schema.ts --check",
			typecheck: "tsc --noEmit",
			test: "bun test",
			"migrate:check": "zyncbase migrate check --config zyncbase-config.json",
		});

		const tsconfig = JSON.parse(
			readFileSync(join(target, "tsconfig.json"), "utf8"),
		) as { compilerOptions: Record<string, unknown>; include: string[] };
		expect(tsconfig.compilerOptions.strict).toBe(true);
		expect(tsconfig.compilerOptions.types).toEqual(["bun", "node"]);
		expect(tsconfig.compilerOptions.noEmit).toBe(true);
		expect(tsconfig.compilerOptions.jsx).toBeUndefined();
		expect(tsconfig.include).toEqual(["src/**/*", "test/**/*"]);

		const config = JSON.parse(
			readFileSync(join(target, "zyncbase-config.json"), "utf8"),
		) as Record<string, unknown>;
		expect(config).toEqual({
			dataDir: "./data",
			schema: "./schema.json",
			authorization: "./authorization.json",
			authentication: {
				jwt: { secret: "${ZYNCBASE_JWT_SECRET}" },
				service: { secret: "${ZYNCBASE_SERVICE_SECRET}" },
			},
		});

		expect(
			JSON.parse(readFileSync(join(target, "schema.json"), "utf8")),
		).toEqual({ version: "0.1.0", store: {} });
		expect(
			JSON.parse(readFileSync(join(target, "authorization.json"), "utf8")),
		).toEqual({ namespaces: [], store: [], actions: [] });

		const gitignore = readFileSync(join(target, ".gitignore"), "utf8");
		expect(gitignore).toContain("data/\n");
		expect(gitignore).toContain(".env\n");
		expect(gitignore).toContain("!.env.example\n");

		const envExample = readFileSync(join(target, ".env.example"), "utf8");
		expect(envExample).toContain("ZYNCBASE_JWT_SECRET");
		expect(envExample).toContain("ZYNCBASE_SERVICE_SECRET");

		const smokeTest = readFileSync(join(target, "test/smoke.test.ts"), "utf8");
		expect(smokeTest).toContain("createTestRuntime");
	});

	test("accepts an already-created empty directory", () => {
		const target = nextDir("empty-dir");
		mkdirSync(target, { recursive: true });
		const result = initProject({ dir: ".", cwd: target });
		expect(result.files).toHaveLength(9);
		expect(existsSync(join(target, "AGENTS.md"))).toBe(true);
	});

	test("adds --react output flag when --react is passed", async () => {
		const target = nextDir("react-app");
		await runInitCli([target, "--react"], tempRoot);

		const pkg = JSON.parse(
			readFileSync(join(target, "package.json"), "utf8"),
		) as { scripts: Record<string, string> };
		expect(pkg.scripts.types).toBe(
			"zyncbase-generate --schema schema.json --out src/zyncbase-schema.ts --react src/zyncbase-bindings.ts",
		);
		expect(pkg.scripts["types:check"]).toBe(
			"zyncbase-generate --schema schema.json --out src/zyncbase-schema.ts --react src/zyncbase-bindings.ts --check",
		);

		const tsconfig = JSON.parse(
			readFileSync(join(target, "tsconfig.json"), "utf8"),
		) as { compilerOptions: Record<string, unknown> };
		expect(tsconfig.compilerOptions.jsx).toBe("react-jsx");
	});

	test("adds --solid output flag and Solid tsconfig when --solid is passed", async () => {
		const target = nextDir("solid-app");
		await runInitCli([target, "--solid"], tempRoot);

		const pkg = JSON.parse(
			readFileSync(join(target, "package.json"), "utf8"),
		) as { scripts: Record<string, string> };
		expect(pkg.scripts.types).toBe(
			"zyncbase-generate --schema schema.json --out src/zyncbase-schema.ts --solid src/zyncbase-bindings.ts",
		);
		expect(pkg.scripts["types:check"]).toBe(
			"zyncbase-generate --schema schema.json --out src/zyncbase-schema.ts --solid src/zyncbase-bindings.ts --check",
		);

		const tsconfig = JSON.parse(
			readFileSync(join(target, "tsconfig.json"), "utf8"),
		) as { compilerOptions: Record<string, unknown> };
		expect(tsconfig.compilerOptions.jsx).toBe("preserve");
		expect(tsconfig.compilerOptions.jsxImportSource).toBe("@solidjs/web");

		const agents = readFileSync(join(target, "AGENTS.md"), "utf8");
		expect(agents).toContain("Solid provider");
		expect(agents).toContain("@zyncbase/client/solid");
		expect(agents).toContain("solid-js");
		expect(agents).not.toContain("React provider");
	});

	test("rejects --react and --solid together", async () => {
		const target = nextDir("both-app");
		const lines: string[] = [];
		const logSpy = spyOn(console, "log").mockImplementation((...args) => {
			lines.push(args.join(" "));
		});
		try {
			await runInitCli([target, "--react", "--solid", "--help"], tempRoot);
		} finally {
			logSpy.mockRestore();
		}
		expect(lines.join("\n")).toContain("Usage: zyncbase init");
		await expect(
			runInitCli([target, "--react", "--solid"], tempRoot),
		).rejects.toThrow(/mutually exclusive/);
		expect(() =>
			initProject({ dir: target, cwd: tempRoot, react: true, solid: true }),
		).toThrow(/mutually exclusive/);
	});

	test("refuses non-empty directory without --force and overwrites with --force", () => {
		const target = nextDir("existing");
		mkdirSync(target, { recursive: true });
		writeFileSync(join(target, "schema.json"), '{"keep":false}\n');
		writeFileSync(join(target, "README.md"), "existing\n");

		expect(() => initProject({ dir: target, cwd: tempRoot })).toThrow(
			/--force/,
		);
		expect(readFileSync(join(target, "schema.json"), "utf8")).toBe(
			'{"keep":false}\n',
		);

		initProject({ dir: target, cwd: tempRoot, force: true });
		expect(
			JSON.parse(readFileSync(join(target, "schema.json"), "utf8")),
		).toEqual({ version: "0.1.0", store: {} });
		expect(readFileSync(join(target, "README.md"), "utf8")).toBe("existing\n");
	});

	test("fails on file target, unknown flag, or extra positional args", async () => {
		const fileTarget = nextDir("not-a-dir");
		writeFileSync(fileTarget, "hello");
		expect(() => initProject({ dir: fileTarget, cwd: tempRoot })).toThrow(
			/not a directory/,
		);
		await expect(runInitCli(["--bogus"], tempRoot)).rejects.toThrow(
			/unknown option/,
		);
		await expect(runInitCli(["one", "two"], tempRoot)).rejects.toThrow(
			/unexpected argument/,
		);
	});

	test("--help prints usage without writing files", async () => {
		const dir = nextDir("help-check");
		mkdirSync(dir, { recursive: true });
		await runInitCli(["--help"], dir);
		expect(existsSync(join(dir, "package.json"))).toBe(false);
	});

	test("shell-escapes next-step cd argument only when needed", async () => {
		const lines: string[] = [];
		const logSpy = spyOn(console, "log").mockImplementation((...args) => {
			lines.push(args.join(" "));
		});
		try {
			await runInitCli(["plain-app"], tempRoot);
			await runInitCli(["my app's $dir"], tempRoot);
		} finally {
			logSpy.mockRestore();
		}
		expect(lines).toContain("  cd plain-app");
		expect(lines).toContain("  cd 'my app'\\''s $dir'");
	});

	test("AGENTS.md indexes every nav.json doc under node_modules/zyncbase/docs/", () => {
		const target = nextDir("agents");
		initProject({ dir: target, cwd: tempRoot });

		const agents = readFileSync(join(target, "AGENTS.md"), "utf8");
		const nav = JSON.parse(
			readFileSync(join(rootDocsDir, "nav.json"), "utf8"),
		) as { sections: Array<{ items: string[] }> };

		for (const section of nav.sections) {
			for (const item of section.items) {
				expect(agents).toContain(`node_modules/zyncbase/docs/${item}`);
			}
		}
		expect(agents).toContain("startZyncBase");
		expect(agents).toContain("databaseUrlFor");
		expect(agents).toContain("isAllowedOrigin");
		expect(agents).toContain("appUrl");
		expect(agents).toContain("bun run types` first");
	});

	test("generated schema.json works with zyncbase-generate", () => {
		const target = nextDir("codegen");
		initProject({ dir: target, cwd: tempRoot });

		const res = spawnSync(
			process.execPath,
			[
				generateCli,
				"--schema",
				join(target, "schema.json"),
				"--out",
				join(target, "src/zyncbase-schema.ts"),
			],
			{ encoding: "utf8" },
		);
		expect(res.status).toBe(0);
		expect(existsSync(join(target, "src/zyncbase-schema.ts"))).toBe(true);
	});

	test("built CLI runs under Node and ships bundled docs", () => {
		if (!existsSync(builtCli)) {
			throw new Error("Run bun run --filter zyncbase build before testing");
		}
		const target = nextDir("node-cli");
		const res = spawnSync("node", [builtCli, "init", target], {
			cwd: tempRoot,
			encoding: "utf8",
		});
		expect(res.status).toBe(0);
		expect(existsSync(join(target, "AGENTS.md"))).toBe(true);
		expect(existsSync(join(pkgRoot, "docs/index.md"))).toBe(true);
		expect(existsSync(join(pkgRoot, "docs/nav.json"))).toBe(true);
	});

	test("real ZyncBase server boots cleanly with scaffolded files", async () => {
		if (!existsSync(realServerBin)) return;

		const target = nextDir("real-server");
		initProject({ dir: target, cwd: tempRoot });

		const runtime = await startZyncBase({
			config: join(target, "zyncbase-config.json"),
			serverBin: realServerBin,
			test: true,
		});
		try {
			expect(runtime.databaseUrl).toStartWith("ws://");
			expect(runtime.jwtSecret.length).toBeGreaterThan(0);
			expect(runtime.serviceSecret.length).toBeGreaterThan(0);
		} finally {
			await runtime.stop();
		}
	});
});
