// Test preload (wired into the test:verso script): Bun's transpiler cannot
// compile Solid JSX, so .tsx files under examples/verso are transformed with
// the same Babel plugin the production build uses. Lazy-loaded so test runs
// that never touch Verso pay nothing.
//
// Also redirects solid-js/@solidjs/web to their browser builds: Bun's test
// resolver has no "browser" condition and would pick the server builds.
// Registered here, before any test file loads, because compiled JSX hoists
// @solidjs/web imports to static top-of-module.
import { mock } from "bun:test";
import { dirname, join } from "node:path";
import { pathToFileURL } from "node:url";

mock.module("solid-js", async () => {
	const pkgDir = dirname(
		Bun.resolveSync("solid-js/package.json", import.meta.dir),
	);
	return import(pathToFileURL(join(pkgDir, "dist/solid.js")).href);
});
mock.module("@solidjs/web", async () => {
	const resolved = Bun.resolveSync("@solidjs/web", import.meta.dir);
	return import(pathToFileURL(join(dirname(resolved), "web.js")).href);
});
let transform: ((source: string, filename: string) => string) | null = null;

async function loadTransform(): Promise<
	(source: string, filename: string) => string
> {
	if (transform !== null) return transform;
	const [{ transformSync }, solidPlugin, presetTypescript] = await Promise.all([
		import("@babel/core"),
		import("@solidjs/babel-plugin"),
		import("@babel/preset-typescript"),
	]);
	const plugin = solidPlugin.default ?? solidPlugin;
	const preset = presetTypescript.default ?? presetTypescript;
	transform = (source, filename) =>
		transformSync(source, {
			filename,
			plugins: [plugin],
			presets: [preset],
			sourceType: "module",
			configFile: false,
			babelrc: false,
		})?.code ?? "";
	return transform;
}

Bun.plugin({
	name: "solid-jsx-test",
	setup(build) {
		build.onLoad({ filter: /\/examples\/verso\/.*\.tsx$/ }, async (args) => {
			const apply = await loadTransform();
			const source = await Bun.file(args.path).text();
			return { contents: apply(source, args.path), loader: "js" };
		});
	},
});
