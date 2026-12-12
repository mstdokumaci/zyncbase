import path from "node:path";
import type { Code, Html, Root } from "mdast";
import { visit } from "unist-util-visit";

const ARCHITECTURE_DIAGRAM_HTML = [
	'<figure class="zb-diagram">',
	'  <div class="zb-diagram-dark"><img src="/architecture-on-dark.svg" alt="ZyncBase architecture: browser clients and backend workers connect over a single MessagePack WebSocket to the ~7 MB Zig server containing uWebSockets reactors, Store, Presence, Actions, and SQLite WAL" /></div>',
	'  <div class="zb-diagram-light"><img src="/architecture-on-light.svg" alt="ZyncBase architecture: browser clients and backend workers connect over a single MessagePack WebSocket to the ~7 MB Zig server containing uWebSockets reactors, Store, Presence, Actions, and SQLite WAL" /></div>',
	"</figure>",
].join("\n");

/**
 * Replaces the Mermaid code block on the docs homepage with the light/dark
 * brand SVGs while keeping `docs/index.md` readable as plain Markdown.
 */
export function remarkArchitectureDiagram(contentDocsDir: string) {
	const indexDocPath = path.resolve(contentDocsDir, "index.md");
	return (tree: Root, file: { path?: string }): void => {
		if (!file.path || path.resolve(file.path) !== indexDocPath) return;

		visit(tree, "code", (node: Code, index, parent) => {
			if (node.lang !== "mermaid" || !parent || index === undefined) return;
			const htmlNode: Html = {
				type: "html",
				value: ARCHITECTURE_DIAGRAM_HTML,
			};
			parent.children[index] = htmlNode;
		});
	};
}
