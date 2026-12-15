import { editorDocOf } from "@zyncbase/client/yjs";
import { createYjsDocument } from "@zyncbase/client/yjs/solid";
import {
	type Accessor,
	createEffect,
	createMemo,
	createSignal,
	For,
	Show,
} from "solid-js";
import { createPresence, createQuery, useClient } from "./bindings";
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
	/** The open page; defined for as long as this screen is mounted. */
	page: Accessor<PageRow>;
	pages: Accessor<readonly PageRow[]>;
	byId: Accessor<Map<string, PageRow>>;
	people: Accessor<People>;
	/** Ephemeral presence-dealt colors, keyed by user id. */
	colorOf: Accessor<Map<string, string>>;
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

export function PageScreen(props: PageScreenProps) {
	const client = useClient();
	const [openError, setOpenError] = createSignal<string | null>(null);
	const [title, setTitle] = createSignal(props.page().title);
	const [iconOpen, setIconOpen] = createSignal(false);
	const [historyOpen, setHistoryOpen] = createSignal(false);
	let pendingTitle: {
		pageId: string;
		title: string;
		timer: ReturnType<typeof setTimeout>;
	} | null = null;
	let titleFocused = false;

	const onError = (error: unknown) => {
		setOpenError(errorMessage(error));
	};

	// One provider per open page. Awareness follows the page, so the namespace
	// is switched on connect.
	const yjs = createYjsDocument<ZyncBaseSchema, never, ZyncBasePresence>(
		() => props.page().id,
		() => ({
			collections,
			onError,
			awareness: {
				namespace: pageNamespace(props.page().id),
				preset: yjsAwarenessPreset,
			},
		}),
	);

	// The change log records the writer's id, so the newest row names the last
	// person who touched the body. Title and icon writes do not create rows.
	const changes = createQuery("page_changes", () => ({
		where: { document_id: props.page().id },
		orderBy: [{ created_at: "desc" as const }],
		limit: 1,
	}));
	const lastChange = createMemo(() => changes().data[0]);
	const creator = createMemo(() =>
		userOf(props.page().owner_id, props.people()),
	);
	const editor = createMemo(() =>
		userOf(lastChange()?.owner_id, props.people()),
	);

	// The editor opens after the first sync and stays mounted through reconnects.
	const editorDoc = createMemo(() => editorDocOf(yjs().phase, yjs().doc));

	const saveTitle = () => {
		if (pendingTitle === null) return;
		clearTimeout(pendingTitle.timer);
		const { pageId, title } = pendingTitle;
		pendingTitle = null;
		void renamePage(client, pageId, title).catch(onError);
	};

	// A page switch resets the local editor chrome, not the document state.
	createEffect(
		() => props.page().id,
		() => {
			titleFocused = false;
			setOpenError(null);
			saveTitle();
			// The title effect below tracks the title only, so an equal title on
			// another page would keep the previous draft on screen.
			setTitle(props.page().title);
		},
	);

	createEffect(
		() => props.page().title,
		(pageTitleValue) => {
			// A late echo of an older title must not overwrite what is being typed.
			if (!titleFocused) setTitle(pageTitleValue);
		},
	);

	createEffect(
		() => undefined,
		() => () => {
			if (pendingTitle !== null) clearTimeout(pendingTitle.timer);
		},
	);

	const commitTitle = (value: string) => {
		setTitle(value);
		if (pendingTitle !== null) clearTimeout(pendingTitle.timer);
		pendingTitle = {
			pageId: props.page().id,
			title: value,
			timer: setTimeout(saveTitle, 300),
		};
	};

	const createSubPage = async () => {
		const pageId = props.page().id;
		return createPage(client, {
			parentId: pageId,
			position: positionAtEnd(siblingsOf(props.pages(), pageId)),
		});
	};

	// The provider mirrors awareness into presence; peers excludes this user,
	// so the explicit "you" chip below is enough.
	const presence = createPresence();
	const peers = createMemo(() =>
		yjs().provider
			? presence().peers.flatMap(({ userId, data }) =>
					data.user?.name
						? [
								{
									userId,
									name: data.user.name,
									color: dealtColor(props.colorOf(), userId),
								},
							]
						: [],
				)
			: [],
	);
	const localUserId = client.presence.localUserId;
	const myColor = createMemo(() => dealtColor(props.colorOf(), localUserId));
	const caret = createMemo(() => ({
		name: props.session.identity.name,
		color: myColor(),
	}));
	const path = createMemo(() => pathOf(props.page(), props.byId()));
	const errorText = createMemo(
		() => openError() ?? (yjs().error ? errorMessage(yjs().error) : null),
	);

	return (
		<div class="page">
			<div class="page__main">
				<header class="page__bar">
					<span class="page__path">{path()}</span>
					<div class="page__tools">
						<div class="avatars">
							<For each={peers().slice(0, 4)} keyed={(user) => user.userId}>
								{(user) => (
									<span
										class="avatar"
										style={{ "background-color": user().color }}
										title={user().name}
									>
										{initials(user().name)}
									</span>
								)}
							</For>
							<span
								class="avatar avatar--you"
								style={{ "background-color": myColor() }}
								title={`${props.session.identity.name} (you)`}
							>
								{initials(props.session.identity.name)}
							</span>
						</div>
						<button
							type="button"
							class="ghost"
							onClick={() => {
								setHistoryOpen((open) => !open);
							}}
						>
							History
						</button>
					</div>
				</header>

				<div class="page__heading">
					<button
						type="button"
						class="page__icon"
						aria-label="Change icon"
						onClick={() => {
							setIconOpen((open) => !open);
						}}
					>
						{pageIcon(props.page())}
					</button>
					<input
						class="page__title"
						value={title()}
						placeholder="Untitled"
						maxlength={limits.store.pages.title.maxLength}
						onInput={(event) => commitTitle(event.currentTarget.value)}
						onFocus={() => {
							titleFocused = true;
						}}
						onBlur={() => {
							titleFocused = false;
							saveTitle();
						}}
					/>
				</div>
				<div class="page__meta">
					<MetaItem
						at={props.page().created_at}
						verb="Created"
						user={creator()}
						colorOf={props.colorOf}
					/>
					<Show when={lastChange()?.created_at}>
						<span class="page__meta__sep">·</span>
						<MetaItem
							at={lastChange()?.created_at}
							verb="Edited"
							user={editor()}
							colorOf={props.colorOf}
						/>
					</Show>
				</div>
				<Show when={iconOpen()}>
					<div class="icon-picker">
						<For each={ICONS}>
							{(icon) => (
								<button
									type="button"
									onClick={() => {
										setIconOpen(false);
										void client.store
											.set(["pages", props.page().id, "icon"], icon)
											.catch(onError);
									}}
								>
									{icon}
								</button>
							)}
						</For>
					</div>
				</Show>

				<Show when={errorText()}>
					{(message) => <p class="notice notice--error">{message()}</p>}
				</Show>

				<Show
					when={editorDoc()}
					fallback={
						<Show when={!yjs().error}>
							<p class="muted">Opening “{pageTitle(props.page())}”…</p>
						</Show>
					}
				>
					{(doc) => (
						<DocEditor
							doc={doc()}
							provider={yjs().provider}
							pages={props.byId()}
							identity={caret()}
							onNavigate={props.onNavigate}
							createSubPage={createSubPage}
							onError={onError}
						/>
					)}
				</Show>
			</div>

			<Show when={historyOpen()}>
				<HistoryPanel
					pageId={() => props.page().id}
					byId={props.byId}
					people={props.people}
					identity={caret()}
					onClose={() => setHistoryOpen(false)}
					onNavigate={props.onNavigate}
					onError={onError}
				/>
			</Show>
		</div>
	);
}

/** A slow ticking clock so relative labels advance while the page is idle. */
function createIdleClock(): Accessor<number> {
	const [tick, setTick] = createSignal(0);
	createEffect(
		() => undefined,
		() => {
			const timer = setInterval(() => setTick((value) => value + 1), 30_000);
			return () => clearInterval(timer);
		},
		{ ssrSource: "client" },
	);
	return tick;
}

/** One "who and when" item; the name is omitted when the owner has no profile. */
function MetaItem(props: {
	at: number | undefined;
	verb: "Created" | "Edited";
	user: UserRow | undefined;
	/** Presence-dealt colors; offline people fall back to neutral grey. */
	colorOf: Accessor<Map<string, string>>;
}) {
	const clock = createIdleClock();
	const label = createMemo(() => {
		clock();
		const at = props.at;
		if (!at) return null;
		const user = props.user;
		const who = user?.name
			? `${props.verb === "Created" ? `${user.name} created` : `Edited by ${user.name}`} `
			: `${props.verb} `;
		return { at, user, who };
	});
	return (
		<Show when={label()}>
			{(current) => (
				<span class="page__meta__item">
					<Show when={current().user?.name}>
						<span
							class="avatar"
							style={{
								"background-color":
									props.colorOf().get(current().user?.id ?? "") ?? "#999999",
							}}
							title={current().user?.name}
						>
							{initials(current().user?.name ?? "")}
						</span>
					</Show>
					{current().who}
					<span title={new Date(current().at / 1000).toLocaleString()}>
						{relativeTime(current().at)}
					</span>
				</span>
			)}
		</Show>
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
