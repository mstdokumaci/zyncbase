import { readFile } from "node:fs/promises";
import type { ServerResponse } from "node:http";
import { join } from "node:path";

export type StaticAsset = readonly [file: string, contentType: string];
export type StaticAssets = ReadonlyMap<string, StaticAsset>;

export interface ServeStaticOptions {
	/** Return true for app paths that should receive index.html. */
	spaFallback?: (path: string) => boolean;
}

/**
 * Serves one prebuilt browser asset. Returns true when the request was handled.
 * A missing build directory is a server error, not a 404.
 */
export async function serveStatic(
	res: ServerResponse,
	path: string,
	assetsDir: string,
	assets: StaticAssets,
	options: ServeStaticOptions = {},
): Promise<boolean> {
	const asset =
		assets.get(path) ??
		(options.spaFallback?.(path) ? assets.get("/") : undefined);
	if (!asset) return false;
	try {
		const bytes = await readFile(join(assetsDir, asset[0]));
		res.writeHead(200, { "Content-Type": asset[1] });
		res.end(bytes);
	} catch {
		res.writeHead(500).end("Build the browser assets first");
	}
	return true;
}
