import { copyFile, mkdir, readFile, rm, writeFile } from "node:fs/promises";
import { join } from "node:path";
import { transformSync } from "@babel/core";
import presetTypescript from "@babel/preset-typescript";
import solidPlugin from "@solidjs/babel-plugin";

// Solid JSX is a compile-time transform and Bun.build has no built-in for it,
// so .tsx files are compiled with the same Babel plugin the Vite dev server
// uses (see vite.config.mts). The transform chain is pure JS, which keeps the
// production build working on FreeBSD arm64 where Vite/Rolldown have no
// native binding (see ../DEPLOYMENT.md).
const solidJsx: Bun.BunPlugin = {
	name: "solid-jsx",
	setup(build) {
		build.onLoad({ filter: /\.tsx$/ }, async (args) => {
			const source = await Bun.file(args.path).text();
			const transformed = transformSync(source, {
				filename: args.path,
				plugins: [solidPlugin],
				presets: [presetTypescript],
				sourceType: "module",
				configFile: false,
				babelrc: false,
			});
			return { contents: transformed?.code ?? "", loader: "js" };
		});
	},
};

export async function buildBrowser(
	outdir = join(import.meta.dir, "dist"),
): Promise<string> {
	await rm(outdir, { recursive: true, force: true });
	await mkdir(outdir, { recursive: true });
	const bundle = await Bun.build({
		entrypoints: [join(import.meta.dir, "client.tsx")],
		outdir,
		target: "browser",
		minify: true,
		define: { "process.env.NODE_ENV": '"production"' },
		plugins: [solidJsx],
	});
	if (!bundle.success) {
		throw new AggregateError(bundle.logs, "Browser build failed");
	}
	const html = await readFile(join(import.meta.dir, "index.html"), "utf8");
	const builtHtml = html.replace('src="/client.tsx"', 'src="/client.js"');
	if (builtHtml === html) {
		throw new Error('Expected src="/client.tsx" in index.html');
	}
	await Promise.all([
		writeFile(join(outdir, "index.html"), builtHtml),
		copyFile(join(import.meta.dir, "style.css"), join(outdir, "style.css")),
		copyFile(join(import.meta.dir, "favicon.svg"), join(outdir, "favicon.svg")),
		writeFile(
			join(outdir, "_headers"),
			"/*\n  X-Content-Type-Options: nosniff\n  Referrer-Policy: no-referrer\n  Cache-Control: public, max-age=0, must-revalidate\n",
		),
	]);
	return outdir;
}

if (import.meta.main) {
	console.log(`Browser assets: ${await buildBrowser()}`);
}
