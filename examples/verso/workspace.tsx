import {
	type Accessor,
	createEffect,
	createMemo,
	createSignal,
	For,
	Show,
} from "solid-js";
import {
	createPresence,
	createQuery,
	createSyncStatus,
	useClient,
	ZyncBaseProvider,
} from "./bindings";
import { PageScreen } from "./page";
import {
	buildTree,
	createPage,
	deletePage,
	moveChanges,
	movePage,
	type PageNode,
	positionAtEnd,
	positionBetween,
	reorderPages,
	siblingsOf,
} from "./pages";
import type { VersoSession } from "./session";
import {
	type AppClient,
	assignColors,
	ICONS,
	initials,
	type PageRow,
	pageIcon,
	pageTitle,
} from "./shared";

function hashPage(): string | null {
	const match = /^#\/(.+)$/.exec(location.hash);
	if (!match?.[1]) return null;
	try {
		return decodeURIComponent(match[1]);
	} catch {
		return null;
	}
}

export function Workspace(props: {
	session: VersoSession;
	onLeave: () => void;
}) {
	return (
		<ZyncBaseProvider client={props.session.client}>
			<WorkspaceView session={props.session} onLeave={props.onLeave} />
		</ZyncBaseProvider>
	);
}

function WorkspaceView(props: { session: VersoSession; onLeave: () => void }) {
	const client = useClient();
	const pagesQuery = createQuery("pages", () => ({
		orderBy: [{ position: "asc" }],
		limit: 500,
	}));
	const rows = createMemo(() => pagesQuery().data);
	const byId = createMemo(() => new Map(rows().map((row) => [row.id, row])));
	const usersQuery = createQuery("users", () => ({ limit: 500 }));
	const people = createMemo(
		() => new Map(usersQuery().data.map((user) => [user.id, user])),
	);
	const tree = createMemo(() => buildTree(rows()));
	// Colors are dealt ephemerally from whoever is present on the open page:
	// nobody picks one, and leaving frees yours for the next joiner.
	const presence = createPresence();
	const localUserId = client.presence.localUserId;
	const colorOf = createMemo(() =>
		assignColors([
			...(localUserId ? [localUserId] : []),
			...presence().peers.map((peer) => peer.userId),
		]),
	);
	const [pageId, setPageId] = createSignal<string | null>(hashPage());
	const [menuId, setMenuId] = createSignal<string | null>(null);
	// Set while a delete is in flight so the fallback below cannot replace the
	// destination the delete navigates to.
	let deletingPageId: string | null = null;
	const sync = createSyncStatus();

	createEffect(
		() => undefined,
		() => {
			const onHash = () => setPageId(hashPage());
			window.addEventListener("hashchange", onHash);
			return () => window.removeEventListener("hashchange", onHash);
		},
		{ ssrSource: "client" },
	);

	const navigate = (next: string | null) => {
		setPageId(next);
		if (next) {
			history.replaceState(null, "", `#/${encodeURIComponent(next)}`);
		} else {
			history.replaceState(null, "", location.pathname);
		}
	};

	createEffect(
		() => {
			if (pagesQuery().isLoading) return null;
			const id = pageId();
			if (id && (byId().has(id) || id === deletingPageId)) return null;
			return tree()[0]?.page.id ?? null;
		},
		(first) => {
			if (first) navigate(first);
		},
	);

	const addPage = async (parentId?: string) => {
		const position = positionAtEnd(siblingsOf(rows(), parentId));
		const icon = ICONS[Math.floor(Math.random() * ICONS.length)] ?? "🗒️";
		const id = await createPage(client, { parentId, position, icon });
		navigate(id);
	};

	const onMove = async (page: PageRow, direction: -1 | 1) => {
		const siblings = siblingsOf(rows(), page.parent_id);
		const index = siblings.findIndex((row) => row.id === page.id);
		const changes = moveChanges(siblings, index, direction);
		if (!changes) return;
		await reorderPages(client, changes);
	};

	const onIndent = async (page: PageRow) => {
		const siblings = siblingsOf(rows(), page.parent_id);
		const index = siblings.findIndex((row) => row.id === page.id);
		const newParent = index > 0 ? siblings[index - 1] : undefined;
		if (!newParent) return;
		await movePage(
			client,
			page.id,
			positionAtEnd(siblingsOf(rows(), newParent.id)),
			newParent.id,
		);
	};

	const onOutdent = async (page: PageRow) => {
		if (!page.parent_id) return;
		const parent = byId().get(page.parent_id);
		if (!parent) return;
		const grandparentId = parent.parent_id;
		const uncles = siblingsOf(rows(), grandparentId);
		const index = uncles.findIndex((row) => row.id === parent.id);
		await movePage(
			client,
			page.id,
			positionBetween(parent, uncles[index + 1]),
			grandparentId,
		);
	};

	const onDelete = async (page: PageRow) => {
		const confirmed = window.confirm(
			`Delete “${pageTitle(page)}” and every page inside it? This cannot be undone.`,
		);
		if (!confirmed) return;
		deletingPageId = page.id;
		try {
			await deletePage(client, page.id);
			if (pageId() === page.id) navigate(page.parent_id ?? null);
		} finally {
			deletingPageId = null;
		}
	};

	const page = createMemo(() => {
		const id = pageId();
		return id ? byId().get(id) : undefined;
	});

	return (
		<div class="shell">
			<nav class="sidebar">
				<div class="sidebar__brand">
					<span class="wordmark">verso</span>
					<button
						type="button"
						class="ghost ghost--small"
						title="New page"
						onClick={() => void addPage()}
					>
						+ New
					</button>
				</div>
				<div class="sidebar__tree">
					<Show
						when={tree().length > 0}
						fallback={
							<p class="muted muted--small">
								{pagesQuery().isLoading ? "Loading pages…" : "No pages yet."}
							</p>
						}
					>
						<For each={tree()} keyed={(node) => node.page.id}>
							{(node) => (
								<TreeNode
									node={node}
									depth={0}
									activeId={pageId}
									menuId={menuId}
									onMenu={setMenuId}
									onOpen={navigate}
									onAdd={addPage}
									onMove={onMove}
									onIndent={onIndent}
									onOutdent={onOutdent}
									onDelete={onDelete}
								/>
							)}
						</For>
					</Show>
				</div>
				<div class="sidebar__meta">
					<span>Public sandbox · resets daily 04:00 UTC</span>
					<span class="sidebar__links">
						<a
							href="https://zyncbase.dev"
							target="_blank"
							rel="noopener noreferrer"
						>
							ZyncBase
						</a>
						{" · "}
						<a
							href="https://docs.zyncbase.dev"
							target="_blank"
							rel="noopener noreferrer"
						>
							Docs
						</a>
						{" · "}
						<a
							href="https://github.com/mstdokumaci/zyncbase/tree/main/examples/verso"
							target="_blank"
							rel="noopener noreferrer"
						>
							Source
						</a>
					</span>
				</div>
				<footer class="sidebar__foot">
					<span class="whoami">
						<span
							class="avatar avatar--you"
							style={{
								"background-color":
									(localUserId ? colorOf().get(localUserId) : undefined) ??
									"#999999",
							}}
						>
							{initials(props.session.identity.name)}
						</span>
						<span class="whoami__name">{props.session.identity.name}</span>
					</span>
					<span class={`link-pill${sync().synced ? "" : " is-off"}`}>
						{sync().synced ? "live" : sync().status}
					</span>
					<button
						type="button"
						class="ghost ghost--small"
						onClick={() => props.onLeave()}
					>
						Leave
					</button>
				</footer>
			</nav>

			<main class="main">
				<Show when={!sync().synced}>
					<div class="notice">
						Offline — page bodies keep merging locally and sync on reconnect.
						Page titles need the connection.
					</div>
				</Show>
				<Show
					when={page()}
					fallback={
						<div class="empty">
							<h1>Pick a page</h1>
							<p class="muted">
								Or start a new one with <kbd>/</kbd> inside the page.
							</p>
							<button
								type="button"
								class="primary"
								onClick={() => void addPage()}
							>
								New page
							</button>
						</div>
					}
				>
					{(current) => (
						<PageScreen
							session={props.session}
							page={current}
							pages={rows}
							byId={byId}
							people={people}
							colorOf={colorOf}
							onNavigate={navigate}
						/>
					)}
				</Show>
			</main>
		</div>
	);
}

interface TreeNodeProps {
	node: Accessor<PageNode>;
	depth: number;
	activeId: Accessor<string | null>;
	menuId: Accessor<string | null>;
	onMenu: (id: string | null) => void;
	onOpen: (id: string) => void;
	onAdd: (parentId?: string) => Promise<void>;
	onMove: (page: PageRow, direction: -1 | 1) => Promise<void>;
	onIndent: (page: PageRow) => Promise<void>;
	onOutdent: (page: PageRow) => Promise<void>;
	onDelete: (page: PageRow) => Promise<void>;
}

function TreeNode(props: TreeNodeProps) {
	const page = createMemo(() => props.node().page);
	const children = createMemo(() => props.node().children);
	const [collapsed, setCollapsed] = createSignal(false);
	const open = createMemo(() => props.menuId() === page().id);
	return (
		<div class="node">
			<div
				class={`node__row${props.activeId() === page().id ? " is-active" : ""}`}
				style={{ "padding-left": `${10 + props.depth * 14}px` }}
			>
				<button
					type="button"
					class={`node__chevron${children().length === 0 ? " is-hidden" : ""}`}
					onClick={() => {
						setCollapsed((value) => !value);
					}}
					aria-label={collapsed() ? "Expand" : "Collapse"}
				>
					{collapsed() ? "▸" : "▾"}
				</button>
				<button
					type="button"
					class="node__open"
					onClick={() => props.onOpen(page().id)}
				>
					<span class="node__icon">{pageIcon(page())}</span>
					<span class="node__title">{pageTitle(page())}</span>
				</button>
				<span class="node__actions">
					<button
						type="button"
						class="ghost ghost--tiny"
						title="Add a page inside"
						onClick={() => void props.onAdd(page().id)}
					>
						+
					</button>
					<button
						type="button"
						class="ghost ghost--tiny"
						title="Page actions"
						onClick={() => props.onMenu(open() ? null : page().id)}
					>
						⋯
					</button>
				</span>
			</div>
			<Show when={open()}>
				<div class="node__menu">
					<button type="button" onClick={() => void props.onMove(page(), -1)}>
						Move up
					</button>
					<button type="button" onClick={() => void props.onMove(page(), 1)}>
						Move down
					</button>
					<button type="button" onClick={() => void props.onIndent(page())}>
						Indent
					</button>
					<button type="button" onClick={() => void props.onOutdent(page())}>
						Outdent
					</button>
					<button
						type="button"
						class="danger"
						onClick={() => void props.onDelete(page())}
					>
						Delete
					</button>
				</div>
			</Show>
			<Show when={!collapsed()}>
				<For each={children()} keyed={(child) => child.page.id}>
					{(child) => (
						<TreeNode
							node={child}
							depth={props.depth + 1}
							activeId={props.activeId}
							menuId={props.menuId}
							onMenu={props.onMenu}
							onOpen={props.onOpen}
							onAdd={props.onAdd}
							onMove={props.onMove}
							onIndent={props.onIndent}
							onOutdent={props.onOutdent}
							onDelete={props.onDelete}
						/>
					)}
				</For>
			</Show>
		</div>
	);
}

export type { AppClient };
