import { existsSync, readFileSync, statSync } from "node:fs";
import path from "node:path";

const DOCS_ORIGIN = "https://docs.zyncbase.dev";
const GITHUB_EDIT_BASE =
	"https://github.com/mstdokumaci/zyncbase/edit/main/docs/";

interface NavManifest {
	sections: Array<{ title: string; items: string[] }>;
}

interface PageEntry {
	docRelPath: string;
	html: string;
}

const REQUIRED_ROOT_OUTPUTS = [
	"404.html",
	"llms.txt",
	"_headers",
	"_redirects",
	"favicon.svg",
	"favicon.ico",
	"social-preview.png",
	"pagefind/pagefind.js",
];

function htmlRelPathForDoc(docRelPath: string): string {
	if (docRelPath === "index.md") return "index.html";
	return path.join(docRelPath.slice(0, -".md".length), "index.html");
}

function isFile(filePath: string): boolean {
	return existsSync(filePath) && statSync(filePath).isFile();
}

function resolveDistFile(distDir: string, urlPath: string): string | null {
	const cleaned = urlPath.replace(/^\/+/, "");
	const candidates = cleaned
		? [
				path.join(distDir, cleaned),
				path.join(distDir, cleaned, "index.html"),
				path.join(distDir, `${cleaned}.html`),
			]
		: [path.join(distDir, "index.html")];

	return candidates.find(isFile) ?? null;
}

function extractIds(html: string): Set<string> {
	const ids = new Set<string>();
	for (const match of html.matchAll(
		/\bid=(?:"([^"]+)"|'([^']+)'|([^\s>]+))/gi,
	)) {
		const id = match[1] ?? match[2] ?? match[3];
		if (id) ids.add(id);
	}
	return ids;
}

function checkRootOutputs(distDir: string, errors: string[]): void {
	for (const requiredFile of REQUIRED_ROOT_OUTPUTS) {
		const fullPath = path.join(distDir, requiredFile);
		if (!existsSync(fullPath) || statSync(fullPath).size === 0) {
			errors.push(
				`Missing or empty required build output: dist/${requiredFile}`,
			);
		}
	}

	if (existsSync(path.join(distDir, "llms-full.txt"))) {
		errors.push("dist/llms-full.txt must not be generated");
	}
}

function checkLlmsLinks(distDir: string, errors: string[]): void {
	const llmsPath = path.join(distDir, "llms.txt");
	if (!existsSync(llmsPath)) return;

	const llmsText = readFileSync(llmsPath, "utf8");
	for (const match of llmsText.matchAll(
		/\]\((https:\/\/docs\.zyncbase\.dev\/[^)\s]+)\)/g,
	)) {
		const url = new URL(match[1]);
		if (!resolveDistFile(distDir, url.pathname)) {
			errors.push(`llms.txt points to missing asset: ${match[1]}`);
		}
	}
}

function collectPages(
	distDir: string,
	docItems: string[],
	errors: string[],
): {
	pageHtml: Map<string, PageEntry>;
	idsByHtmlFile: Map<string, Set<string>>;
} {
	const pageHtml = new Map<string, PageEntry>();
	const idsByHtmlFile = new Map<string, Set<string>>();

	for (const docRelPath of docItems) {
		const mdMirror = path.join(distDir, docRelPath);
		if (!existsSync(mdMirror) || statSync(mdMirror).size === 0) {
			errors.push(`Missing raw markdown mirror: dist/${docRelPath}`);
		}

		const htmlRel = htmlRelPathForDoc(docRelPath);
		const htmlAbs = path.join(distDir, htmlRel);
		if (!existsSync(htmlAbs) || statSync(htmlAbs).size === 0) {
			errors.push(`Missing rendered HTML page: dist/${htmlRel}`);
			continue;
		}
		const html = readFileSync(htmlAbs, "utf8");
		pageHtml.set(htmlAbs, { docRelPath, html });
		idsByHtmlFile.set(htmlAbs, extractIds(html));
	}

	return { pageHtml, idsByHtmlFile };
}

function resolveLinkTarget(
	distDir: string,
	htmlAbs: string,
	rawPath: string,
): string | null {
	if (!rawPath) return htmlAbs;
	if (rawPath.startsWith("/")) return resolveDistFile(distDir, rawPath);

	const resolved = path.resolve(path.dirname(htmlAbs), rawPath);
	if (!existsSync(resolved)) return null;
	return statSync(resolved).isDirectory()
		? path.join(resolved, "index.html")
		: resolved;
}

function verifyTargetFragment(
	targetFile: string,
	rawFragment: string,
	href: string,
	relHtml: string,
	idsByHtmlFile: Map<string, Set<string>>,
	errors: string[],
): void {
	if (!rawFragment || !targetFile.endsWith(".html")) return;

	let ids = idsByHtmlFile.get(targetFile);
	if (!ids) {
		ids = extractIds(readFileSync(targetFile, "utf8"));
		idsByHtmlFile.set(targetFile, ids);
	}
	const decoded = decodeURIComponent(rawFragment);
	if (!ids.has(decoded)) {
		errors.push(`${relHtml}: missing target #${decoded} for link ${href}`);
	}
}

function verifyLinkHref(
	href: string,
	distDir: string,
	htmlAbs: string,
	relHtml: string,
	idsByHtmlFile: Map<string, Set<string>>,
	errors: string[],
): void {
	if (!href) return;
	if (/^\.\.?\/.*\.md(?:$|[?#])/i.test(href)) {
		errors.push(`${relHtml}: leaked relative .md link ${href}`);
		return;
	}
	if (/^(?:[a-z][a-z\d+.-]*:|\/\/)/i.test(href)) {
		if (
			href.startsWith(DOCS_ORIGIN) &&
			!resolveDistFile(distDir, new URL(href).pathname)
		) {
			errors.push(`${relHtml}: broken absolute docs link ${href}`);
		}
		return;
	}

	const hashIdx = href.indexOf("#");
	const rawPath = hashIdx === -1 ? href : href.slice(0, hashIdx);
	const rawFragment = hashIdx === -1 ? "" : href.slice(hashIdx + 1);

	const targetFile = resolveLinkTarget(distDir, htmlAbs, rawPath);
	if (!targetFile || !existsSync(targetFile)) {
		errors.push(`${relHtml}: broken internal link ${href}`);
		return;
	}
	verifyTargetFragment(
		targetFile,
		rawFragment,
		href,
		relHtml,
		idsByHtmlFile,
		errors,
	);
}

function verifyPage(
	distDir: string,
	htmlAbs: string,
	entry: PageEntry,
	idsByHtmlFile: Map<string, Set<string>>,
	errors: string[],
): number {
	const { docRelPath, html } = entry;
	const relHtml = path.relative(distDir, htmlAbs);

	const h1Count = (html.match(/<h1\b/gi) ?? []).length;
	if (h1Count !== 1) {
		errors.push(`${relHtml}: expected exactly 1 <h1>, found ${h1Count}`);
	}

	const htmlWithoutCode = html
		.replace(/<pre\b[\s\S]*?<\/pre>/gi, "")
		.replace(/<code\b[\s\S]*?<\/code>/gi, "");
	if (/\[!(?:NOTE|IMPORTANT|WARNING|TIP|CAUTION)\]/i.test(htmlWithoutCode)) {
		errors.push(`${relHtml}: unconverted GitHub alert syntax found in HTML`);
	}

	const expectedAltHref = `/${docRelPath}`;
	const escapedAltHref = expectedAltHref.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
	const hasAltMarkdown = new RegExp(
		`<link\\b[^>]*rel=["']alternate["'][^>]*type=["']text/markdown["'][^>]*href=["']${escapedAltHref}["']`,
		"i",
	).test(html);
	if (!hasAltMarkdown) {
		errors.push(
			`${relHtml}: missing <link rel="alternate" type="text/markdown" href="${expectedAltHref}">`,
		);
	}

	const expectedEditUrl = `${GITHUB_EDIT_BASE}${docRelPath}`;
	if (!html.includes(expectedEditUrl)) {
		errors.push(`${relHtml}: missing expected editUrl ${expectedEditUrl}`);
	}

	for (const anchorTag of html.matchAll(
		/<a\b[^>]*\bhref=(?:"([^"]*)"|'([^']*)')/gi,
	)) {
		const href = anchorTag[1] ?? anchorTag[2] ?? "";
		verifyLinkHref(href, distDir, htmlAbs, relHtml, idsByHtmlFile, errors);
	}

	return (html.match(/class="[^"]*\bstarlight-aside\b/gi) ?? []).length;
}

function checkMermaid(distDir: string, errors: string[]): void {
	const indexHtml = readFileSync(path.join(distDir, "index.html"), "utf8");
	if (indexHtml.includes('data-language="mermaid"')) {
		errors.push(
			"dist/index.html: Mermaid block was swallowed by Expressive Code",
		);
	}
	if (!/<pre\b[^>]*class="[^"]*\bmermaid\b/i.test(indexHtml)) {
		errors.push(
			'dist/index.html: missing rendered <pre class="mermaid"> container',
		);
	}
}

function main(): void {
	const siteDir = path.resolve(import.meta.dir, "..");
	const repoRoot = path.resolve(siteDir, "../..");
	const docsDir = path.join(repoRoot, "docs");
	const distDir = path.join(siteDir, "dist");

	const nav = JSON.parse(
		readFileSync(path.join(docsDir, "nav.json"), "utf8"),
	) as NavManifest;
	const docItems = nav.sections.flatMap((section) => section.items);
	const errors: string[] = [];

	checkRootOutputs(distDir, errors);
	checkLlmsLinks(distDir, errors);

	const { pageHtml, idsByHtmlFile } = collectPages(distDir, docItems, errors);
	let totalAsides = 0;
	for (const [htmlAbs, entry] of pageHtml) {
		totalAsides += verifyPage(distDir, htmlAbs, entry, idsByHtmlFile, errors);
	}

	if (totalAsides < 18) {
		errors.push(
			`Expected at least 18 Starlight <aside> alerts across docs, found ${totalAsides}`,
		);
	}

	checkMermaid(distDir, errors);

	if (errors.length > 0) {
		console.error(errors.join("\n"));
		process.exitCode = 1;
		return;
	}

	console.log(
		`Verified ${docItems.length} doc pages, ${totalAsides} asides, llms.txt, raw .md mirrors, internal anchors, and Mermaid output.`,
	);
}

main();
