import { copyFile, mkdir, readFile, rm, writeFile } from "node:fs/promises";
import { join } from "node:path";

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
		define: {
			"process.env.NODE_ENV": '"production"',
			"import.meta.env.VITE_ZYNCBASE_URL": JSON.stringify(
				process.env.VITE_ZYNCBASE_URL ?? "/ws",
			),
		},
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
		copyFile(
			join(import.meta.dir, "public", "favicon.svg"),
			join(outdir, "favicon.svg"),
		),
		copyFile(
			join(import.meta.dir, "public", "_headers"),
			join(outdir, "_headers"),
		),
	]);
	return outdir;
}

if (import.meta.main) {
	console.log(`Browser assets: ${await buildBrowser()}`);
}
