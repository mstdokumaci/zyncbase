import { editorDocOf } from "@zyncbase/client/yjs";
import { useYjsDocument } from "@zyncbase/client/yjs/react";
import { useCallback, useEffect, useMemo, useRef, useState } from "react";
import { useClient, usePresence, useQuery } from "./bindings";
import { DocEditor } from "./editor/DocEditor";
import { HistoryPanel } from "./history";
import { createPage, positionAtEnd, renamePage, siblingsOf } from "./pages";
import {
	limits,
	yjsAwarenessPreset,
	type ZyncBasePresence,
	type ZyncBaseSchema,
} from "./schema-types";
import type { VersoSession } from "./session";
import {
	collections,
	ICONS,
	initials,
	type PageRow,
	type People,
	pageIcon,
	pageNamespace,
	pageTitle,
	relativeTime,
	type UserRow,
	userOf,
} from "./shared";

export interface PageScreenProps {
	session: VersoSession;
	page: PageRow | undefined;
	pages: readonly PageRow[];
	byId: Map<string, PageRow>;
	people: People;
	/** Ephemeral presence-dealt colors, keyed by user id. */
	colorOf: Map<string, string>;
	onNavigate: (pageId: string | null) => void;
}

function errorMessage(error: unknown): string {
	return error instanceof Error ? error.message : String(error);
}

/** The color dealt to a user id, or neutral grey before assignment lands. */
function dealtColor(
	colorOf: Map<string, string>,
	userId: string | null | undefined,
): string {
	return colorOf.get(userId ?? "") ?? "#999999";
}

export function PageScreen({
	session,
	page,
	pages,
	byId,
	people,
	colorOf,
	onNavigate,
}: PageScreenProps) {
	const client = useClient();
	const pageId = page?.id ?? "";
	const [openError, setOpenError] = useState<string | null>(null);
	const [title, setTitle] = useState(page?.title ?? "");
	const [iconOpen, setIconOpen] = useState(false);
	const [historyOpen, setHistoryOpen] = useState(false);
	const pendingTitle = useRef<ReturnType<typeof setTimeout> | null>(null);
	const titleFocused = useRef(false);
	const pagesRef = useRef(pages);
	pagesRef.current = pages;

	const onError = useCallback((error: unknown) => {
		setOpenError(errorMessage(error));
	}, []);

	// One provider per open page. Awareness follows the page, so the namespace
	// is switched on connect.
	const yjs = useYjsDocument<ZyncBaseSchema, never, ZyncBasePresence>(
		pageId || null,
		{
			collections,
			onError,
			awareness: {
				namespace: pageNamespace(pageId),
				preset: yjsAwarenessPreset,
			},
		},
	);

	// The change log records the writer's id, so the newest row names the last
	// person who touched the body. Title and icon writes do not create rows.
	const changes = useQuery("page_changes", {
		where: { document_id: pageId },
		orderBy: [{ created_at: "desc" }],
		limit: 1,
	});
	const lastChange = changes.data[0];
	const creator = userOf(page?.owner_id, people);
	const editor = userOf(lastChange?.owner_id, people);

	// The editor opens after the first sync and stays mounted through reconnects.
	const editorDoc = editorDocOf(yjs.phase, yjs.doc);

	// A page switch resets the local editor chrome, not the document state.
	// biome-ignore lint/correctness/useExhaustiveDependencies: page switches reset local UI state.
	useEffect(() => {
		titleFocused.current = false;
		setOpenError(null);
	}, [pageId]);

	useEffect(() => {
		// A late echo of an older title must not overwrite what is being typed.
		if (titleFocused.current) return;
		setTitle(page?.title ?? "");
	}, [page?.title]);

	useEffect(() => {
		return () => {
			if (pendingTitle.current) clearTimeout(pendingTitle.current);
		};
	}, []);

	const commitTitle = useCallback(
		(value: string) => {
			setTitle(value);
			if (pendingTitle.current) clearTimeout(pendingTitle.current);
			pendingTitle.current = setTimeout(() => {
				pendingTitle.current = null;
				void renamePage(client, pageId, value).catch(onError);
			}, 300);
		},
		[client, pageId, onError],
	);

	const createSubPage = useCallback(async () => {
		return createPage(client, {
			parentId: pageId,
			position: positionAtEnd(siblingsOf(pagesRef.current, pageId)),
		});
	}, [client, pageId]);

	// The provider mirrors awareness into presence; peers excludes this user,
	// so the explicit "you" chip below is enough.
	const present = usePresence().peers;
	const peers = yjs.provider
		? present.flatMap(({ userId, data }) =>
				data.user?.name
					? [
							{
								userId,
								name: data.user.name,
								color: dealtColor(colorOf, userId),
							},
						]
					: [],
			)
		: [];
	const localUserId = client.presence.localUserId;
	const myColor = dealtColor(colorOf, localUserId);
	const caret = { name: session.identity.name, color: myColor };

	// The nearest existing ancestor, so deleting the open page lands somewhere.
	const fallback = useMemo(() => {
		const parentId = page?.parent_id;
		return parentId && byId.has(parentId) ? parentId : null;
	}, [byId, page?.parent_id]);

	if (!page) {
		return (
			<div className="empty">
				<p>That page is gone.</p>
				<button
					type="button"
					className="primary"
					onClick={() => onNavigate(fallback)}
				>
					Go back
				</button>
			</div>
		);
	}

	return (
		<div className="page">
			<div className="page__main">
				<header className="page__bar">
					<span className="page__path">{pathOf(page, byId)}</span>
					<div className="page__tools">
						<div className="avatars">
							{peers.slice(0, 4).map((user) => (
								<span
									key={user.userId}
									className="avatar"
									style={{ backgroundColor: user.color }}
									title={user.name}
								>
									{initials(user.name)}
								</span>
							))}
							<span
								className="avatar avatar--you"
								style={{ backgroundColor: myColor }}
								title={`${session.identity.name} (you)`}
							>
								{initials(session.identity.name)}
							</span>
						</div>
						<button
							type="button"
							className="ghost"
							onClick={() => setHistoryOpen((open) => !open)}
						>
							History
						</button>
					</div>
				</header>

				<div className="page__heading">
					<button
						type="button"
						className="page__icon"
						aria-label="Change icon"
						onClick={() => setIconOpen((open) => !open)}
					>
						{pageIcon(page)}
					</button>
					<input
						className="page__title"
						value={title}
						placeholder="Untitled"
						maxLength={limits.store.pages.title.maxLength}
						onChange={(event) => commitTitle(event.target.value)}
						onFocus={() => {
							titleFocused.current = true;
						}}
						onBlur={() => {
							titleFocused.current = false;
							if (pendingTitle.current) {
								clearTimeout(pendingTitle.current);
								pendingTitle.current = null;
								void renamePage(client, pageId, title).catch(onError);
							}
						}}
					/>
				</div>
				<div className="page__meta">
					<MetaItem
						at={page.created_at}
						verb="Created"
						user={creator}
						colorOf={colorOf}
					/>
					{lastChange?.created_at ? (
						<>
							<span className="page__meta__sep">·</span>
							<MetaItem
								at={lastChange.created_at}
								verb="Edited"
								user={editor}
								colorOf={colorOf}
							/>
						</>
					) : null}
				</div>
				{iconOpen ? (
					<div className="icon-picker">
						{ICONS.map((icon) => (
							<button
								key={icon}
								type="button"
								onClick={() => {
									setIconOpen(false);
									void client.store
										.set(["pages", pageId, "icon"], icon)
										.catch(onError);
								}}
							>
								{icon}
							</button>
						))}
					</div>
				) : null}

				{openError || yjs.error ? (
					<p className="notice notice--error">
						{openError ?? errorMessage(yjs.error)}
					</p>
				) : null}

				{editorDoc ? (
					<DocEditor
						doc={editorDoc}
						provider={yjs.provider}
						pages={byId}
						identity={caret}
						onNavigate={onNavigate}
						createSubPage={createSubPage}
						onError={onError}
					/>
				) : yjs.error ? null : (
					<p className="muted">Opening “{pageTitle(page)}”…</p>
				)}
			</div>

			{historyOpen ? (
				<HistoryPanel
					page={page}
					pages={byId}
					people={people}
					identity={caret}
					onClose={() => setHistoryOpen(false)}
					onNavigate={onNavigate}
					onError={onError}
				/>
			) : null}
		</div>
	);
}

/** Re-render on a slow clock so relative labels advance while the page is idle. */
function useIdleClock(): void {
	const [, setTick] = useState(0);
	useEffect(() => {
		const timer = setInterval(() => setTick((tick) => tick + 1), 30_000);
		return () => clearInterval(timer);
	}, []);
}

/** One "who and when" item; the name is omitted when the owner has no profile. */
function MetaItem({
	at,
	verb,
	user,
	colorOf,
}: {
	at: number | undefined;
	verb: "Created" | "Edited";
	user: UserRow | undefined;
	/** Presence-dealt colors; offline people fall back to neutral grey. */
	colorOf: Map<string, string>;
}) {
	useIdleClock();
	if (!at) return null;
	const color = user ? colorOf.get(user.id) : undefined;
	const who = user?.name
		? `${verb === "Created" ? `${user.name} created` : `Edited by ${user.name}`} `
		: `${verb} `;
	return (
		<span className="page__meta__item">
			{user?.name ? (
				<span
					className="avatar"
					style={{ backgroundColor: color ?? "#999999" }}
					title={user.name}
				>
					{initials(user.name)}
				</span>
			) : null}
			{who}
			<span title={new Date(at / 1000).toLocaleString()}>
				{relativeTime(at)}
			</span>
		</span>
	);
}

function pathOf(page: PageRow, byId: Map<string, PageRow>): string {
	const parts: string[] = [];
	let cursor: string | undefined = page.parent_id;
	const seen = new Set<string>();
	while (cursor && !seen.has(cursor)) {
		seen.add(cursor);
		const parent = byId.get(cursor);
		if (!parent) break;
		parts.unshift(pageTitle(parent));
		cursor = parent.parent_id;
	}
	return parts.join(" / ");
}
