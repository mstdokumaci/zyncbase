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

const SITE_ORIGIN = "https://zyncbase.dev";
const scriptPath = fileURLToPath(import.meta.url);
const scriptDir = path.dirname(scriptPath);

interface SiteMeta {
	softwareVersion: string;
	lastMod: string;
}

const BRAND_FILES = [
	"favicon.svg",
	"favicon.ico",
	"favicon-32.png",
	"social-preview.png",
	"lockup-on-dark.svg",
	"lockup-on-light.svg",
	"mark-on-dark.svg",
	"mark-on-light.svg",
	"stack-collapse-on-dark.svg",
	"stack-collapse-on-light.svg",
	"architecture-on-dark.svg",
	"architecture-on-light.svg",
];

function copyChecked(src: string, dest: string): void {
	if (!existsSync(src)) {
		throw new Error(`Missing required source file: ${src}`);
	}
	mkdirSync(path.dirname(dest), { recursive: true });
	cpSync(src, dest);
}

function readSoftwareVersion(repoRoot: string): string {
	const pkgPath = path.join(repoRoot, "packages/zyncbase/package.json");
	const pkg = JSON.parse(readFileSync(pkgPath, "utf8")) as { version?: string };
	if (typeof pkg.version !== "string" || !pkg.version.trim()) {
		throw new Error(`Missing version in ${pkgPath}`);
	}
	return pkg.version.trim();
}

function readLastMod(repoRoot: string): string {
	try {
		const out = execFileSync("git", ["log", "-1", "--format=%cI"], {
			cwd: repoRoot,
			encoding: "utf8",
		}).trim();
		if (out) return out;
	} catch {
		// Fall back to current UTC date when git history is unavailable.
	}
	return new Date().toISOString();
}

function buildSitemapXml(lastMod: string): string {
	return [
		'<?xml version="1.0" encoding="UTF-8"?>',
		'<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">',
		`  <url><loc>${SITE_ORIGIN}/</loc><lastmod>${lastMod}</lastmod></url>`,
		"</urlset>",
		"",
	].join("\n");
}

/**
 * Syncs canonical brand assets, static headers/robots, sitemap.xml, and
 * version metadata into gitignored site/web build inputs.
 */
export function syncSite(): void {
	const siteDir = path.resolve(scriptDir, "..");
	const repoRoot = path.resolve(siteDir, "../..");
	const brandDir = path.join(repoRoot, "assets/brand");
	const staticDir = path.join(siteDir, "static");
	const assetsDir = path.join(siteDir, "src/assets");
	const publicDir = path.join(siteDir, "public");

	for (const generatedDir of [assetsDir, publicDir]) {
		rmSync(generatedDir, { recursive: true, force: true });
		mkdirSync(generatedDir, { recursive: true });
	}

	for (const file of BRAND_FILES) {
		copyChecked(path.join(brandDir, file), path.join(publicDir, file));
	}

	for (const file of ["_headers", "_redirects", "robots.txt"]) {
		copyChecked(path.join(staticDir, file), path.join(publicDir, file));
	}

	const lastMod = readLastMod(repoRoot);
	const siteMeta: SiteMeta = {
		softwareVersion: readSoftwareVersion(repoRoot),
		lastMod,
	};

	writeFileSync(
		path.join(assetsDir, "site-meta.json"),
		`${JSON.stringify(siteMeta, null, 2)}\n`,
		"utf8",
	);
	writeFileSync(
		path.join(publicDir, "sitemap.xml"),
		buildSitemapXml(lastMod),
		"utf8",
	);
}

const invokedPath = process.argv[1] ? path.resolve(process.argv[1]) : "";
if (invokedPath === scriptPath) {
	syncSite();
}
