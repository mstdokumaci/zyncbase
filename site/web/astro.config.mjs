import path from "node:path";
import { fileURLToPath } from "node:url";
import { defineConfig } from "astro/config";
import { syncSite } from "./scripts/prepare-site.ts";

const siteDir = path.dirname(fileURLToPath(import.meta.url));
const repoRoot = path.resolve(siteDir, "../..");
const brandDir = path.join(repoRoot, "assets/brand");
const pkgPath = path.join(repoRoot, "packages/zyncbase/package.json");

function watchBrandAssets() {
	return {
		name: "zyncbase-watch-brand-assets",
		/** @param {{ watcher: { add: (paths: string[]) => void; on: (event: string, listener: (filePath: string) => void) => void } }} server */
		configureServer(server) {
			server.watcher.add([brandDir, pkgPath]);
			/** @param {string} changedPath */
			const onFsChange = (changedPath) => {
				const abs = path.resolve(changedPath);
				if (abs.startsWith(`${brandDir}${path.sep}`) || abs === pkgPath) {
					try {
						syncSite();
					} catch (error) {
						console.error(error);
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
	site: "https://zyncbase.dev",
	trailingSlash: "always",
	vite: {
		plugins: [watchBrandAssets()],
	},
});
