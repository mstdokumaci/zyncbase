import type { Link, Root } from "mdast";
import { visit } from "unist-util-visit";

const DEFAULT_DOCS_ORIGIN = "https://docs.zyncbase.dev";
const HTTP_URL_RE = /^https?:\/\//i;

/**
 * Adds `target="_blank" rel="noopener noreferrer"` to every external HTTP(S)
 * Markdown link on `docs.zyncbase.dev` while leaving internal and
 * `docs.zyncbase.dev` links in the same tab and keeping `docs/*.md` pure.
 */
export function remarkExternalLinks(docsOrigin = DEFAULT_DOCS_ORIGIN) {
	const canonicalOrigin = new URL(docsOrigin).origin;
	return (tree: Root): void => {
		visit(tree, "link", (node: Link) => {
			if (!node.url || !HTTP_URL_RE.test(node.url)) return;

			let parsed: URL;
			try {
				parsed = new URL(node.url);
			} catch {
				return;
			}
			if (parsed.origin === canonicalOrigin) return;

			const existingData = (node.data ?? {}) as Record<string, unknown>;
			const existingProps =
				(existingData.hProperties as Record<string, unknown> | undefined) ?? {};
			node.data = {
				...existingData,
				hProperties: {
					...existingProps,
					target: "_blank",
					rel: "noopener noreferrer",
				},
			};
		});
	};
}
