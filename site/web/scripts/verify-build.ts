import { existsSync, readFileSync, statSync } from "node:fs";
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
