// Builds every @zyncbase/client entry point. Run with `bun scripts/build.ts`.
import { rm } from "node:fs/promises";
import { resolve } from "node:path";

const root = resolve(import.meta.dir, "..");
process.chdir(root);

await rm("dist", { recursive: true, force: true });

// Declarations for every entry, including the ones Bun bundles below.
const tsc = Bun.spawn(
	[process.execPath, "x", "tsc", "--emitDeclarationOnly", "--outDir", "dist"],
	{
		stdout: "inherit",
		stderr: "inherit",
	},
);
const tscExit = await tsc.exited;
if (tscExit !== 0) process.exit(tscExit);

const base = await Bun.build({
	entrypoints: ["src/index.ts", "src/yjs/index.ts"],
	root: "src",
	outdir: "dist",
	format: "esm",
	splitting: true,
	external: ["yjs"],
});
if (!base.success) {
	for (const log of base.logs) console.error(log);
	process.exit(1);
}

const react = await Bun.build({
	entrypoints: ["src/react/index.ts"],
	outdir: "dist/react",
	format: "esm",
	external: ["react"],
	banner: '"use client";',
});
if (!react.success) {
	for (const log of react.logs) console.error(log);
	process.exit(1);
}

// `yjs/react` must share the client context and provider class with the
// package root, so its relative imports resolve to the public entries.
const externalizePackageEntries: Bun.BunPlugin = {
	name: "externalize-package-entries",
	setup(build) {
		build.onResolve({ filter: /^\.\.?\// }, (args) => {
			if (args.path === "../../react/index.js") {
				return { path: "@zyncbase/client/react", external: true };
			}
			if (args.path === "../index.js") {
				return { path: "@zyncbase/client/yjs", external: true };
			}
			if (args.path === "../provider.js" || args.path === "../awareness.js") {
				return { path: "@zyncbase/client/yjs", external: true };
			}
			return undefined;
		});
	},
};

const yjsReact = await Bun.build({
	entrypoints: ["src/yjs/react/index.ts"],
	outdir: "dist/yjs/react",
	format: "esm",
	external: [
		"react",
		"yjs",
		"@zyncbase/client",
		"@zyncbase/client/react",
		"@zyncbase/client/yjs",
	],
	plugins: [externalizePackageEntries],
	banner: '"use client";',
});
if (!yjsReact.success) {
	for (const log of yjsReact.logs) console.error(log);
	process.exit(1);
}

// The plugin above matches exact relative paths; a renamed import would
// silently bundle the shared entries and split the React context or provider
// class. Pin the invariant by checking the emitted imports.
const yjsReactEntry = yjsReact.outputs.find((output) =>
	output.path.endsWith("yjs/react/index.js"),
);
const yjsReactSource = (await yjsReactEntry?.text()) ?? "";
for (const specifier of ["@zyncbase/client/react", "@zyncbase/client/yjs"]) {
	// The specifier also appears in error text, so match the import form.
	// Accept either quote style, like the E2E package check.
	const importPattern = new RegExp(`from\\s+["']${specifier}["']`);
	if (!importPattern.test(yjsReactSource)) {
		console.error(`yjs/react bundle did not externalize ${specifier}`);
		process.exit(1);
	}
}

const cli = await Bun.build({
	entrypoints: ["cli/generate.ts"],
	outdir: "dist/cli",
	format: "esm",
	target: "node",
});
if (!cli.success) {
	for (const log of cli.logs) console.error(log);
	process.exit(1);
}
