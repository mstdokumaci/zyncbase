import {
	defineRouteMiddleware,
	type StarlightRouteData,
} from "@astrojs/starlight/route-data";
import siteMeta from "./assets/site-meta.json";

const DOCS_ORIGIN = "https://docs.zyncbase.dev";
const GITHUB_EDIT_BASE =
	"https://github.com/mstdokumaci/zyncbase/edit/main/docs/";
const HOME_TITLE = "ZyncBase — Self-Hosted Realtime Database in Zig & SQLite";
const SOCIAL_IMAGE_URL = `${DOCS_ORIGIN}/social-preview.png`;
const DEFAULT_DESCRIPTION =
	"One ~7 MB Zig binary, one SQLite WAL file, and every realtime primitive your app needs — Store, Presence, Actions, and Yjs over one WebSocket.";
const ORG_ID = `${DOCS_ORIGIN}/#organization`;
const WEBSITE_ID = `${DOCS_ORIGIN}/#website`;
const SOFTWARE_ID = `${DOCS_ORIGIN}/#software`;

type SidebarEntry = StarlightRouteData["sidebar"][number];
type HeadEntry = StarlightRouteData["head"][number];

function normalizeLlmsSidebarHref(entries: SidebarEntry[]): void {
	for (const entryItem of entries) {
		if (entryItem.type === "group") {
			normalizeLlmsSidebarHref(entryItem.entries);
		} else if (entryItem.href === "/llms.txt/") {
			entryItem.href = "/llms.txt";
		}
	}
}

function setMetaProperty(
	head: HeadEntry[],
	property: string,
	content: string,
): void {
	const existing = head.find(
		(item) => item.tag === "meta" && item.attrs?.property === property,
	);
	if (existing?.attrs) {
		existing.attrs.content = content;
		return;
	}
	head.push({ tag: "meta", attrs: { property, content } });
}

function setTitle(head: HeadEntry[], content: string): void {
	const existing = head.find((item) => item.tag === "title");
	if (existing) {
		existing.content = content;
		return;
	}
	head.push({ tag: "title", content });
}

function strip404IndexingTags(head: HeadEntry[]): HeadEntry[] {
	const filtered = head.filter((item) => {
		if (item.tag === "link" && item.attrs?.rel === "canonical") return false;
		if (item.tag === "meta" && item.attrs?.property === "og:url") return false;
		return true;
	});
	filtered.push({
		tag: "meta",
		attrs: { name: "robots", content: "noindex, nofollow" },
	});
	return filtered;
}

function serializeJsonLd(data: Record<string, unknown>): string {
	return JSON.stringify(data).replace(/</g, "\\u003c");
}

function buildHomeGraph(
	canonicalUrl: string,
	headline: string,
	description: string,
	dateModified: string | undefined,
): Record<string, unknown>[] {
	const graph: Record<string, unknown>[] = [
		{
			"@type": "Organization",
			"@id": ORG_ID,
			name: "ZyncBase",
			url: `${DOCS_ORIGIN}/`,
			sameAs: ["https://github.com/mstdokumaci/zyncbase"],
		},
		{
			"@type": "WebSite",
			"@id": WEBSITE_ID,
			name: "ZyncBase",
			alternateName: "ZyncBase Documentation",
			url: `${DOCS_ORIGIN}/`,
			description,
			inLanguage: "en",
			publisher: { "@id": ORG_ID },
		},
		{
			"@type": ["SoftwareApplication", "SoftwareSourceCode"],
			"@id": SOFTWARE_ID,
			name: "ZyncBase",
			applicationCategory: "DeveloperApplication",
			applicationSubCategory: "Realtime Database Server",
			operatingSystem: "Linux, macOS",
			softwareVersion: siteMeta.softwareVersion,
			url: `${DOCS_ORIGIN}/`,
			codeRepository: "https://github.com/mstdokumaci/zyncbase",
			downloadUrl: "https://www.npmjs.com/package/zyncbase",
			license: "https://github.com/mstdokumaci/zyncbase/blob/main/LICENSE",
			programmingLanguage: ["Zig", "TypeScript"],
			description: DEFAULT_DESCRIPTION,
			offers: {
				"@type": "Offer",
				price: "0",
				priceCurrency: "USD",
			},
			sameAs: [
				"https://github.com/mstdokumaci/zyncbase",
				"https://www.npmjs.com/package/zyncbase",
			],
			softwareAddOn: [
				{
					"@type": "SoftwareApplication",
					name: "@zyncbase/client",
					applicationCategory: "DeveloperApplication",
					url: "https://www.npmjs.com/package/@zyncbase/client",
				},
				{
					"@type": "SoftwareApplication",
					name: "@zyncbase/backend",
					applicationCategory: "DeveloperApplication",
					url: "https://www.npmjs.com/package/@zyncbase/backend",
				},
				{
					"@type": "SoftwareApplication",
					name: "@zyncbase/testing",
					applicationCategory: "DeveloperApplication",
					url: "https://www.npmjs.com/package/@zyncbase/testing",
				},
			],
			featureList: [
				"Server-filtered live queries over SQLite WAL",
				"60fps ephemeral user and shared presence",
				"Schema-validated backend action workers and async streams",
				"Yjs CRDT collaboration with ProseMirror/Tiptap awareness",
				"Single MessagePack WebSocket connection",
				"Declarative JSON schema and fail-closed authorization",
			],
		},
		{
			"@type": "TechArticle",
			"@id": `${DOCS_ORIGIN}/#article`,
			headline,
			description,
			url: canonicalUrl,
			image: SOCIAL_IMAGE_URL,
			inLanguage: "en",
			...(dateModified ? { dateModified } : {}),
			isPartOf: { "@id": WEBSITE_ID },
			about: { "@id": SOFTWARE_ID },
		},
	];

	if (siteMeta.homeFaq.length > 0) {
		graph.push({
			"@type": "FAQPage",
			mainEntity: siteMeta.homeFaq.map((item) => ({
				"@type": "Question",
				name: item.question,
				acceptedAnswer: {
					"@type": "Answer",
					text: item.answer,
				},
			})),
		});
	}

	return graph;
}

function buildSubpageGraph(
	canonicalUrl: string,
	title: string,
	description: string,
	articleSection: string | undefined,
	dateModified: string | undefined,
): Record<string, unknown>[] {
	return [
		{
			"@type": "TechArticle",
			headline: title,
			description,
			url: canonicalUrl,
			mainEntityOfPage: canonicalUrl,
			image: SOCIAL_IMAGE_URL,
			...(articleSection ? { articleSection } : {}),
			inLanguage: "en",
			...(dateModified ? { dateModified } : {}),
			isPartOf: { "@id": WEBSITE_ID },
			about: { "@id": SOFTWARE_ID },
			author: {
				"@type": "Organization",
				"@id": ORG_ID,
				name: "ZyncBase",
				url: `${DOCS_ORIGIN}/`,
			},
		},
		{
			"@type": "BreadcrumbList",
			itemListElement: [
				{
					"@type": "ListItem",
					position: 1,
					name: "ZyncBase Docs",
					item: `${DOCS_ORIGIN}/`,
				},
				{
					"@type": "ListItem",
					position: 2,
					name: title,
					item: canonicalUrl,
				},
			],
		},
	];
}

function pushCommonDocHead(
	head: HeadEntry[],
	relPath: string,
	pageTitle: string,
	pageDescription: string,
	isHome: boolean,
): void {
	head.push({
		tag: "meta",
		attrs: {
			name: "robots",
			content:
				"index, follow, max-snippet:-1, max-image-preview:large, max-video-preview:-1",
		},
	});
	head.push({
		tag: "meta",
		attrs: { name: "twitter:title", content: pageTitle },
	});
	head.push({
		tag: "meta",
		attrs: { name: "twitter:description", content: pageDescription },
	});
	head.push({
		tag: "link",
		attrs: {
			rel: "alternate",
			type: "text/markdown",
			href: `/${relPath}`,
			title: "Markdown source",
		},
	});
	if (isHome) {
		head.push({
			tag: "link",
			attrs: {
				rel: "alternate",
				type: "text/plain",
				href: "/llms.txt",
				title: "LLMs documentation index",
			},
		});
	}
}

/**
 * Maps Starlight pages back to their canonical `docs/<relPath>` source on GitHub,
 * normalizes `/llms.txt` without a trailing slash, prevents 404 indexing, advertises
 * raw Markdown and `llms.txt` alternates, and injects Schema.org JSON-LD metadata.
 */
export const onRequest = defineRouteMiddleware((context) => {
	const route = (context.locals as { starlightRoute: StarlightRouteData })
		.starlightRoute;
	normalizeLlmsSidebarHref(route.sidebar);

	const { id, entry } = route;
	if (!entry) return;
	if (id === "404") {
		route.head = strip404IndexingTags(route.head);
		return;
	}

	const isHome = id === "" || id === "index";
	const relPath = isHome ? "index.md" : `${id}.md`;
	const canonicalUrl = isHome ? `${DOCS_ORIGIN}/` : `${DOCS_ORIGIN}/${id}/`;
	const pageTitle = isHome ? HOME_TITLE : entry.data.title;
	const pageDescription = entry.data.description ?? DEFAULT_DESCRIPTION;
	const lastModMap = siteMeta.lastModByDoc as Record<string, string>;
	const sectionMap = siteMeta.sectionByDoc as Record<string, string>;
	const dateModified = lastModMap[relPath];

	route.editUrl = new URL(relPath, GITHUB_EDIT_BASE);
	if (isHome) {
		setTitle(route.head, HOME_TITLE);
		setMetaProperty(route.head, "og:title", HOME_TITLE);
		setMetaProperty(route.head, "og:type", "website");
	}

	pushCommonDocHead(route.head, relPath, pageTitle, pageDescription, isHome);

	const graph = isHome
		? buildHomeGraph(canonicalUrl, pageTitle, pageDescription, dateModified)
		: buildSubpageGraph(
				canonicalUrl,
				pageTitle,
				pageDescription,
				sectionMap[relPath],
				dateModified,
			);
	route.head.push({
		tag: "script",
		attrs: { type: "application/ld+json" },
		content: serializeJsonLd({
			"@context": "https://schema.org",
			"@graph": graph,
		}),
	});

	if (route.pagination.next?.href === "/llms.txt/") {
		route.pagination.next = undefined;
	}
});
