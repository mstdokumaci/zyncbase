#!/usr/bin/env bun
/**
 * Renders brand PNGs from canonical SVGs in assets/brand/ with bundled fonts.
 * Usage: bun scripts/render-brand-pngs.ts (override browser via CHROME_BIN).
 */

import { existsSync, mkdtempSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";

const ROOT = path.resolve(import.meta.dir, "..");
const BRAND_DIR = path.join(ROOT, "assets/brand");
const WEB_MODULES = path.join(ROOT, "site/web/node_modules");

interface ShotSpec {
	svg: string;
	out: string;
	width: number;
	height: number;
	background: string;
	dpr: number;
}

const SHOTS: ShotSpec[] = [
	{
		svg: "social-preview.svg",
		out: "social-preview.png",
		width: 1280,
		height: 640,
		background: "#15181C",
		dpr: 1,
	},
	{
		svg: "stack-collapse-on-dark.svg",
		out: "stack-collapse-on-dark.png",
		width: 920,
		height: 320,
		background: "#15181C",
		dpr: 2,
	},
	{
		svg: "stack-collapse-on-light.svg",
		out: "stack-collapse-on-light.png",
		width: 920,
		height: 320,
		background: "#ECEFF4",
		dpr: 2,
	},
	{
		svg: "architecture-on-dark.svg",
		out: "architecture-on-dark.png",
		width: 920,
		height: 420,
		background: "#15181C",
		dpr: 2,
	},
	{
		svg: "architecture-on-light.svg",
		out: "architecture-on-light.png",
		width: 920,
		height: 420,
		background: "#ECEFF4",
		dpr: 2,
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
		const r = Bun.spawnSync(["which", bin], {
			stdout: "pipe",
			stderr: "ignore",
		});
		const found = r.stdout.toString().trim();
		if (r.exitCode === 0 && found) return found;
	}

	throw new Error(
		"No Chrome/Chromium/Edge found. Set CHROME_BIN to a browser binary.",
	);
}

function buildFontCss(): string {
	const specs: Array<[string, string]> = [
		["@fontsource/ibm-plex-sans", "400.css"],
		["@fontsource/ibm-plex-sans", "500.css"],
		["@fontsource/ibm-plex-sans", "600.css"],
		["@fontsource/ibm-plex-sans-condensed", "700.css"],
		["@fontsource-variable/jetbrains-mono", "index.css"],
	];
	const blocks: string[] = [];
	for (const [pkg, file] of specs) {
		const cssPath = path.join(WEB_MODULES, pkg, file);
		const css = readFileSync(cssPath, "utf8");
		const latinBlocks =
			css.match(/\/\*\s*latin\s*\*\/\s*@font-face\s*\{[^}]+\}/g) ?? [];
		const chosen = latinBlocks.length > 0 ? latinBlocks : [css];
		for (const block of chosen) {
			blocks.push(
				block.replace(/url\(([^)]+)\)/g, (_m, raw: string) => {
					const rel = raw.replace(/['"]/g, "").replace(/^\.\//, "");
					const fontPath = path.join(path.dirname(cssPath), rel);
					const b64 = readFileSync(fontPath).toString("base64");
					return `url(data:font/woff2;base64,${b64})`;
				}),
			);
		}
	}
	return blocks.join("\n");
}

function buildHtml(svg: string, fontsCss: string, bg: string): string {
	return `<!doctype html><html><head><meta charset="utf-8"><style>${fontsCss}
html,body{margin:0;padding:0;overflow:hidden;background:${bg};}
#stage{width:100vw;height:100vh;background:${bg};}
#stage>svg{display:block;width:100%;height:100%;}
</style></head><body><div id="stage">${svg}</div></body></html>`;
}

interface CdpReply {
	id?: number;
	method?: string;
	result?: Record<string, unknown>;
	error?: { message: string };
}

class CdpClient {
	private nextId = 0;
	private pending = new Map<
		number,
		{ resolve: (r: CdpReply) => void; reject: (e: Error) => void }
	>();
	readonly ws: WebSocket;

	constructor(url: string) {
		this.ws = new WebSocket(url);
		this.ws.addEventListener("message", (ev) => {
			const msg = JSON.parse(String(ev.data)) as CdpReply;
			if (msg.id && this.pending.has(msg.id)) {
				const entry = this.pending.get(msg.id);
				this.pending.delete(msg.id);
				entry?.resolve(msg);
			}
		});
		const onDisconnect = (): void => {
			this.failPending("CDP socket closed");
		};
		this.ws.addEventListener("close", onDisconnect);
		this.ws.addEventListener("error", () => {
			this.failPending("CDP socket error");
		});
	}

	private failPending(message: string): void {
		const err = new Error(message);
		for (const entry of this.pending.values()) entry.reject(err);
		this.pending.clear();
	}

	ready(): Promise<void> {
		if (this.ws.readyState === WebSocket.OPEN) return Promise.resolve();
		return new Promise((resolve, reject) => {
			const cleanup = (): void => {
				this.ws.removeEventListener("open", onOpen);
				this.ws.removeEventListener("error", onError);
				this.ws.removeEventListener("close", onClose);
			};
			const onOpen = (): void => {
				cleanup();
				resolve();
			};
			const onError = (): void => {
				cleanup();
				reject(new Error("CDP socket error"));
			};
			const onClose = (): void => {
				cleanup();
				reject(new Error("CDP socket closed before open"));
			};
			this.ws.addEventListener("open", onOpen);
			this.ws.addEventListener("error", onError);
			this.ws.addEventListener("close", onClose);
		});
	}

	send<T>(method: string, params: Record<string, unknown> = {}): Promise<T> {
		const id = ++this.nextId;
		return new Promise((resolve, reject) => {
			this.pending.set(id, {
				resolve: (r) => {
					if (r.error) reject(new Error(r.error.message));
					else resolve(r.result as T);
				},
				reject,
			});
			this.ws.send(JSON.stringify({ id, method, params }));
		});
	}

	close(): void {
		this.ws.close();
	}
}

const sleep = (ms: number) => new Promise((r) => setTimeout(r, ms));

async function readDevtoolsPort(
	stream: ReadableStream<Uint8Array>,
): Promise<number> {
	const reader = stream.getReader();
	const deadline = Date.now() + 15000;
	const decoder = new TextDecoder();
	try {
		let buffered = "";
		while (Date.now() < deadline) {
			const remaining = Math.max(1, deadline - Date.now());
			const chunk = await Promise.race([
				reader.read(),
				sleep(remaining).then(() => "timeout" as const),
			]);
			if (chunk === "timeout") break;
			if (chunk.done) break;
			buffered += decoder.decode(chunk.value, { stream: true });
			const m = buffered.match(
				/DevTools listening on ws:\/\/127\.0\.0\.1:(\d+)\//,
			);
			if (m) return Number(m[1]);
		}
		return 0;
	} finally {
		try {
			await reader.cancel();
		} catch {
			// Stream may already be closed.
		}
		reader.releaseLock();
	}
}

async function findPageWsUrl(port: number): Promise<string> {
	for (let i = 0; i < 50; i++) {
		try {
			const list = (await (
				await fetch(`http://127.0.0.1:${port}/json`)
			).json()) as Array<{
				type: string;
				webSocketDebuggerUrl: string;
			}>;
			const found =
				list.find((t) => t.type === "page")?.webSocketDebuggerUrl ?? "";
			if (found) return found;
		} catch {
			// Retry until HTTP endpoint is ready.
		}
		await sleep(150);
	}
	throw new Error("Could not reach page CDP endpoint");
}

async function launchBrowser(): Promise<{
	client: CdpClient;
	stop: () => void;
}> {
	const browser = findBrowser();
	const profileDir = mkdtempSync(path.join(tmpdir(), "zb-brand-render-"));
	const proc = Bun.spawn(
		[
			browser,
			"--headless",
			"--disable-gpu",
			"--no-first-run",
			"--hide-scrollbars",
			"--remote-debugging-port=0",
			`--user-data-dir=${profileDir}`,
			"about:blank",
		],
		{ stdout: "ignore", stderr: "pipe" },
	);

	let cleaned = false;
	const killAndRemove = (): void => {
		if (cleaned) return;
		cleaned = true;
		try {
			proc.kill(9);
		} catch {
			// Process may have already exited.
		}
		try {
			rmSync(profileDir, { recursive: true, force: true });
		} catch {
			// Best-effort profile cleanup.
		}
	};

	let client: CdpClient | undefined;
	try {
		const port = await readDevtoolsPort(proc.stderr);
		if (!port) throw new Error("Timed out waiting for browser DevTools port");

		const pageWs = await findPageWsUrl(port);
		client = new CdpClient(pageWs);
		await client.ready();

		const connected = client;
		return {
			client: connected,
			stop: () => {
				connected.close();
				killAndRemove();
			},
		};
	} catch (err) {
		client?.close();
		killAndRemove();
		throw err;
	}
}

async function main(): Promise<void> {
	const fontsCss = buildFontCss();
	const { client, stop } = await launchBrowser();
	try {
		await client.send("Page.enable");

		for (const shot of SHOTS) {
			const svg = readFileSync(path.join(BRAND_DIR, shot.svg), "utf8");
			const html = buildHtml(svg, fontsCss, shot.background);
			const url = `data:text/html;base64,${Buffer.from(html).toString("base64")}`;

			await client.send("Emulation.setDeviceMetricsOverride", {
				width: shot.width,
				height: shot.height,
				deviceScaleFactor: shot.dpr,
				mobile: false,
			});
			await client.send("Page.navigate", { url });
			await sleep(300);
			await client.send("Runtime.evaluate", {
				expression: "document.fonts.ready",
				awaitPromise: true,
			});

			const fit = await client.send<{ result?: { value?: string[] } }>(
				"Runtime.evaluate",
				{
					returnByValue: true,
					expression: `(() => {
						const svg = document.querySelector('#stage > svg');
						const bad = [];
						for (const g of svg.querySelectorAll('g')) {
							let prevRect = null;
							for (const child of g.children) {
								if (child.tagName === 'rect') { prevRect = child; continue; }
								if (child.tagName !== 'text' || !prevRect) continue;
								const tb = child.getBBox();
								const rb = prevRect.getBBox();
								const leftOver = rb.x - tb.x;
								const rightOver = (tb.x + tb.width) - (rb.x + rb.width);
								if (leftOver > 3 || rightOver > 3) {
									bad.push(child.textContent + ' (L:' + leftOver.toFixed(1) + ', R:' + rightOver.toFixed(1) + ')');
								}
							}
						}
						return bad;
					})()`,
				},
			);
			const bad = fit.result?.value ?? [];
			if (bad.length > 0) {
				throw new Error(
					`${shot.svg} has overflowing labels: ${bad.join(", ")}`,
				);
			}

			const cap = await client.send<{ data: string }>(
				"Page.captureScreenshot",
				{
					format: "png",
					clip: {
						x: 0,
						y: 0,
						width: shot.width,
						height: shot.height,
						scale: 1,
					},
					captureBeyondViewport: true,
				},
			);
			const outPath = path.join(BRAND_DIR, shot.out);
			await Bun.write(outPath, Buffer.from(cap.data, "base64"));
			console.log(
				`Rendered ${shot.out} (${shot.width * shot.dpr}x${shot.height * shot.dpr})`,
			);
		}
	} finally {
		stop();
	}
}

await main();
