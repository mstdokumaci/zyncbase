import type { Root } from "mdast";

/**
 * Strips the leading `# H1` heading from synced Markdown pages because
 * Starlight already renders `frontmatter.title` as the page `<h1>`.
 */
export function remarkStripLeadingH1() {
	return (tree: Root): void => {
		const first = tree.children[0];
		if (first?.type === "heading" && first.depth === 1) {
			tree.children.shift();
		}
	};
}
