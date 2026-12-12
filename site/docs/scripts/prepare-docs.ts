import {
	cpSync,
	existsSync,
	mkdirSync,
	readFileSync,
	rmSync,
	writeFileSync,
} from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { parse as parseYaml } from "yaml";

const DOCS_ORIGIN = "https://docs.zyncbase.dev";
const FRONTMATTER_RE = /^---\r?\n([\s\S]*?)\r?\n---(?:\r?\n|$)/;
const scriptPath = fileURLToPath(import.meta.url);
const scriptDir = path.dirname(scriptPath);

interface NavSection {
	title: string;
	items: string[];
}

interface NavManifest {
	sections: NavSection[];
}

function parseFrontmatter(
	source: string,
	relPath: string,
): {
	title: string;
	description: string;
} {
	const match = source.match(FRONTMATTER_RE);
	if (!match) {
		throw new Error(`${relPath}: missing YAML frontmatter`);
	}
	const parsed = parseYaml(match[1]);
	if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) {
		throw new Error(`${relPath}: invalid YAML frontmatter`);
	}
	const record = parsed as Record<string, unknown>;
	if (typeof record.title !== "string" || !record.title.trim()) {
		throw new Error(`${relPath}: frontmatter title must be a non-empty string`);
	}
	if (typeof record.description !== "string" || !record.description.trim()) {
		throw new Error(
			`${relPath}: frontmatter description must be a non-empty string`,
		);
	}
	return {
		title: record.title.trim(),
		description: record.description.trim(),
	};
}

function copyChecked(src: string, dest: string): void {
	if (!existsSync(src)) {
		throw new Error(`Missing required source file: ${src}`);
	}
	mkdirSync(path.dirname(dest), { recursive: true });
	cpSync(src, dest);
}

/**
 * Syncs canonical docs/, brand assets, and static config into gitignored
 * Starlight build inputs and generates public/llms.txt + raw .md mirrors.
 */
export function syncDocs(): void {
	const siteDir = path.resolve(scriptDir, "..");
	const repoRoot = path.resolve(siteDir, "../..");
	const docsDir = path.join(repoRoot, "docs");
	const brandDir = path.join(repoRoot, "assets/brand");
	const staticDir = path.join(siteDir, "static");

	const contentDocsDir = path.join(siteDir, "src/content/docs");
	const assetsDir = path.join(siteDir, "src/assets");
	const publicDir = path.join(siteDir, "public");

	for (const generatedDir of [contentDocsDir, assetsDir, publicDir]) {
		rmSync(generatedDir, { recursive: true, force: true });
		mkdirSync(generatedDir, { recursive: true });
	}

	const navPath = path.join(docsDir, "nav.json");
	const nav = JSON.parse(readFileSync(navPath, "utf8")) as NavManifest;

	const llmsLines: string[] = [
		"# ZyncBase",
		"",
		"> One ~7 MB Zig binary, one SQLite WAL file, and every realtime primitive your app needs — Store, Presence, Actions, and Yjs over one WebSocket.",
		"",
	];

	for (const section of nav.sections) {
		llmsLines.push(`## ${section.title}`, "");
		for (const relPath of section.items) {
			const srcPath = path.join(docsDir, relPath);
			const source = readFileSync(srcPath, "utf8");
			const meta = parseFrontmatter(source, relPath);

			const contentDest = path.join(contentDocsDir, relPath);
			const publicDest = path.join(publicDir, relPath);
			mkdirSync(path.dirname(contentDest), { recursive: true });
			mkdirSync(path.dirname(publicDest), { recursive: true });
			writeFileSync(contentDest, source, "utf8");
			writeFileSync(publicDest, source, "utf8");

			llmsLines.push(
				`- [${meta.title}](${DOCS_ORIGIN}/${relPath}): ${meta.description}`,
			);
		}
		llmsLines.push("");
	}

	writeFileSync(
		path.join(publicDir, "llms.txt"),
		`${llmsLines.join("\n").trimEnd()}\n`,
		"utf8",
	);

	for (const file of [
		"favicon.svg",
		"favicon.ico",
		"favicon-32.png",
		"social-preview.png",
		"architecture-on-dark.svg",
		"architecture-on-light.svg",
	]) {
		copyChecked(path.join(brandDir, file), path.join(publicDir, file));
	}

	for (const file of ["lockup-on-dark.svg", "lockup-on-light.svg"]) {
		copyChecked(path.join(brandDir, file), path.join(assetsDir, file));
	}

	for (const file of ["_headers", "_redirects"]) {
		copyChecked(path.join(staticDir, file), path.join(publicDir, file));
	}
}

const invokedPath = process.argv[1] ? path.resolve(process.argv[1]) : "";
if (invokedPath === scriptPath) {
	syncDocs();
}
