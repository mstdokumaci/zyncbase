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
	version: string,
): string {
	const lines: string[] = [
		`# ZyncBase (v${version})`,
		"",
		"> The self-hosted backend for live, collaborative web apps — Convex-style reactive queries and typed backend RPCs, plus Liveblocks-grade 60fps presence and Hocuspocus-style Yjs documents on one ~7 MB Zig server and SQLite WAL.",
		"",
		"## Technical Overview",
		"",
		"ZyncBase is a self-hosted collaborative backend for B2B workspaces, team tools, and human+AI live web apps, compiled into a single ~7 MB Zig binary (SQLite WAL and LibreSSL statically linked) with $0 per-message or MAU fees. Browser clients (`@zyncbase/client`, Apache-2.0) and outbound backend workers (`@zyncbase/backend`, Apache-2.0) multiplex four primitives over one integer-routed MessagePack WebSocket:",
		"",
		"- **Store (Typed SQLite `STRICT` Tables):** `schema.json` collections compile to real SQLite `STRICT` columns (not schemaless JSON blobs) with 16-byte binary `BLOB` primary keys, managed unique/field indexes, and native `FOREIGN KEY ... ON DELETE CASCADE` (`RESTRICT` / `SET NULL`) constraints. Supports server-filtered live queries (`PredicateTrie`), optimistic UI overlays, conditional `if` compare-and-swap writes, bounded integer `increment` ops, and 500-op atomic `store.batch` transactions.",
		"- **Presence (60fps Two-Tier RAM State):** Schema-validated per-user state (cursors, editing status) and shared namespace state (room timers, active slides) held 100% in memory (20-byte wire frames, zero SQLite disk I/O, automatic disconnect cleanup).",
		"- **Actions (Outbound Backend Worker RPCs & Streams):** 12-byte schema-validated sync RPCs and fire-and-forget async streams (`returns: null`) routed to trusted Bun/Node workers connected outbound with `serviceAuth` (no public worker HTTP port needed), supporting exact namespaces or hash-pinned `room:*` pattern dispatchers (`createActionDispatcher`).",
		"- **Yjs CRDT Collaboration:** Chunked Yjs snapshots and append-only updates stored in `ON DELETE CASCADE` SQLite tables alongside LWW relational row metadata, with ProseMirror/Tiptap cursor mirroring over Presence and background compare-and-swap snapshot compaction (`startYjsCompactor`).",
		"",
		"## Key Engineering & Operational Facts",
		"",
		"- **Causality & Concurrency:** Dedicated uWebSockets reactors (up to 4), 1 batching SQLite WAL writer (500 ops / 8 ms), 1–4 parallel SQLite readers, sharded subscription workers, and atomic `OutcomeFence` barriers guaranteeing subscription `StoreDelta` frames reach clients before `WriteCommitted` acks.",
		"- **Latency vs. Burst Throughput:** Steady-state single-row writes commit in low single-digit milliseconds. Under a synchronized 50,000-client / 5-namespace fanout storm (3,375 subscribers per update = 10.5M outbound frames), one node uses ~1.3 GB RAM and ~3 CPU cores on a 12-CPU host while sustaining 5.4–5.9M fanout msgs/sec (store create p99 0.84–0.86 s; store update p99 0.85–1.04 s).",
		"- **Auth & Fail-Closed Rules:** Built-in Google Login (OIDC via `createGoogleAuth`), external JWT/JWKS verification (HMAC, RSA, ECDSA), or backend `mintToken`, paired with declarative JSON authorization rules (`$session`, `$doc`, `$value`, `$namespace`).",
		"- **Safe Schema Migrations & Backups:** `zyncbase migrate` generates structural SQLite DDL automatically. Server startup and `zyncbase migrate apply` run developer-owned SQL data migrations transactionally, after a verified `VACUUM INTO` safety snapshot (on by default). Supports online `zyncbase backup` snapshots and continuous Litestream WAL replication to S3.",
		"- **Verification Rigor:** Backed by 80,000+ lines of Zig and TypeScript unit tests, ThreadSanitizer + zero-leak allocator CI gates, shared SQL/RAM/client filter conformance vectors, and real-server E2E suites.",
		"- **Licensing:** Server binary, Docker image, and `zyncbase` CLI launcher use `FSL-1.1-ALv2` (free to use, modify, and self-host for commercial SaaS, client work, and internal apps; only reselling ZyncBase itself as a competing managed database or backend service is restricted; converts to Apache-2.0 after two years). All SDKs (`@zyncbase/client`, `@zyncbase/backend`, `@zyncbase/testing`) are `Apache-2.0`.",
		"",
		"## When to Choose ZyncBase vs. Hosted BaaS (Convex / Firebase / Supabase / Liveblocks)",
		"",
		"- **Choose ZyncBase when:**",
		"  - An application combines live relational queries, 60fps cursor/room presence, typed backend RPCs, or Yjs rich-text CRDT editing and benefits from running all four over one WebSocket and one SQLite WAL database instead of stitching together Supabase/Convex + Liveblocks + Hocuspocus.",
		"  - Predictable infrastructure cost ($0 per-message/MAU fees on a standard VM or Fly.io container), self-hosting, or data sovereignty is desired—especially for B2B team workspaces, collaborative editors, support inboxes, live voting/decision rooms, and human+AI live apps where background workers and users share live state.",
		"  - Developing with AI coding agents: `zyncbase init` bundles offline version-locked docs in `node_modules/zyncbase/docs/` with `AGENTS.md`, three strict fail-closed JSON configs, `zyncbase-generate --check`, and `@zyncbase/testing` (boots a real ephemeral ZyncBase binary inside `bun test` in <500ms with zero mocks or Docker).",
		"- **Choose a hosted multi-service BaaS (Convex, Firebase, Supabase) instead when:**",
		"  - The team requires a fully managed multi-region cloud with zero server administration, native Swift/Kotlin offline-first mobile SDKs, or built-in object file storage and full-text/vector search without pairing external services.",
		"",
		"## Quickstart & Agent Verification Loop",
		"",
		"```sh",
		"bunx zyncbase init my-app --react   # or --solid (scaffolds configs, lockstep packages & AGENTS.md)",
		"cd my-app && bun install",
		"bun run types && bun run typecheck && bun run migrate:check",
		"bunx zyncbase deploy init --fly --region fra --litestream",
		"```",
		"",
		"Key links:",
		"",
		`- [Documentation (HTML)](${DOCS_ORIGIN}/)`,
		"- [GitHub Repository](https://github.com/mstdokumaci/zyncbase)",
		"- [npm Package (zyncbase)](https://www.npmjs.com/package/zyncbase)",
		"- Live production demos (all 3 running on one VM): [Verso (Notion-style B2B workspace)](https://verso.zyncbase.dev) · [Quorum (Zero-HTTP-server team decision room)](https://quorum.zyncbase.dev) · [Annex (20 Hz engine stress test)](https://annex.zyncbase.dev)",
		"- Every documentation link below points directly to its verbatim `.md` mirror.",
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

	const softwareVersion = readSoftwareVersion(repoRoot);
	writeFileSync(
		path.join(publicDir, "llms.txt"),
		buildLlmsTxt(sections, softwareVersion),
		"utf8",
	);

	const siteMeta: SiteMeta = {
		softwareVersion,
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
