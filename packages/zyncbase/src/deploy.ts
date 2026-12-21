import {
	existsSync,
	mkdirSync,
	readFileSync,
	statSync,
	writeFileSync,
} from "node:fs";
import path from "node:path";
import { readTemplate, renderTemplate } from "./template";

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
			"invalid --worker: path must not contain line breaks or NUL bytes",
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
	const workerEnv = worker
		? `ENV ZYNCBASE_WORKER=${formatDockerEnvValue(worker)}`
		: "# ENV ZYNCBASE_WORKER=src/worker.ts";

	const outputs: Array<[string, string]> = [
		[
			"Dockerfile",
			renderTemplate(
				"deploy/Dockerfile.tmpl",
				{ VERSION: version, WORKER_ENV: workerEnv },
				{ LITESTREAM: litestream },
			),
		],
		[".dockerignore", readTemplate("deploy/dockerignore")],
		["deploy/nginx.conf", readTemplate("deploy/nginx.conf")],
		["deploy/start.ts", readTemplate("deploy/start.ts")],
	];

	if (options.target === "fly") {
		outputs.push([
			"fly.toml",
			renderTemplate("deploy/fly.toml.tmpl", {
				APP_NAME: appName,
				REGION: region,
			}),
		]);
	}

	if (litestream) {
		outputs.push([
			"deploy/litestream.yml",
			readTemplate("deploy/litestream.yml"),
		]);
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
	console.log(
		// biome-ignore lint/suspicious/noTemplateCurlyInString: config placeholder is a literal `${NAME}` string.
		'  - Set "security.statsToken": "${ZYNCBASE_STATS_TOKEN}" to enable Fly.io Prometheus metrics on internal port 8081 (a per-boot token is generated automatically if unset).',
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
