import { execFileSync } from "node:child_process";
import {
	existsSync,
	mkdtempSync,
	readFileSync,
	rmSync,
	statSync,
	writeFileSync,
} from "node:fs";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { type DefaultTreeAdapterTypes, parse as parseHtml } from "parse5";

const SITE_ORIGIN = "https://zyncbase.dev";
const DOCS_ORIGIN = "https://docs.zyncbase.dev";

const REQUIRED_ROOT_OUTPUTS = [
	"index.html",
	"404.html",
	"robots.txt",
	"sitemap.xml",
	"_headers",
	"_redirects",
	"favicon.svg",
	"favicon.ico",
	"social-preview.png",
	"lockup-on-dark.svg",
	"lockup-on-light.svg",
	"stack-collapse-on-dark.svg",
	"stack-collapse-on-light.svg",
	"architecture-on-dark.svg",
	"architecture-on-light.svg",
];

const REQUIRED_DEMO_ORIGINS = [
	"https://verso.zyncbase.dev",
	"https://quorum.zyncbase.dev",
	"https://annex.zyncbase.dev",
];

interface AnchorInfo {
	href: string;
	target: string | null;
	rel: string | null;
}

interface PageDom {
	ids: Set<string>;
	anchors: AnchorInfo[];
	imgSrcs: string[];
}

function isFile(filePath: string): boolean {
	return existsSync(filePath) && statSync(filePath).isFile();
}

function isNonEmptyFile(filePath: string): boolean {
	return isFile(filePath) && statSync(filePath).size > 0;
}

function attrValue(
	el: DefaultTreeAdapterTypes.Element,
	name: string,
): string | null {
	const found = el.attrs.find((attr) => attr.name === name);
	return found ? found.value : null;
}

function walkElements(
	node: DefaultTreeAdapterTypes.ParentNode,
	onElement: (el: DefaultTreeAdapterTypes.Element) => void,
): void {
	for (const child of node.childNodes) {
		if ("tagName" in child) {
			onElement(child);
			if (child.tagName === "template" && "content" in child) {
				walkElements(child.content, onElement);
			}
			walkElements(child, onElement);
		}
	}
}

function parseDom(html: string): PageDom {
	const dom: PageDom = { ids: new Set(), anchors: [], imgSrcs: [] };
	const doc = parseHtml(html);

	walkElements(doc, (el) => {
		const id = attrValue(el, "id");
		if (id) dom.ids.add(id);

		if (el.tagName === "a") {
			const href = attrValue(el, "href");
			if (href !== null) {
				dom.anchors.push({
					href,
					target: attrValue(el, "target"),
					rel: attrValue(el, "rel"),
				});
			}
		} else if (el.tagName === "img") {
			const src = attrValue(el, "src");
			if (src !== null) dom.imgSrcs.push(src);
		}
	});

	return dom;
}

function checkRootOutputs(distDir: string, errors: string[]): void {
	for (const file of REQUIRED_ROOT_OUTPUTS) {
		if (!isNonEmptyFile(path.join(distDir, file))) {
			errors.push(`Missing or empty required build output: dist/${file}`);
		}
	}
}

function checkRobotsAndSitemap(distDir: string, errors: string[]): void {
	const robotsPath = path.join(distDir, "robots.txt");
	if (isNonEmptyFile(robotsPath)) {
		const text = readFileSync(robotsPath, "utf8");
		if (!text.includes(`Sitemap: ${SITE_ORIGIN}/sitemap.xml`)) {
			errors.push(
				`dist/robots.txt: missing "Sitemap: ${SITE_ORIGIN}/sitemap.xml"`,
			);
		}
	}

	const sitemapPath = path.join(distDir, "sitemap.xml");
	if (isNonEmptyFile(sitemapPath)) {
		const xml = readFileSync(sitemapPath, "utf8");
		if (!xml.includes(`<loc>${SITE_ORIGIN}/</loc>`)) {
			errors.push(`dist/sitemap.xml: missing <loc>${SITE_ORIGIN}/</loc>`);
		}
	}

	const redirectsPath = path.join(distDir, "_redirects");
	if (isNonEmptyFile(redirectsPath)) {
		const text = readFileSync(redirectsPath, "utf8");
		const expectedRule = `/llms.txt ${DOCS_ORIGIN}/llms.txt 301`;
		if (!text.includes(expectedRule)) {
			errors.push(`dist/_redirects: missing "${expectedRule}"`);
		}
	}
}

function checkJsonLd(html: string, errors: string[]): void {
	const match = html.match(
		/<script\b[^>]*type=["']application\/ld\+json["'][^>]*>([\s\S]*?)<\/script>/i,
	);
	if (!match) {
		errors.push('dist/index.html: missing <script type="application/ld+json">');
		return;
	}

	let parsed: unknown;
	try {
		parsed = JSON.parse(match[1]);
	} catch (err) {
		errors.push(`dist/index.html: invalid JSON-LD (${String(err)})`);
		return;
	}

	const graph =
		parsed && typeof parsed === "object" && "@graph" in parsed
			? (parsed as { "@graph"?: unknown })["@graph"]
			: undefined;
	if (!Array.isArray(graph)) {
		errors.push("dist/index.html: JSON-LD missing @graph array");
		return;
	}

	const types = new Set(
		graph
			.filter(
				(item): item is Record<string, unknown> =>
					Boolean(item) && typeof item === "object",
			)
			.flatMap((item) => {
				const t = item["@type"];
				return Array.isArray(t) ? t : [t];
			})
			.filter((t): t is string => typeof t === "string"),
	);

	for (const required of [
		"Organization",
		"WebSite",
		"SoftwareApplication",
		"SoftwareSourceCode",
	]) {
		if (!types.has(required)) {
			errors.push(`dist/index.html: JSON-LD @graph missing ${required}`);
		}
	}
}

function checkHeadMeta(html: string, errors: string[]): void {
	const h1Count = (html.match(/<h1\b/gi) ?? []).length;
	if (h1Count !== 1) {
		errors.push(`dist/index.html: expected exactly 1 <h1>, found ${h1Count}`);
	}

	const checks: Array<[string, RegExp]> = [
		[
			'link[rel="canonical"]',
			/<link\b[^>]*rel=["']canonical["'][^>]*href=["']https:\/\/zyncbase\.dev\/["']/i,
		],
		['meta[name="robots"]', /<meta\b[^>]*name=["']robots["'][^>]*>/i],
		[
			'meta[property="og:type"][content="website"]',
			/<meta\b[^>]*property=["']og:type["'][^>]*content=["']website["']/i,
		],
		[
			'meta[property="og:image:width"]',
			/<meta\b[^>]*property=["']og:image:width["'][^>]*>/i,
		],
		[
			'meta[name="twitter:title"]',
			/<meta\b[^>]*name=["']twitter:title["'][^>]*>/i,
		],
		[
			'link[rel="alternate"][href="https://docs.zyncbase.dev/llms.txt"]',
			/<link\b[^>]*rel=["']alternate["'][^>]*href=["']https:\/\/docs\.zyncbase\.dev\/llms\.txt["']/i,
		],
	];

	for (const [label, pattern] of checks) {
		if (!pattern.test(html)) {
			errors.push(`dist/index.html: missing ${label}`);
		}
	}

	checkJsonLd(html, errors);
}

function checkLocalImages(
	distDir: string,
	imgSrcs: string[],
	errors: string[],
): void {
	for (const src of imgSrcs) {
		if (
			src.startsWith("/") &&
			!isNonEmptyFile(path.join(distDir, src.slice(1)))
		) {
			errors.push(`dist/index.html: missing image asset ${src}`);
		}
	}
}

function checkAnchor(
	anchor: AnchorInfo,
	ids: Set<string>,
	seenDemos: Set<string>,
	errors: string[],
): number {
	const { href, target, rel } = anchor;
	if (href.startsWith("#") || href.startsWith("/#")) {
		const targetId = href.slice(href.indexOf("#") + 1);
		if (targetId && !ids.has(targetId)) {
			errors.push(`dist/index.html: broken anchor link ${href}`);
		}
		return 0;
	}
	if (!/^https?:\/\//i.test(href)) return 0;

	const url = new URL(href);
	if (url.origin === DOCS_ORIGIN || url.origin === SITE_ORIGIN) {
		if (target === "_blank") {
			errors.push(
				`dist/index.html: docs/site link must not use target="_blank" (${href})`,
			);
		}
		return 0;
	}

	if (target !== "_blank") {
		errors.push(
			`dist/index.html: external link missing target="_blank" (${href})`,
		);
	}
	const relTokens = new Set(
		(rel ?? "").toLowerCase().split(/\s+/).filter(Boolean),
	);
	if (!relTokens.has("noopener") || !relTokens.has("noreferrer")) {
		errors.push(
			`dist/index.html: external link missing rel="noopener noreferrer" (${href})`,
		);
	}
	if (REQUIRED_DEMO_ORIGINS.includes(url.origin)) {
		seenDemos.add(url.origin);
	}
	return 1;
}

function checkLinksAndImages(
	distDir: string,
	dom: PageDom,
	errors: string[],
): number {
	const seenDemos = new Set<string>();
	let externalCount = 0;

	checkLocalImages(distDir, dom.imgSrcs, errors);
	for (const anchor of dom.anchors) {
		externalCount += checkAnchor(anchor, dom.ids, seenDemos, errors);
	}
	for (const origin of REQUIRED_DEMO_ORIGINS) {
		if (!seenDemos.has(origin)) {
			errors.push(`dist/index.html: missing required demo link to ${origin}`);
		}
	}

	return externalCount;
}

const VALID_CLIENT_WIRE_OPCODES = new Set([0x11, 0x21, 0x30]);

function checkWireFrames(siteDir: string, errors: string[]): void {
	const inspectorPath = path.join(
		siteDir,
		"src/components/WireInspector.astro",
	);
	const source = readFileSync(inspectorPath, "utf8");
	const frameRe =
		/id:\s*"([^"]+)"[\s\S]*?bytes:\s*(\d+),\s*call:\s*'([^']+)',\s*hex:\s*"([^"]+)"/g;

	let count = 0;
	for (const match of source.matchAll(frameRe)) {
		count += 1;
		const [, id, bytesRaw, , hex] = match;
		const declaredBytes = Number(bytesRaw);
		const tokens = hex.trim().split(/\s+/).filter(Boolean);
		if (tokens.some((tok) => !/^[0-9a-f]{2}$/i.test(tok))) {
			errors.push(`WireInspector (${id}): invalid hex byte in "${hex}"`);
			continue;
		}
		if (tokens.length !== declaredBytes) {
			errors.push(
				`WireInspector (${id}): declared ${declaredBytes} B, hex has ${tokens.length} B`,
			);
		}
		const firstByte = Number.parseInt(tokens[0] ?? "0", 16);
		const opcode = Number.parseInt(tokens[1] ?? "0", 16);
		if (firstByte < 0x92 || firstByte > 0x9f) {
			errors.push(
				`WireInspector (${id}): expected MessagePack positional fixarray header (0x92..0x9f), got 0x${firstByte.toString(16)}`,
			);
		}
		if (!VALID_CLIENT_WIRE_OPCODES.has(opcode)) {
			errors.push(
				`WireInspector (${id}): unexpected wire opcode 0x${opcode.toString(16)}`,
			);
		}
	}

	if (count !== 4) {
		errors.push(`WireInspector: expected 4 wire frames, found ${count}`);
	}
}

function checkCodeSnippets(siteDir: string, errors: string[]): void {
	const repoRoot = path.resolve(siteDir, "../..");
	const tscBin = path.join(repoRoot, "node_modules/typescript/bin/tsc");
	if (!isFile(tscBin)) return;

	const primitivesSource = readFileSync(
		path.join(siteDir, "src/components/Primitives.astro"),
		"utf8",
	);
	const inspectorSource = readFileSync(
		path.join(siteDir, "src/components/WireInspector.astro"),
		"utf8",
	);

	const tmpDir = mkdtempSync(path.join(os.tmpdir(), "zyncbase-web-snippets-"));
	try {
		writeFileSync(
			path.join(tmpDir, "ambient.d.ts"),
			[
				'import type { ZyncBaseClient } from "@zyncbase/client";',
				"declare global {",
				"  const client: ZyncBaseClient;",
				"  const serviceClient: ZyncBaseClient;",
				"  const pageId: string;",
				"  function renderSidebar(rows: unknown, pending: unknown): void;",
				"  function renderCursor(userId: string, data: unknown): void;",
				"  function renderEditor(doc: unknown): void;",
				"}",
				"",
			].join("\n"),
			"utf8",
		);

		writeFileSync(
			path.join(tmpDir, "zyncbase-schema.ts"),
			[
				"export interface ZyncBaseSchema {",
				"  rooms: { phase: string; vote_ends_at: number; votes_cast: number; votes_version: number };",
				"  pages: { title: string; archived: boolean };",
				"}",
				"export interface ZyncBaseActions {",
				"  extend_vote: {",
				"    params: { room_id: string; duration_ms: number };",
				"    returns: { vote_ends_at: number };",
				"  };",
				"}",
				"",
			].join("\n"),
			"utf8",
		);

		const files = ["ambient.d.ts", "zyncbase-schema.ts"];
		const snippetRe = /filename:\s*"([^"]+)",\s*code:\s*`((?:\\.|[^`\\])*)`/g;
		let snippetCount = 0;
		for (const match of primitivesSource.matchAll(snippetRe)) {
			snippetCount += 1;
			const [, filename, rawCode] = match;
			const unescaped = rawCode
				.replace(/\\`/g, "`")
				.replace(/\\\$\{/g, "${")
				.replace(/\\\\/g, "\\");
			const outName = `prim_${snippetCount}_${filename}`;
			writeFileSync(path.join(tmpDir, outName), `${unescaped}\n`, "utf8");
			files.push(outName);
		}
		if (snippetCount !== 4) {
			errors.push(
				`Primitives.astro: expected 4 code snippets, found ${snippetCount}`,
			);
		}

		const calls = [...inspectorSource.matchAll(/call:\s*'([^']+)'/g)].map(
			(m) => m[1],
		);
		writeFileSync(
			path.join(tmpDir, "wire_calls.ts"),
			[
				'import { watchYjsDocument } from "@zyncbase/client/yjs";',
				"export async function verifyWireCalls() {",
				...calls.map((call) => `  ${call}`),
				"}",
				"",
			].join("\n"),
			"utf8",
		);
		files.push("wire_calls.ts");

		const sdkClient = path.join(repoRoot, "sdk/typescript/client/src");
		const sdkBackend = path.join(repoRoot, "sdk/typescript/backend/src");
		const tsconfig = {
			compilerOptions: {
				target: "ES2023",
				module: "ESNext",
				moduleResolution: "bundler",
				jsx: "react-jsx",
				strict: true,
				noEmit: true,
				skipLibCheck: true,
				typeRoots: [
					path.join(siteDir, "node_modules/@types"),
					path.join(repoRoot, "node_modules/@types"),
				],
				types: ["node", "react"],
				paths: {
					"@zyncbase/client": [path.join(sdkClient, "index.ts")],
					"@zyncbase/client/react": [path.join(sdkClient, "react/index.ts")],
					"@zyncbase/client/solid": [path.join(sdkClient, "solid/index.ts")],
					"@zyncbase/client/yjs": [path.join(sdkClient, "yjs/index.ts")],
					"@zyncbase/backend": [path.join(sdkBackend, "index.ts")],
					"@zyncbase/backend/yjs": [path.join(sdkBackend, "yjs/index.ts")],
					react: [path.join(repoRoot, "node_modules/@types/react/index.d.ts")],
					"react/jsx-runtime": [
						path.join(repoRoot, "node_modules/@types/react/jsx-runtime.d.ts"),
					],
					yjs: [path.join(repoRoot, "node_modules/yjs/dist/src/index.d.ts")],
				},
			},
			files,
		};
		const tsconfigPath = path.join(tmpDir, "tsconfig.json");
		writeFileSync(tsconfigPath, JSON.stringify(tsconfig, null, 2), "utf8");

		execFileSync(process.execPath, [tscBin, "-p", tsconfigPath, "--noEmit"], {
			cwd: repoRoot,
			encoding: "utf8",
			stdio: "pipe",
		});
	} catch (err) {
		const stdout =
			err && typeof err === "object" && "stdout" in err
				? String((err as { stdout?: unknown }).stdout ?? "")
				: "";
		const stderr =
			err && typeof err === "object" && "stderr" in err
				? String((err as { stderr?: unknown }).stderr ?? "")
				: "";
		errors.push(
			`Landing-page TypeScript snippet check failed:\n${stdout}\n${stderr}`.trim(),
		);
	} finally {
		rmSync(tmpDir, { recursive: true, force: true });
	}
}

function check404Page(distDir: string, errors: string[]): void {
	const notFoundPath = path.join(distDir, "404.html");
	if (!isNonEmptyFile(notFoundPath)) return;
	const html = readFileSync(notFoundPath, "utf8");
	if (!/name=["']robots["'][^>]*content=["']noindex/i.test(html)) {
		errors.push("dist/404.html: missing noindex robots meta tag");
	}
	if (/rel=["']canonical["']/i.test(html)) {
		errors.push('dist/404.html: must not include rel="canonical"');
	}
}

function main(): void {
	const siteDir = path.resolve(
		path.dirname(fileURLToPath(import.meta.url)),
		"..",
	);
	const distDir = path.join(siteDir, "dist");
	const errors: string[] = [];

	checkRootOutputs(distDir, errors);
	checkRobotsAndSitemap(distDir, errors);
	check404Page(distDir, errors);
	checkWireFrames(siteDir, errors);
	checkCodeSnippets(siteDir, errors);

	let externalCount = 0;
	const indexPath = path.join(distDir, "index.html");
	if (isNonEmptyFile(indexPath)) {
		const html = readFileSync(indexPath, "utf8");
		const dom = parseDom(html);
		checkHeadMeta(html, errors);
		externalCount = checkLinksAndImages(distDir, dom, errors);
	}

	if (errors.length > 0) {
		console.error(errors.join("\n"));
		process.exitCode = 1;
		return;
	}

	console.log(
		`Verified zyncbase.dev build: all required assets, SEO/JSON-LD, ${externalCount} external links, demo origins, anchors, and 404.html passed.`,
	);
}

main();
