import { readFileSync } from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { unified } from "@astrojs/markdown-remark";
import starlight from "@astrojs/starlight";
import { defineConfig } from "astro/config";
import starlightGithubAlerts from "starlight-github-alerts";
import starlightImageZoom from "starlight-image-zoom";
import { syncDocs } from "./scripts/prepare-docs.ts";
import { remarkArchitectureDiagram } from "./src/plugins/remark-architecture-diagram.ts";
import { remarkExternalLinks } from "./src/plugins/remark-external-links.ts";
import { remarkRelativeMdLinks } from "./src/plugins/remark-relative-md-links.ts";
import { remarkStripLeadingH1 } from "./src/plugins/remark-strip-leading-h1.ts";

const siteDir = path.dirname(fileURLToPath(import.meta.url));
const repoRoot = path.resolve(siteDir, "../..");
const docsDir = path.join(repoRoot, "docs");
const brandDir = path.join(repoRoot, "assets/brand");
const contentDocsDir = path.join(siteDir, "src/content/docs");

const nav = JSON.parse(readFileSync(path.join(docsDir, "nav.json"), "utf8"));

const sidebar = [
	...nav.sections.map((section) => ({
		label: section.title,
		items: section.items.map((relPath) =>
			relPath === "index.md"
				? { label: "Overview", link: "/" }
				: { slug: relPath.slice(0, -".md".length) },
		),
	})),
	{
		label: "AI & LLMs",
		items: [{ label: "llms.txt", link: "/llms.txt" }],
	},
];

function watchRootDocs() {
	const navPath = path.join(docsDir, "nav.json");
	return {
		name: "zyncbase-watch-root-docs",
		/** @param {{ watcher: { add: (paths: string[]) => void; on: (event: string, listener: (filePath: string) => void) => void }; restart: () => Promise<void> }} server */
		configureServer(server) {
			server.watcher.add([docsDir, brandDir]);
			/** @param {string} changedPath */
			const onFsChange = (changedPath) => {
				const abs = path.resolve(changedPath);
				if (
					abs.startsWith(`${docsDir}${path.sep}`) ||
					abs.startsWith(`${brandDir}${path.sep}`)
				) {
					syncDocs();
					if (abs === navPath) {
						void server.restart();
					}
				}
			};
			server.watcher.on("add", onFsChange);
			server.watcher.on("change", onFsChange);
			server.watcher.on("unlink", onFsChange);
		},
	};
}

export default defineConfig({
	site: "https://docs.zyncbase.dev",
	trailingSlash: "always",
	markdown: {
		processor: unified({
			remarkPlugins: [
				remarkStripLeadingH1,
				[remarkArchitectureDiagram, contentDocsDir],
				[remarkRelativeMdLinks, contentDocsDir],
				remarkExternalLinks,
			],
		}),
	},
	integrations: [
		starlight({
			title: "ZyncBase",
			description:
				"The self-hosted backend for live, collaborative web apps: Convex-style reactive queries and typed backend RPCs, plus Liveblocks-grade 60fps presence and Hocuspocus-style Yjs documents on one ~7 MB Zig server and SQLite WAL.",
			logo: {
				dark: "./src/assets/lockup-on-dark.svg",
				light: "./src/assets/lockup-on-light.svg",
				alt: "ZyncBase",
				replacesTitle: true,
			},
			favicon: "/favicon.svg",
			head: [
				{
					tag: "link",
					attrs: { rel: "icon", href: "/favicon.ico", sizes: "any" },
				},
				{
					tag: "meta",
					attrs: {
						property: "og:image",
						content: "https://docs.zyncbase.dev/social-preview.png",
					},
				},
				{
					tag: "meta",
					attrs: { property: "og:image:width", content: "1280" },
				},
				{
					tag: "meta",
					attrs: { property: "og:image:height", content: "640" },
				},
				{
					tag: "meta",
					attrs: { property: "og:image:type", content: "image/png" },
				},
				{
					tag: "meta",
					attrs: {
						property: "og:image:alt",
						content:
							"ZyncBase — Self-hosted realtime database in one ~7 MB Zig server and SQLite WAL",
					},
				},
				{
					tag: "meta",
					attrs: { name: "twitter:card", content: "summary_large_image" },
				},
				{
					tag: "meta",
					attrs: {
						name: "twitter:image",
						content: "https://docs.zyncbase.dev/social-preview.png",
					},
				},
				{
					tag: "meta",
					attrs: {
						name: "twitter:image:alt",
						content:
							"ZyncBase — Self-hosted realtime database in one ~7 MB Zig server and SQLite WAL",
					},
				},
			],
			social: [
				{
					icon: "github",
					label: "GitHub",
					href: "https://github.com/mstdokumaci/zyncbase",
				},
			],
			customCss: ["./src/styles/custom.css"],
			routeMiddleware: "./src/routeData.ts",
			plugins: [
				starlightGithubAlerts(),
				starlightImageZoom({ showCaptions: false }),
			],
			expressiveCode: {
				shiki: {
					langAlias: { cron: "text" },
				},
			},
			sidebar,
		}),
	],
	vite: {
		plugins: [watchRootDocs()],
	},
});
