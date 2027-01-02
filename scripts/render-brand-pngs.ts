#!/usr/bin/env bun
/**
 * Renders brand PNGs in assets/brand/ with headless Chrome/Chromium/Edge.
 * Uses each SVG's own system font fallbacks — no package install required.
 * Usage: bun run render:brand-pngs (set CHROME_BIN to override browser).
 */

import { spawnSync } from "node:child_process";
import { existsSync, mkdtempSync, renameSync, rmSync, statSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import { pathToFileURL } from "node:url";

const ROOT = path.resolve(import.meta.dir, "..");
const BRAND_DIR = path.join(ROOT, "assets/brand");
const TIMEOUT_MS = 20_000;

interface ShotSpec {
	svg: string;
	out: string;
	width: number;
	height: number;
	/** Hex without # — passed to --default-background-color as RRGGBBAA. */
	background: string;
	scale: number;
}

const SHOTS: ShotSpec[] = [
	{
		svg: "social-preview.svg",
		out: "social-preview.png",
		width: 1280,
		height: 640,
		background: "15181C",
		scale: 1,
	},
	{
		svg: "stack-collapse-on-dark.svg",
		out: "stack-collapse-on-dark.png",
		width: 920,
		height: 320,
		background: "15181C",
		scale: 2,
	},
	{
		svg: "stack-collapse-on-light.svg",
		out: "stack-collapse-on-light.png",
		width: 920,
		height: 320,
		background: "ECEFF4",
		scale: 2,
	},
	{
		svg: "architecture-on-dark.svg",
		out: "architecture-on-dark.png",
		width: 920,
		height: 420,
		background: "15181C",
		scale: 2,
	},
	{
		svg: "architecture-on-light.svg",
		out: "architecture-on-light.png",
		width: 920,
		height: 420,
		background: "ECEFF4",
		scale: 2,
	},
];

function findBrowser(): string {
	const fromEnv = process.env.CHROME_BIN ?? process.env.EDGE_BIN;
	if (fromEnv && existsSync(fromEnv)) return fromEnv;

	const appPaths = [
		"/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
		"/Applications/Chromium.app/Contents/MacOS/Chromium",
		"/Applications/Microsoft Edge.app/Contents/MacOS/Microsoft Edge",
		"/Applications/Brave Browser.app/Contents/MacOS/Brave Browser",
	];
	for (const p of appPaths) {
		if (existsSync(p)) return p;
	}

	for (const bin of [
		"google-chrome",
		"chromium",
		"chromium-browser",
		"microsoft-edge",
	]) {
		const r = spawnSync("which", [bin], { encoding: "utf8" });
		const found = (r.stdout ?? "").trim();
		if (r.status === 0 && found) return found;
	}

	throw new Error("No Chrome/Chromium/Edge found. Set CHROME_BIN to its path.");
}

const browser = findBrowser();
const profileDir = mkdtempSync(path.join(tmpdir(), "zb-brand-render-"));

try {
	for (const shot of SHOTS) {
		const outPath = path.join(BRAND_DIR, shot.out);
		const tmpOut = `${outPath}.${process.pid}.tmp.png`;
		const svgPath = path.join(BRAND_DIR, shot.svg);
		try {
			const res = spawnSync(
				browser,
				[
					"--headless",
					"--disable-gpu",
					"--no-first-run",
					"--hide-scrollbars",
					`--user-data-dir=${profileDir}`,
					`--window-size=${shot.width},${shot.height}`,
					`--force-device-scale-factor=${shot.scale}`,
					`--default-background-color=${shot.background}FF`,
					"--virtual-time-budget=2000",
					`--screenshot=${tmpOut}`,
					pathToFileURL(svgPath).href,
				],
				{
					timeout: TIMEOUT_MS,
					killSignal: "SIGKILL",
					stdio: "ignore",
				},
			);
			if (res.error) throw res.error;
			if (res.status !== 0) {
				throw new Error(`Render failed for ${shot.svg} (exit ${res.status})`);
			}
			if (!existsSync(tmpOut) || statSync(tmpOut).size === 0) {
				throw new Error(`Render produced no PNG for ${shot.svg}`);
			}
			renameSync(tmpOut, outPath);
		} finally {
			rmSync(tmpOut, { force: true });
		}
		console.log(`Rendered ${shot.out}`);
	}
} finally {
	rmSync(profileDir, { recursive: true, force: true });
}
