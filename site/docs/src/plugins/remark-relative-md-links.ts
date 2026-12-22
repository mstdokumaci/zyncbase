import path from "node:path";
import type { Definition, Link, Root } from "mdast";
import { visit } from "unist-util-visit";

const SKIP_SCHEME_RE = /^(?:[a-z][a-z\d+.-]*:|\/\/|\/|#)/i;

function resolveMdHref(
	url: string,
	fileDir: string,
	docsRoot: string,
): string | null {
	if (!url || SKIP_SCHEME_RE.test(url)) return null;

	const hashIdx = url.indexOf("#");
	const beforeHash = hashIdx === -1 ? url : url.slice(0, hashIdx);
	const rawHash = hashIdx === -1 ? "" : url.slice(hashIdx);
	const queryIdx = beforeHash.indexOf("?");
	const rawPath = queryIdx === -1 ? beforeHash : beforeHash.slice(0, queryIdx);
	const rawQuery = queryIdx === -1 ? "" : beforeHash.slice(queryIdx);
	if (!rawPath.endsWith(".md") && !rawPath.endsWith(".json")) return null;

	const targetAbs = path.resolve(fileDir, decodeURIComponent(rawPath));
	const relPosix = path.relative(docsRoot, targetAbs).split(path.sep).join("/");
	if (relPosix.startsWith("..") || path.isAbsolute(relPosix)) return null;

	if (rawPath.endsWith(".json")) {
		return `/${relPosix}${rawQuery}${rawHash}`;
	}

	const withoutExt = relPosix.slice(0, -".md".length);
	let route = `/${withoutExt}/`;
	if (withoutExt === "index") {
		route = "/";
	} else if (withoutExt.endsWith("/index")) {
		route = `/${withoutExt.slice(0, -"/index".length)}/`;
	}

	return `${route}${rawQuery}${rawHash}`;
}

/**
 * Rewrites relative `.md` links (including optional `#anchor` fragments)
 * into clean Starlight routes so `docs/` stays portable as standalone Markdown.
 */
export function remarkRelativeMdLinks(contentDocsDir: string) {
	const docsRoot = path.resolve(contentDocsDir);
	return (tree: Root, file: { path?: string }): void => {
		if (!file.path) return;
		const fileDir = path.dirname(file.path);

		const rewrite = (node: Link | Definition) => {
			const rewritten = resolveMdHref(node.url, fileDir, docsRoot);
			if (rewritten) {
				node.url = rewritten;
			}
		};

		visit(tree, "link", rewrite);
		visit(tree, "definition", rewrite);
	};
}
