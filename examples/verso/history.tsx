import {
	type Accessor,
	createEffect,
	createMemo,
	createSignal,
	Show,
} from "solid-js";
import * as Y from "yjs";
import { createQuery } from "./bindings";
import { DocEditor } from "./editor/DocEditor";
import { assembleChanges } from "./history-data";
import {
	type CaretIdentity,
	type PageRow,
	type People,
	userOf,
} from "./shared";

const HISTORY_LIMIT = 200;
/** Five seconds in microseconds: a gap means the page is older than this log. */
const PAGE_GAP_US = 5_000_000;

function when(at: number): string {
	return new Date(at / 1000).toLocaleTimeString([], {
		hour: "2-digit",
		minute: "2-digit",
		second: "2-digit",
	});
}

export interface HistoryPanelProps {
	pageId: Accessor<string>;
	byId: Accessor<Map<string, PageRow>>;
	people: Accessor<People>;
	identity: CaretIdentity;
	onClose: () => void;
	onNavigate: (pageId: string) => void;
	onError: (error: unknown) => void;
}

export function HistoryPanel(props: HistoryPanelProps) {
	const changes = createQuery("page_changes", () => ({
		where: { document_id: props.pageId() },
		orderBy: [{ created_at: "desc" as const }],
		limit: HISTORY_LIMIT,
	}));
	const entries = createMemo(() =>
		assembleChanges([...changes().data].reverse()),
	);
	const [index, setIndex] = createSignal(0);
	// Follow new changes only while the user is at the newest one; someone
	// scrubbing through the past keeps their position.
	let following = true;
	createEffect(
		() => entries().length,
		(length) => {
			setIndex((current) => {
				const last = Math.max(length - 1, 0);
				return following ? last : Math.min(current, last);
			});
		},
	);

	const [preview, setPreview] = createSignal<Y.Doc | null>(null);
	createEffect(
		() => [entries(), index()] as const,
		([currentEntries, currentIndex]) => {
			const doc = new Y.Doc();
			for (const entry of currentEntries.slice(0, currentIndex + 1)) {
				Y.applyUpdate(doc, entry.bytes, "history");
			}
			setPreview(doc);
			return () => doc.destroy();
		},
	);

	const pageStart = createMemo(
		() => props.byId().get(props.pageId())?.created_at ?? 0,
	);
	const incomplete = createMemo(() => {
		const currentEntries = entries();
		const earliest = currentEntries[0]?.at ?? 0;
		const start = pageStart();
		return (
			changes().data.length >= HISTORY_LIMIT ||
			(start > 0 && earliest > 0 && earliest - start > PAGE_GAP_US)
		);
	});
	const current = createMemo(() => entries()[index()]);
	const author = createMemo(() => {
		const entry = current();
		return entry ? userOf(entry.ownerId, props.people()) : undefined;
	});
	const heading = createMemo(() => {
		const currentEntries = entries();
		const entry = current();
		if (currentEntries.length === 0) return "No retained changes yet.";
		const name = author()?.name;
		return `${index() + 1} of ${currentEntries.length} changes${
			entry ? ` · ${when(entry.at)}` : ""
		}${name ? ` · ${name}` : ""}`;
	});

	return (
		<aside class="history">
			<header class="history__head">
				<div>
					<h2>History</h2>
					<p>{heading()}</p>
				</div>
				<button type="button" class="ghost" onClick={() => props.onClose()}>
					Close
				</button>
			</header>
			<Show when={entries().length > 1}>
				<input
					class="history__slider"
					type="range"
					min={0}
					max={entries().length - 1}
					value={index()}
					onInput={(event) => {
						const next = Number(event.currentTarget.value);
						following = next >= entries().length - 1;
						setIndex(next);
					}}
				/>
			</Show>
			<Show when={incomplete()}>
				<p class="history__note">
					This preview starts from the oldest loaded change. Earlier history is
					either compacted away or beyond the newest {HISTORY_LIMIT} changes.
				</p>
			</Show>
			<div class="history__preview">
				<Show
					when={entries().length > 0 ? preview() : null}
					fallback={<p class="muted">Type in the page, then come back.</p>}
				>
					{(doc) => (
						<DocEditor
							doc={doc()}
							provider={null}
							pages={props.byId()}
							identity={props.identity}
							readOnly
							onNavigate={props.onNavigate}
							createSubPage={async () => null}
							onError={props.onError}
						/>
					)}
				</Show>
			</div>
		</aside>
	);
}
