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
import { shellQuote } from "./shell";
import { readTemplate, renderTemplate } from "./template";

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

function buildAgentsMd(
	nav: NavManifest,
	react: boolean,
	solid: boolean,
): string {
	const docSections = nav.sections
		.flatMap((section) => [
			`### ${section.title}`,
			...section.items.map(
				(item) => `- \`node_modules/zyncbase/docs/${item}\``,
			),
			"",
		])
		.join("\n");
	const providerLine = solid
		? "- **Solid provider:** `<ZyncBaseProvider client={client}>` from `@zyncbase/client/solid` shares the client instance and does not call `client.connect()`; connect explicitly in app bootstrap. Install `solid-js` and `@solidjs/web` (optional peers) before adding `.tsx` files."
		: react
			? "- **React provider:** `<ZyncBaseProvider client={client}>` from `@zyncbase/client/react` shares the client instance and does not call `client.connect()`; connect explicitly in app bootstrap."
			: "- **Framework provider:** `<ZyncBaseProvider client={client}>` shares the client instance and does not call `client.connect()`; connect explicitly in app bootstrap.";

	return renderTemplate("init/AGENTS.md.tmpl", {
		DOC_SECTIONS: docSections,
		PROVIDER_LINE: providerLine,
	});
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
		[".gitignore", readTemplate("init/gitignore")],
		[".env.example", readTemplate("init/env.example")],
		["AGENTS.md", buildAgentsMd(nav, react, solid)],
		["test/smoke.test.ts", readTemplate("init/smoke.test.ts.tmpl")],
	];

	for (const [relPath, content] of outputs) {
		const dest = path.join(targetDir, relPath);
		mkdirSync(path.dirname(dest), { recursive: true });
		writeFileSync(dest, content, "utf8");
	}

	return {
		targetDir,
		version,
		files: outputs.map(([relPath]) => relPath),
	};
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
