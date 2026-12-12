import { defineRouteMiddleware } from "@astrojs/starlight/route-data";

const GITHUB_EDIT_BASE =
	"https://github.com/mstdokumaci/zyncbase/edit/main/docs/";

type SidebarEntry = ReturnType<
	Parameters<
		Parameters<typeof defineRouteMiddleware>[0]
	>[0]["locals"]["starlightRoute"]["sidebar"]["slice"]
>[number];

function normalizeLlmsSidebarHref(entries: SidebarEntry[]): void {
	for (const entryItem of entries) {
		if (entryItem.type === "group") {
			normalizeLlmsSidebarHref(entryItem.entries);
		} else if (entryItem.href === "/llms.txt/") {
			entryItem.href = "/llms.txt";
		}
	}
}

/**
 * Maps Starlight pages back to their canonical `docs/<relPath>` source on GitHub,
 * normalizes `/llms.txt` without a trailing slash, and advertises the verbatim
 * Markdown mirror via `<link rel="alternate">`.
 */
export const onRequest = defineRouteMiddleware((context) => {
	const route = context.locals.starlightRoute;
	normalizeLlmsSidebarHref(route.sidebar);

	const { id, entry } = route;
	if (!entry || id === "404") return;

	const relPath = id === "" || id === "index" ? "index.md" : `${id}.md`;
	route.editUrl = new URL(relPath, GITHUB_EDIT_BASE);
	route.head.push({
		tag: "link",
		attrs: {
			rel: "alternate",
			type: "text/markdown",
			href: `/${relPath}`,
			title: "Markdown source",
		},
	});

	if (route.pagination.next?.href === "/llms.txt/") {
		route.pagination.next = undefined;
	}
});
