import { readFileSync, writeFileSync } from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

const DOCS_ORIGIN = "https://docs.zyncbase.dev";

interface SiteMeta {
	lastModByDoc: Record<string, string>;
}

function docRelPathForUrl(loc: string): string | null {
	let parsed: URL;
	try {
		parsed = new URL(loc);
	} catch {
		return null;
	}
	if (parsed.origin !== DOCS_ORIGIN) return null;
	if (parsed.pathname === "/") return "index.md";
	const slug = parsed.pathname.replace(/^\/+|\/+$/g, "");
	return slug ? `${slug}.md` : "index.md";
}

function main(): void {
	const siteDir = path.resolve(
		path.dirname(fileURLToPath(import.meta.url)),
		"..",
	);
	const metaPath = path.join(siteDir, "src/assets/site-meta.json");
	const distDir = path.join(siteDir, "dist");
	const sitemapPath = path.join(distDir, "sitemap-0.xml");
	const sitemapIndexPath = path.join(distDir, "sitemap-index.xml");

	const siteMeta = JSON.parse(readFileSync(metaPath, "utf8")) as SiteMeta;
	const lastModByDoc = siteMeta.lastModByDoc ?? {};
	const allDates = Object.values(lastModByDoc);
	if (allDates.length === 0) {
		console.log(
			"No git lastmod dates available; skipping sitemap enhancement.",
		);
		return;
	}

	const sitemapXml = readFileSync(sitemapPath, "utf8");
	let updatedCount = 0;
	let latestMs = -1;
	let latestIso = "";

	const enhancedSitemap = sitemapXml.replace(
		/<url><loc>([^<]+)<\/loc>(?:<lastmod>[^<]+<\/lastmod>)?<\/url>/g,
		(match, loc: string) => {
			const docRelPath = docRelPathForUrl(loc);
			const isoDate = docRelPath ? lastModByDoc[docRelPath] : undefined;
			if (!isoDate) return match;
			updatedCount += 1;
			const ms = Date.parse(isoDate);
			if (!Number.isNaN(ms) && ms > latestMs) {
				latestMs = ms;
				latestIso = isoDate;
			}
			return `<url><loc>${loc}</loc><lastmod>${isoDate}</lastmod></url>`;
		},
	);
	writeFileSync(sitemapPath, enhancedSitemap, "utf8");

	if (latestIso) {
		const indexXml = readFileSync(sitemapIndexPath, "utf8");
		const enhancedIndex = indexXml.replace(
			/<sitemap><loc>([^<]+)<\/loc>(?:<lastmod>[^<]+<\/lastmod>)?<\/sitemap>/g,
			`<sitemap><loc>$1</loc><lastmod>${latestIso}</lastmod></sitemap>`,
		);
		writeFileSync(sitemapIndexPath, enhancedIndex, "utf8");
	}

	console.log(`Enhanced sitemap with ${updatedCount} <lastmod> entries.`);
}

main();
