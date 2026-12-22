import { execFileSync } from "node:child_process";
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
const FAQ_HEADING = "## Frequently Asked Questions";
const scriptPath = fileURLToPath(import.meta.url);
const scriptDir = path.dirname(scriptPath);

interface NavSection {
	title: string;
	items: string[];
}

interface NavManifest {
	sections: NavSection[];
}

interface FaqEntry {
	question: string;
	answer: string;
}

interface DocSummary {
	relPath: string;
	title: string;
	description: string;
}

interface SiteMeta {
	softwareVersion: string;
	sectionByDoc: Record<string, string>;
	lastModByDoc: Record<string, string>;
	homeFaq: FaqEntry[];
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

function canonicalUrlForDoc(relPath: string): string {
	if (relPath === "index.md") return `${DOCS_ORIGIN}/`;
	return `${DOCS_ORIGIN}/${relPath.slice(0, -".md".length)}/`;
}

function buildHeadersFile(staticHeaders: string, docItems: string[]): string {
	const lines = [staticHeaders.trimEnd(), ""];
	for (const relPath of docItems) {
		lines.push(`/${relPath}`);
		lines.push(`  Link: <${canonicalUrlForDoc(relPath)}>; rel="canonical"`);
		lines.push("");
	}
	return `${lines.join("\n").trimEnd()}\n`;
}

function stripInlineMarkdown(raw: string): string {
	return raw
		.replace(/\[([^\]]+)\]\([^)]+\)/g, "$1")
		.replace(/`([^`]+)`/g, "$1")
		.replace(/\*\*([^*]+)\*\*/g, "$1")
		.replace(/\*([^*]+)\*/g, "$1")
		.replace(/\s+/g, " ")
		.trim();
}

function extractFaqSection(source: string): string | null {
	const startIdx = source.indexOf(FAQ_HEADING);
	if (startIdx === -1) return null;
	const afterHeading = source.slice(startIdx + FAQ_HEADING.length);
	const nextSectionMatch = afterHeading.match(/\r?\n##\s+/);
	if (!nextSectionMatch || nextSectionMatch.index === undefined) {
		return afterHeading;
	}
	return afterHeading.slice(0, nextSectionMatch.index);
}

function extractHomeFaq(indexSource: string): FaqEntry[] {
	const body = extractFaqSection(indexSource);
	if (!body) return [];

	const entries: FaqEntry[] = [];
	const blocks = body.split(/\r?\n###\s+/).slice(1);
	for (const block of blocks) {
		const nlIdx = block.search(/\r?\n/);
		if (nlIdx === -1) continue;
		const question = stripInlineMarkdown(block.slice(0, nlIdx));
		const answer = stripInlineMarkdown(block.slice(nlIdx + 1));
		if (question && answer) {
			entries.push({ question, answer });
		}
	}
	return entries;
}

function collectLastModByDoc(repoRoot: string): Record<string, string> {
	const lastModByDoc: Record<string, string> = {};
	let output = "";
	try {
		output = execFileSync(
			"git",
			["log", "--format=COMMIT %cI", "--name-only", "--", "docs/"],
			{ cwd: repoRoot, encoding: "utf8" },
		);
	} catch {
		return lastModByDoc;
	}

	let currentDate = "";
	for (const rawLine of output.split(/\r?\n/)) {
		const line = rawLine.trim();
		if (!line) continue;
		if (line.startsWith("COMMIT ")) {
			currentDate = line.slice("COMMIT ".length).trim();
			continue;
		}
		if (!currentDate || !line.startsWith("docs/") || !line.endsWith(".md")) {
			continue;
		}
		const relPath = line.slice("docs/".length);
		if (!(relPath in lastModByDoc)) {
			lastModByDoc[relPath] = currentDate;
		}
	}
	return lastModByDoc;
}

function readSoftwareVersion(repoRoot: string): string {
	const pkgPath = path.join(repoRoot, "packages/zyncbase/package.json");
	const pkg = JSON.parse(readFileSync(pkgPath, "utf8")) as { version?: string };
	if (typeof pkg.version !== "string" || !pkg.version.trim()) {
		throw new Error(`Missing version in ${pkgPath}`);
	}
	return pkg.version.trim();
}

function buildLlmsTxt(
	sections: Array<{ title: string; entries: DocSummary[] }>,
): string {
	const lines: string[] = [
		"# ZyncBase",
		"",
		"> One ~7 MB Zig server, one SQLite WAL file, and every realtime primitive your app needs — Store, Presence, Actions, and Yjs over one WebSocket.",
		"",
		"ZyncBase is a self-hosted realtime database server compiled into a single ~7 MB Zig binary backed by one SQLite WAL file, with $0 per-message billing. Clients and trusted backend workers connect over a single MessagePack WebSocket for server-filtered live queries (Store), 60fps ephemeral Presence, schema-validated Action RPCs/streams, and Yjs CRDT collaboration. Schema, server config, and fail-closed authorization rules are declared in strict JSON. All four npm packages release in lockstep: `zyncbase` (server CLI, FSL-1.1-ALv2), `@zyncbase/client` (Apache-2.0), `@zyncbase/backend` (Apache-2.0), and `@zyncbase/testing` (Apache-2.0).",
		"",
		"Quick install:",
		"",
		"```sh",
		"bunx zyncbase init my-app --react   # or --solid",
		"```",
		"",
		"Key links:",
		"",
		`- [Documentation (HTML)](${DOCS_ORIGIN}/)`,
		"- [GitHub Repository](https://github.com/mstdokumaci/zyncbase)",
		"- [npm Package (zyncbase)](https://www.npmjs.com/package/zyncbase)",
		"- Live demos: [Verso](https://verso.zyncbase.dev) · [Quorum](https://quorum.zyncbase.dev) · [Annex](https://annex.zyncbase.dev)",
		"- Every documentation page below links directly to its verbatim `.md` mirror.",
		"",
	];

	for (const section of sections) {
		lines.push(`## ${section.title}`, "");
		for (const entry of section.entries) {
			lines.push(
				`- [${entry.title}](${DOCS_ORIGIN}/${entry.relPath}): ${entry.description}`,
			);
		}
		lines.push("");
	}

	return `${lines.join("\n").trimEnd()}\n`;
}

/**
 * Syncs canonical docs/, brand assets, and static config into gitignored
 * Starlight build inputs and generates public/llms.txt, canonical _headers,
 * raw .md mirrors, and src/assets/site-meta.json.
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

	const nav = JSON.parse(
		readFileSync(path.join(docsDir, "nav.json"), "utf8"),
	) as NavManifest;

	const sections: Array<{ title: string; entries: DocSummary[] }> = [];
	const sectionByDoc: Record<string, string> = {};
	const docItems: string[] = [];
	let indexSource = "";

	for (const section of nav.sections) {
		const entries: DocSummary[] = [];
		for (const relPath of section.items) {
			const source = readFileSync(path.join(docsDir, relPath), "utf8");
			const meta = parseFrontmatter(source, relPath);
			if (relPath === "index.md") indexSource = source;

			const contentDest = path.join(contentDocsDir, relPath);
			const publicDest = path.join(publicDir, relPath);
			mkdirSync(path.dirname(contentDest), { recursive: true });
			mkdirSync(path.dirname(publicDest), { recursive: true });
			writeFileSync(contentDest, source, "utf8");
			writeFileSync(publicDest, source, "utf8");

			entries.push({
				relPath,
				title: meta.title,
				description: meta.description,
			});
			sectionByDoc[relPath] = section.title;
			docItems.push(relPath);
		}
		sections.push({ title: section.title, entries });
	}

	writeFileSync(
		path.join(publicDir, "llms.txt"),
		buildLlmsTxt(sections),
		"utf8",
	);

	const siteMeta: SiteMeta = {
		softwareVersion: readSoftwareVersion(repoRoot),
		sectionByDoc,
		lastModByDoc: collectLastModByDoc(repoRoot),
		homeFaq: extractHomeFaq(indexSource),
	};
	writeFileSync(
		path.join(assetsDir, "site-meta.json"),
		`${JSON.stringify(siteMeta, null, 2)}\n`,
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

	for (const file of ["_redirects", "robots.txt"]) {
		copyChecked(path.join(staticDir, file), path.join(publicDir, file));
	}

	copyChecked(
		path.join(docsDir, "operations/grafana-dashboard.json"),
		path.join(publicDir, "operations/grafana-dashboard.json"),
	);

	const staticHeaders = readFileSync(path.join(staticDir, "_headers"), "utf8");
	writeFileSync(
		path.join(publicDir, "_headers"),
		buildHeadersFile(staticHeaders, docItems),
		"utf8",
	);
}

const invokedPath = process.argv[1] ? path.resolve(process.argv[1]) : "";
if (invokedPath === scriptPath) {
	syncDocs();
}
