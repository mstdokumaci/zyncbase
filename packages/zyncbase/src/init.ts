// biome-ignore-all lint/suspicious/noTemplateCurlyInString: config and docs placeholders are literal `${NAME}` strings.
import {
	existsSync,
	mkdirSync,
	readdirSync,
	readFileSync,
	statSync,
	writeFileSync,
} from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

export const INIT_USAGE = [
	"Usage: zyncbase init [dir] [options]",
	"",
	"Scaffold a new ZyncBase project with bare config, schema, authorization,",
	"lockstep packages, .env.example, .gitignore, and AGENTS.md.",
	"",
	"Options:",
	"  --react    Include --react src/zyncbase-bindings.ts in typegen scripts",
	"  --solid    Include --solid src/zyncbase-bindings.ts in typegen scripts",
	"  --force    Replace files in an existing non-empty directory",
	"  -h, --help Show this help text",
].join("\n");

export interface InitOptions {
	dir?: string;
	cwd?: string;
	react?: boolean;
	solid?: boolean;
	force?: boolean;
}

export interface InitResult {
	targetDir: string;
	version: string;
	files: string[];
}

interface ParsedInitArgs {
	dir: string;
	react: boolean;
	solid: boolean;
	force: boolean;
	help: boolean;
}

interface NavManifest {
	sections: Array<{ title: string; items: string[] }>;
}

// biome-ignore lint/complexity/noExcessiveCognitiveComplexity: flat CLI option parsing.
function parseInitArgs(argv: string[]): ParsedInitArgs {
	if (argv.includes("--help") || argv.includes("-h")) {
		return { dir: ".", react: false, solid: false, force: false, help: true };
	}

	let dir: string | undefined;
	let react = false;
	let solid = false;
	let force = false;

	for (const arg of argv) {
		if (arg === "--react") {
			react = true;
		} else if (arg === "--solid") {
			solid = true;
		} else if (arg === "--force") {
			force = true;
		} else if (arg.startsWith("-")) {
			throw new Error(`unknown option ${arg}\n\n${INIT_USAGE}`);
		} else if (dir !== undefined) {
			throw new Error(`unexpected argument ${arg}\n\n${INIT_USAGE}`);
		} else {
			dir = arg;
		}
	}

	if (react && solid) {
		throw new Error(
			`--react and --solid are mutually exclusive\n\n${INIT_USAGE}`,
		);
	}

	return { dir: dir ?? ".", react, solid, force, help: false };
}

function readPackageVersion(): string {
	const raw = readFileSync(new URL("../package.json", import.meta.url), "utf8");
	const parsed = JSON.parse(raw) as { version?: unknown };
	if (typeof parsed.version !== "string" || !parsed.version) {
		throw new Error("could not read zyncbase package version");
	}
	return parsed.version;
}

function readNavManifest(): NavManifest {
	const bundledPath = fileURLToPath(
		new URL("../docs/nav.json", import.meta.url),
	);
	const fallbackPath = fileURLToPath(
		new URL("../../../docs/nav.json", import.meta.url),
	);
	const navPath = existsSync(bundledPath) ? bundledPath : fallbackPath;
	if (!existsSync(navPath)) {
		throw new Error(`missing docs manifest at ${bundledPath}`);
	}
	return JSON.parse(readFileSync(navPath, "utf8")) as NavManifest;
}

function sanitizePackageName(dirName: string): string {
	const cleaned = dirName
		.toLowerCase()
		.replace(/[^a-z0-9._-]+/g, "-")
		.replace(/^[._-]+|[._-]+$/g, "");
	return cleaned || "my-zyncbase-app";
}

function formatJson(value: unknown): string {
	return `${JSON.stringify(value, null, 2)}\n`;
}

function buildTsConfig(react: boolean, solid: boolean): string {
	return formatJson({
		compilerOptions: {
			target: "ESNext",
			module: "Preserve",
			moduleDetection: "force",
			moduleResolution: "bundler",
			lib: ["ESNext", "DOM", "DOM.Iterable"],
			types: ["bun", "node"],
			...(react
				? { jsx: "react-jsx" }
				: solid
					? { jsx: "preserve", jsxImportSource: "@solidjs/web" }
					: {}),
			noEmit: true,
			strict: true,
			skipLibCheck: true,
		},
		include: ["src/**/*", "test/**/*"],
	});
}

function buildPackageJson(
	appName: string,
	version: string,
	react: boolean,
	solid: boolean,
): string {
	const reactFlag = react
		? " --react src/zyncbase-bindings.ts"
		: solid
			? " --solid src/zyncbase-bindings.ts"
			: "";
	return formatJson({
		name: appName,
		private: true,
		type: "module",
		scripts: {
			dev: "zyncbase dev --config zyncbase-config.json --watch",
			types: `zyncbase-generate --schema schema.json --out src/zyncbase-schema.ts${reactFlag}`,
			"types:check": `zyncbase-generate --schema schema.json --out src/zyncbase-schema.ts${reactFlag} --check`,
			typecheck: "tsc --noEmit",
			test: "bun test",
			"migrate:check": "zyncbase migrate check --config zyncbase-config.json",
		},
		dependencies: {
			"@zyncbase/client": version,
			"@zyncbase/backend": version,
		},
		devDependencies: {
			zyncbase: version,
			"@zyncbase/testing": version,
			"@types/bun": "^1.3.11",
			"@types/node": "^22.0.0",
			typescript: "^7.1.2",
		},
	});
}

function buildEnvExample(): string {
	return [
		"# Optional for local development:",
		"# `zyncbase dev` automatically generates random values for any unset",
		"# `${ZYNCBASE_*}` secret placeholders in `zyncbase-config.json` and passes",
		"# them (along with `ZYNCBASE_URL`) to every `--run` child process.",
		"#",
		"# Copy this file to `.env` only when you want stable secrets across restarts",
		"# (Bun loads `.env` automatically; Node 22+ requires `--env-file=.env`).",
		"# In production, the ZyncBase binary never reads `.env` files — inject",
		"# environment variables through your host, container, or secret manager.",
		"",
		"# ZYNCBASE_JWT_SECRET=",
		"# ZYNCBASE_SERVICE_SECRET=",
		"",
	].join("\n");
}

function buildAgentsMd(
	nav: NavManifest,
	react: boolean,
	solid: boolean,
): string {
	const docSections = nav.sections.flatMap((section) => [
		`### ${section.title}`,
		...section.items.map((item) => `- \`node_modules/zyncbase/docs/${item}\``),
		"",
	]);
	const providerLine = solid
		? "- **Solid provider:** `<ZyncBaseProvider client={client}>` from `@zyncbase/client/solid` shares the client instance and does not call `client.connect()`; connect explicitly in app bootstrap. Install `solid-js` and `@solidjs/web` (optional peers) before adding `.tsx` files."
		: react
			? "- **React provider:** `<ZyncBaseProvider client={client}>` from `@zyncbase/client/react` shares the client instance and does not call `client.connect()`; connect explicitly in app bootstrap."
			: "- **Framework provider:** `<ZyncBaseProvider client={client}>` shares the client instance and does not call `client.connect()`; connect explicitly in app bootstrap.";

	return [
		"# ZyncBase Project Guide for AI Agents",
		"",
		"## Documentation (Version-Locked Primary Source)",
		"",
		"Read local Markdown documentation in `node_modules/zyncbase/docs/` first so APIs, flags, and config grammar match the installed `zyncbase` package version (`node_modules/zyncbase/docs/index.md` and `node_modules/zyncbase/docs/nav.json`):",
		"",
		...docSections,
		"## Project Files & Scripts",
		"",
		"- `zyncbase-config.json` — server, auth, security, storage, and paths to `schema.json` / `authorization.json`.",
		"- `schema.json` — collections, fields, constraints, relations, presence, and actions.",
		"- `authorization.json` — fail-closed namespace, store, and action rules.",
		"- `tsconfig.json` — strict TypeScript configuration for `src/` and `test/`.",
		"- `.env.example` — optional local `.env` reference for `ZYNCBASE_*` secrets.",
		"- `bun run dev` — start `zyncbase dev --config zyncbase-config.json --watch` (pass `--run` flags as you add workers/frontend).",
		"- `bun run types` / `bun run types:check` — regenerate or drift-check TypeScript schema types (run `bun run types` first so `src/zyncbase-schema.ts` exists before running `bun run typecheck`).",
		"- `bun run typecheck` / `bun test` — verify TypeScript compilation (requires at least one `.ts` input under `src/` or `test/`, such as generated types from `bun run types`) and run tests.",
		"- `bun run migrate:check` — validate migration chain and SQL allowlist.",
		"",
		"## ZyncBase Invariants & Sharp Edges",
		"",
		"- **Lockstep package versions:** Keep `zyncbase`, `@zyncbase/client`, `@zyncbase/backend`, and `@zyncbase/testing` pinned to the exact same version (upgrade together with `--exact`). Keep `zyncbase` and `@zyncbase/testing` in `devDependencies`.",
		"- **Strict JSON & relative paths:** `zyncbase-config.json`, `schema.json`, and `authorization.json` reject unknown properties. Relative paths in `zyncbase-config.json` resolve against the config file's directory, not the shell `cwd`.",
		"- **Fail-closed auth & authz:** Anonymous access is disabled by default. When `authorization.json` is configured, unlisted namespaces, collections, and actions are denied by default.",
		"- **Secrets & `.env`:** Keep `${ZYNCBASE_*}` placeholders (such as `${ZYNCBASE_JWT_SECRET}` and `${ZYNCBASE_SERVICE_SECRET}`) in `zyncbase-config.json`. `zyncbase dev` generates unset values automatically; the native server never reads `.env` files, so production must inject variables via the host environment.",
		"- **App server lifecycle (`zyncbase/dev`):** Start or attach to ZyncBase from your app server with `startZyncBase({ config })` from `zyncbase/dev`; it attaches automatically when `ZYNCBASE_URL` is set by `zyncbase dev --run` and handles graceful shutdown via `runtime.onStop(...)` and `runtime.stopOnSignals()`.",
		"- **Auth & `/session` plumbing (`@zyncbase/backend`):** Use `mintToken` / `serviceAuth` for user and worker tokens, and `isAllowedOrigin`, `databaseUrlFor`, and `appUrl` from `@zyncbase/backend` to validate origins and derive browser-facing `ws(s)://` URLs instead of hand-rolling origin/URL logic.",
		"- **Typegen workflow:** Run `bun run types` after every `schema.json` edit, commit the generated file, and gate CI with `bun run types:check`. Use `createAppClient`, `AppRowOf<C>`, `enums`, and `limits`.",
		providerLine,
		"- **Action worker safety:** Each store call inside an action commits independently. Restrict writes with `$session.isService`, batch multi-step mutations with `if` precondition guards, and wrap retries in `retryOnConflict`.",
		"- **Migrations vs. dev reset:** Production schema changes require `zyncbase migrate new <name>` and `bun run migrate:check`. For throwaway local development, run `zyncbase dev --reset` or `--ephemeral`.",
		"- **Production deployment:** Run `bunx zyncbase deploy init --fly` to scaffold a single-container `Dockerfile` (`nginx-light` + ZyncBase + optional Bun worker + optional `--litestream`) and `fly.toml`, then follow `node_modules/zyncbase/docs/operations/deploy-fly.md`.",
		"- **Integration testing:** Test against a real ephemeral server using `createTestRuntime` from `@zyncbase/testing`.",
		"",
	].join("\n");
}

function validateTargetDir(
	targetDir: string,
	dirArg: string,
	force: boolean,
): void {
	if (!existsSync(targetDir)) return;
	if (!statSync(targetDir).isDirectory()) {
		throw new Error(`${dirArg}: path exists and is not a directory`);
	}
	if (readdirSync(targetDir).length > 0 && !force) {
		throw new Error(
			`${dirArg}: directory already exists and is not empty; choose a new directory or pass --force`,
		);
	}
}

/** Scaffolds a new ZyncBase project directory with bare config and AGENTS.md. */
export function initProject(options: InitOptions = {}): InitResult {
	const dirArg = options.dir ?? ".";
	const cwd = options.cwd ?? process.cwd();
	const react = options.react === true;
	const solid = options.solid === true;
	if (react && solid) {
		throw new Error("--react and --solid are mutually exclusive");
	}
	const force = options.force === true;
	const targetDir = path.resolve(cwd, dirArg);

	validateTargetDir(targetDir, dirArg, force);

	const version = readPackageVersion();
	const nav = readNavManifest();
	const appName = sanitizePackageName(path.basename(targetDir));

	mkdirSync(targetDir, { recursive: true });

	const outputs: Array<[string, string]> = [
		[
			"zyncbase-config.json",
			formatJson({
				dataDir: "./data",
				schema: "./schema.json",
				authorization: "./authorization.json",
				authentication: {
					jwt: { secret: "${ZYNCBASE_JWT_SECRET}" },
					service: { secret: "${ZYNCBASE_SERVICE_SECRET}" },
				},
			}),
		],
		[
			"schema.json",
			formatJson({
				version: "0.1.0",
				store: {},
			}),
		],
		[
			"authorization.json",
			formatJson({
				namespaces: [],
				store: [],
				actions: [],
			}),
		],
		["package.json", buildPackageJson(appName, version, react, solid)],
		["tsconfig.json", buildTsConfig(react, solid)],
		[
			".gitignore",
			["data/", "node_modules/", ".env", ".env.*", "!.env.example", ""].join(
				"\n",
			),
		],
		[".env.example", buildEnvExample()],
		["AGENTS.md", buildAgentsMd(nav, react, solid)],
	];

	for (const [relPath, content] of outputs) {
		writeFileSync(path.join(targetDir, relPath), content, "utf8");
	}

	return {
		targetDir,
		version,
		files: outputs.map(([relPath]) => relPath),
	};
}

function shellQuote(arg: string): string {
	if (/^[A-Za-z0-9_./:@%+=,-]+$/.test(arg)) return arg;
	return `'${arg.replace(/'/g, "'\\''")}'`;
}

/** CLI entry for `zyncbase init`. */
export async function runInitCli(
	args: string[],
	cwd: string = process.cwd(),
): Promise<void> {
	const parsed = parseInitArgs(args);
	if (parsed.help) {
		console.log(INIT_USAGE);
		return;
	}

	const result = initProject({
		dir: parsed.dir,
		cwd,
		react: parsed.react,
		solid: parsed.solid,
		force: parsed.force,
	});

	console.log(`Initialized ZyncBase project in ${result.targetDir}:`);
	for (const file of result.files) {
		console.log(`  ${file}`);
	}
	console.log("");
	console.log("Next steps:");
	if (parsed.dir !== ".") {
		console.log(`  cd ${shellQuote(parsed.dir)}`);
	}
	console.log("  bun install");
	console.log("  bun run types");
	console.log("  bun run dev");
}
