import { existsSync, readFileSync, statSync } from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { type DefaultTreeAdapterTypes, parse as parseHtml } from "parse5";

const DOCS_ORIGIN = "https://docs.zyncbase.dev";
const GITHUB_EDIT_BASE =
	"https://github.com/mstdokumaci/zyncbase/edit/main/docs/";
const SCHEME_OR_SLASH_RE = /^(?:[a-z][a-z\d+.-]*:|\/\/|\/|#)/i;

interface NavManifest {
	sections: Array<{ title: string; items: string[] }>;
}

interface PageEntry {
	docRelPath: string;
	html: string;
	dom: PageDom;
}

interface ContentAnchor {
	href: string;
	target: string | null;
	rel: string | null;
}

interface PageDom {
	ids: Set<string>;
	anchorHrefs: string[];
	contentAnchors: ContentAnchor[];
	imgSrcs: string[];
}

const REQUIRED_ROOT_OUTPUTS = [
	"404.html",
	"llms.txt",
	"robots.txt",
	"sitemap-index.xml",
	"sitemap-0.xml",
	"_headers",
	"_redirects",
	"favicon.svg",
	"favicon.ico",
	"social-preview.png",
	"architecture-on-dark.svg",
	"architecture-on-light.svg",
	"operations/grafana-dashboard.json",
	"pagefind/pagefind.js",
];

function htmlRelPathForDoc(docRelPath: string): string {
	if (docRelPath === "index.md") return "index.html";
	return path.join(docRelPath.slice(0, -".md".length), "index.html");
}

function pageUrlForDoc(docRelPath: string): URL {
	if (docRelPath === "index.md") return new URL("/", DOCS_ORIGIN);
	return new URL(`/${docRelPath.slice(0, -".md".length)}/`, DOCS_ORIGIN);
}

function isFile(filePath: string): boolean {
	return existsSync(filePath) && statSync(filePath).isFile();
}

function isNonEmptyFile(filePath: string): boolean {
	return isFile(filePath) && statSync(filePath).size > 0;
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

function walkElements(
	node: DefaultTreeAdapterTypes.ParentNode,
	onElement: (el: DefaultTreeAdapterTypes.Element, inContent: boolean) => void,
	inContent = false,
): void {
	for (const child of node.childNodes) {
		if ("tagName" in child) {
			const cls = attrValue(child, "class") ?? "";
			const nextInContent =
				inContent || cls.split(/\s+/).includes("sl-markdown-content");
			onElement(child, nextInContent);
			if (child.tagName === "template" && "content" in child) {
				walkElements(child.content, onElement, nextInContent);
			}
			walkElements(child, onElement, nextInContent);
		}
	}
}

function attrValue(
	el: DefaultTreeAdapterTypes.Element,
	attrName: string,
): string | null {
	const attr = el.attrs.find((entry) => entry.name === attrName);
	return attr ? attr.value : null;
}

function recordElement(
	el: DefaultTreeAdapterTypes.Element,
	inContent: boolean,
	dom: PageDom,
): void {
	const id = attrValue(el, "id");
	if (id) dom.ids.add(id);

	if (el.tagName === "a") {
		const href = attrValue(el, "href");
		if (href === null) return;
		dom.anchorHrefs.push(href);
		if (inContent) {
			dom.contentAnchors.push({
				href,
				target: attrValue(el, "target"),
				rel: attrValue(el, "rel"),
			});
		}
		return;
	}
	if (el.tagName === "img") {
		const src = attrValue(el, "src");
		if (src !== null) dom.imgSrcs.push(src);
	}
}

function extractPageDom(html: string): PageDom {
	const dom: PageDom = {
		ids: new Set<string>(),
		anchorHrefs: [],
		contentAnchors: [],
		imgSrcs: [],
	};
	const doc = parseHtml(html);

	walkElements(doc, (el, inContent) => {
		recordElement(el, inContent, dom);
	});

	return dom;
}

function checkRootOutputs(distDir: string, errors: string[]): void {
	for (const requiredFile of REQUIRED_ROOT_OUTPUTS) {
		const fullPath = path.join(distDir, requiredFile);
		if (!isNonEmptyFile(fullPath)) {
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
	if (!isNonEmptyFile(llmsPath)) return;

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
		if (!isNonEmptyFile(mdMirror)) {
			errors.push(`Missing raw markdown mirror: dist/${docRelPath}`);
		}

		const htmlRel = htmlRelPathForDoc(docRelPath);
		const htmlAbs = path.join(distDir, htmlRel);
		if (!isNonEmptyFile(htmlAbs)) {
			errors.push(`Missing rendered HTML page: dist/${htmlRel}`);
			continue;
		}
		const html = readFileSync(htmlAbs, "utf8");
		const dom = extractPageDom(html);
		pageHtml.set(htmlAbs, { docRelPath, html, dom });
		idsByHtmlFile.set(htmlAbs, dom.ids);
	}

	return { pageHtml, idsByHtmlFile };
}

function isPathRelativeMdLink(href: string): boolean {
	if (SCHEME_OR_SLASH_RE.test(href)) return false;
	const rawPath = href.split(/[?#]/, 1)[0] ?? "";
	return rawPath.toLowerCase().endsWith(".md");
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

	let decoded: string;
	try {
		decoded = decodeURIComponent(rawFragment);
	} catch {
		errors.push(`${relHtml}: malformed fragment #${rawFragment} for ${href}`);
		return;
	}

	let ids = idsByHtmlFile.get(targetFile);
	if (!ids) {
		ids = extractPageDom(readFileSync(targetFile, "utf8")).ids;
		idsByHtmlFile.set(targetFile, ids);
	}
	if (!ids.has(decoded)) {
		errors.push(`${relHtml}: missing target #${decoded} for link ${href}`);
	}
}

function verifyLinkHref(
	href: string,
	pageUrl: URL,
	distDir: string,
	relHtml: string,
	idsByHtmlFile: Map<string, Set<string>>,
	errors: string[],
): void {
	if (!href) return;
	if (isPathRelativeMdLink(href)) {
		errors.push(`${relHtml}: leaked relative .md link ${href}`);
		return;
	}

	let resolved: URL;
	try {
		resolved = new URL(href, pageUrl);
	} catch {
		errors.push(`${relHtml}: invalid link URL ${href}`);
		return;
	}

	if (resolved.origin !== DOCS_ORIGIN) return;

	const targetFile = resolveDistFile(distDir, resolved.pathname);
	if (!targetFile) {
		errors.push(`${relHtml}: broken internal link ${href}`);
		return;
	}

	verifyTargetFragment(
		targetFile,
		resolved.hash.slice(1),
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
	const { docRelPath, html, dom } = entry;
	const relHtml = path.relative(distDir, htmlAbs);
	const pageUrl = pageUrlForDoc(docRelPath);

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

	checkPageSeo(html, relHtml, docRelPath === "index.md", errors);

	for (const href of dom.anchorHrefs) {
		verifyLinkHref(href, pageUrl, distDir, relHtml, idsByHtmlFile, errors);
	}

	return (html.match(/class="[^"]*\bstarlight-aside\b/gi) ?? []).length;
}

function checkPageSeo(
	html: string,
	relHtml: string,
	isHome: boolean,
	errors: string[],
): void {
	for (const [label, pattern] of [
		['meta[name="robots"]', /<meta\b[^>]*name=["']robots["'][^>]*>/i],
		[
			'meta[name="twitter:title"]',
			/<meta\b[^>]*name=["']twitter:title["'][^>]*>/i,
		],
		[
			'meta[property="og:image:width"]',
			/<meta\b[^>]*property=["']og:image:width["'][^>]*>/i,
		],
	] as const) {
		if (!pattern.test(html)) {
			errors.push(`${relHtml}: missing ${label}`);
		}
	}

	if (isHome) {
		if (
			!/<meta\b[^>]*property=["']og:type["'][^>]*content=["']website["']/i.test(
				html,
			)
		) {
			errors.push(`${relHtml}: expected og:type="website" on homepage`);
		}
		if (
			!/<link\b[^>]*rel=["']alternate["'][^>]*type=["']text\/plain["'][^>]*href=["']\/llms\.txt["']/i.test(
				html,
			)
		) {
			errors.push(
				`${relHtml}: missing <link rel="alternate" type="text/plain" href="/llms.txt">`,
			);
		}
	}

	checkJsonLd(html, relHtml, isHome, errors);
}

function checkJsonLd(
	html: string,
	relHtml: string,
	isHome: boolean,
	errors: string[],
): void {
	const match = html.match(
		/<script\b[^>]*type=["']application\/ld\+json["'][^>]*>([\s\S]*?)<\/script>/i,
	);
	if (!match) {
		errors.push(`${relHtml}: missing <script type="application/ld+json">`);
		return;
	}

	let parsed: unknown;
	try {
		parsed = JSON.parse(match[1]);
	} catch (err) {
		errors.push(`${relHtml}: invalid JSON-LD (${String(err)})`);
		return;
	}

	const graph =
		parsed && typeof parsed === "object" && "@graph" in parsed
			? (parsed as { "@graph"?: unknown })["@graph"]
			: undefined;
	if (!Array.isArray(graph)) {
		errors.push(`${relHtml}: JSON-LD missing @graph array`);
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
	const expectedTypes = isHome
		? [
				"Organization",
				"WebSite",
				"SoftwareApplication",
				"SoftwareSourceCode",
				"TechArticle",
				"FAQPage",
			]
		: ["TechArticle", "BreadcrumbList"];
	for (const expectedType of expectedTypes) {
		if (!types.has(expectedType)) {
			errors.push(`${relHtml}: JSON-LD @graph missing ${expectedType}`);
		}
	}
}

function checkRobotsAndRedirects(distDir: string, errors: string[]): void {
	const robotsPath = path.join(distDir, "robots.txt");
	if (isNonEmptyFile(robotsPath)) {
		const robotsText = readFileSync(robotsPath, "utf8");
		for (const required of [
			"User-agent: *",
			"Content-Signal: search=yes, ai-input=yes, ai-train=yes",
			"Allow: /",
			"Disallow: /pagefind/",
			"Sitemap: https://docs.zyncbase.dev/sitemap-index.xml",
		]) {
			if (!robotsText.includes(required)) {
				errors.push(`dist/robots.txt: missing required line "${required}"`);
			}
		}
	}

	const redirectsPath = path.join(distDir, "_redirects");
	if (isNonEmptyFile(redirectsPath)) {
		const redirectsText = readFileSync(redirectsPath, "utf8");
		if (!redirectsText.includes("/sitemap.xml /sitemap-index.xml 301")) {
			errors.push(
				'dist/_redirects: missing "/sitemap.xml /sitemap-index.xml 301"',
			);
		}
	}
}

function checkHeadersFile(
	distDir: string,
	docItems: string[],
	errors: string[],
): void {
	const headersPath = path.join(distDir, "_headers");
	if (!isNonEmptyFile(headersPath)) return;

	const headersText = readFileSync(headersPath, "utf8");
	const ruleCount = headersText
		.split(/\r?\n/)
		.filter((line) => line.startsWith("/")).length;
	if (ruleCount > 100) {
		errors.push(
			`dist/_headers: ${ruleCount} path rules exceeds Cloudflare Workers Assets limit of 100`,
		);
	}

	for (const docRelPath of docItems) {
		const canonical = pageUrlForDoc(docRelPath).href;
		const expectedLine = `Link: <${canonical}>; rel="canonical"`;
		if (!headersText.includes(`/${docRelPath}`)) {
			errors.push(`dist/_headers: missing path rule for /${docRelPath}`);
		}
		if (!headersText.includes(expectedLine)) {
			errors.push(
				`dist/_headers: missing canonical Link header for /${docRelPath} (${expectedLine})`,
			);
		}
	}
}

function checkSitemap(
	siteDir: string,
	distDir: string,
	docItems: string[],
	errors: string[],
): void {
	const indexPath = path.join(distDir, "sitemap-index.xml");
	if (isNonEmptyFile(indexPath)) {
		const indexXml = readFileSync(indexPath, "utf8");
		if (!indexXml.includes("https://docs.zyncbase.dev/sitemap-0.xml")) {
			errors.push(
				"dist/sitemap-index.xml: missing reference to https://docs.zyncbase.dev/sitemap-0.xml",
			);
		}
	}

	const sitemapPath = path.join(distDir, "sitemap-0.xml");
	if (!isNonEmptyFile(sitemapPath)) return;
	const sitemapXml = readFileSync(sitemapPath, "utf8");

	const metaPath = path.join(siteDir, "src/assets/site-meta.json");
	const lastModByDoc = isNonEmptyFile(metaPath)
		? ((
				JSON.parse(readFileSync(metaPath, "utf8")) as {
					lastModByDoc?: Record<string, string>;
				}
			).lastModByDoc ?? {})
		: {};
	for (const docRelPath of docItems) {
		const canonical = pageUrlForDoc(docRelPath).href;
		const entryPattern = new RegExp(
			`<url><loc>${canonical.replace(/[.*+?^${}()|[\]\\]/g, "\\$&")}</loc>(<lastmod>[^<]+</lastmod>)?</url>`,
		);
		const match = sitemapXml.match(entryPattern);
		if (!match) {
			errors.push(`dist/sitemap-0.xml: missing URL entry for ${canonical}`);
		} else if (lastModByDoc[docRelPath] && !match[1]) {
			errors.push(`dist/sitemap-0.xml: missing <lastmod> for ${canonical}`);
		}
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

function checkArchitectureDiagram(
	pageHtml: Map<string, PageEntry>,
	distDir: string,
	errors: string[],
): void {
	const indexEntry = pageHtml.get(path.join(distDir, "index.html"));
	if (!indexEntry) return;

	if (
		indexEntry.html.includes('data-language="mermaid"') ||
		/<pre\b[^>]*class="[^"]*\bmermaid\b/i.test(indexEntry.html)
	) {
		errors.push(
			"dist/index.html: expected brand architecture SVGs instead of Mermaid block",
		);
	}
	for (const expectedSrc of [
		"/architecture-on-dark.svg",
		"/architecture-on-light.svg",
	]) {
		if (!indexEntry.dom.imgSrcs.includes(expectedSrc)) {
			errors.push(`dist/index.html: missing architecture SVG ${expectedSrc}`);
		}
	}

	const rawIndexMd = path.join(distDir, "index.md");
	if (isNonEmptyFile(rawIndexMd)) {
		const rawMd = readFileSync(rawIndexMd, "utf8");
		if (!rawMd.includes("```mermaid")) {
			errors.push(
				"dist/index.md: expected raw Markdown mirror to retain Mermaid block",
			);
		}
	}
}

const REQUIRED_EXTERNAL_DEMO_ORIGINS = [
	"https://verso.zyncbase.dev",
	"https://quorum.zyncbase.dev",
	"https://annex.zyncbase.dev",
];

function hasExternalRel(rel: string | null): boolean {
	const relTokens = new Set(
		(rel ?? "").toLowerCase().split(/\s+/).filter(Boolean),
	);
	return relTokens.has("noopener") && relTokens.has("noreferrer");
}

function checkContentAnchor(
	anchor: ContentAnchor,
	relHtml: string,
	seenDemoOrigins: Set<string>,
	errors: string[],
): number {
	const { href, target, rel } = anchor;
	if (!href) return 0;

	if (!/^https?:\/\//i.test(href)) {
		if ((href.startsWith("/") || href.startsWith("#")) && target === "_blank") {
			errors.push(
				`${relHtml}: internal link must not use target="_blank" (${href})`,
			);
		}
		return 0;
	}

	let parsed: URL;
	try {
		parsed = new URL(href);
	} catch {
		return 0;
	}

	if (parsed.origin === DOCS_ORIGIN) {
		if (target === "_blank") {
			errors.push(
				`${relHtml}: internal docs.zyncbase.dev link must not use target="_blank" (${href})`,
			);
		}
		return 0;
	}

	if (target !== "_blank") {
		errors.push(`${relHtml}: external link missing target="_blank" (${href})`);
	}
	if (!hasExternalRel(rel)) {
		errors.push(
			`${relHtml}: external link missing rel="noopener noreferrer" (${href})`,
		);
	}
	if (REQUIRED_EXTERNAL_DEMO_ORIGINS.includes(parsed.origin)) {
		seenDemoOrigins.add(parsed.origin);
	}
	return 1;
}

function checkExternalLinkTargets(
	pageHtml: Map<string, PageEntry>,
	distDir: string,
	errors: string[],
): number {
	let externalCount = 0;
	const seenDemoOrigins = new Set<string>();

	for (const [htmlAbs, entry] of pageHtml) {
		const relHtml = path.relative(distDir, htmlAbs);
		for (const anchor of entry.dom.contentAnchors) {
			externalCount += checkContentAnchor(
				anchor,
				relHtml,
				seenDemoOrigins,
				errors,
			);
		}
	}

	for (const demoOrigin of REQUIRED_EXTERNAL_DEMO_ORIGINS) {
		if (!seenDemoOrigins.has(demoOrigin)) {
			errors.push(
				`Expected at least one verified external demo link for ${demoOrigin} with target="_blank"`,
			);
		}
	}

	return externalCount;
}

function main(): void {
	const siteDir = path.resolve(
		path.dirname(fileURLToPath(import.meta.url)),
		"..",
	);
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
	checkRobotsAndRedirects(distDir, errors);
	checkHeadersFile(distDir, docItems, errors);
	checkSitemap(siteDir, distDir, docItems, errors);
	check404Page(distDir, errors);

	const { pageHtml, idsByHtmlFile } = collectPages(distDir, docItems, errors);
	let totalAsides = 0;
	for (const [htmlAbs, entry] of pageHtml) {
		totalAsides += verifyPage(distDir, htmlAbs, entry, idsByHtmlFile, errors);
	}

	if (totalAsides < 17) {
		errors.push(
			`Expected at least 17 Starlight <aside> alerts across docs, found ${totalAsides}`,
		);
	}

	checkArchitectureDiagram(pageHtml, distDir, errors);
	const externalLinks = checkExternalLinkTargets(pageHtml, distDir, errors);

	if (errors.length > 0) {
		console.error(errors.join("\n"));
		process.exitCode = 1;
		return;
	}

	console.log(
		`Verified ${docItems.length} doc pages, ${totalAsides} asides, ${externalLinks} external target="_blank" links, SEO/AEO metadata (robots.txt, sitemap, JSON-LD, headers, 404), llms.txt, raw .md mirrors, internal anchors, and architecture SVGs.`,
	);
}

main();
