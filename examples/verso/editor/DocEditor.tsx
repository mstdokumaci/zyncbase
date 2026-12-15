import { Editor } from "@tiptap/core";
import BubbleMenu from "@tiptap/extension-bubble-menu";
import Collaboration from "@tiptap/extension-collaboration";
import CollaborationCaret from "@tiptap/extension-collaboration-caret";
import Placeholder from "@tiptap/extension-placeholder";
import TaskItem from "@tiptap/extension-task-item";
import TaskList from "@tiptap/extension-task-list";
import StarterKit from "@tiptap/starter-kit";
import type { ZyncBaseYjsProvider } from "@zyncbase/client/yjs";
import { createEffect, createSignal, Show } from "solid-js";
import type * as Y from "yjs";
import type { ZyncBasePresence, ZyncBaseSchema } from "../schema-types";
import type { CaretIdentity, PageRow } from "../shared";
import { MarkButtons } from "./MarkButtons";
import { SlashCommand, SlashMenu, SlashMenuController } from "./slash";
import { publishPageTitles, SubPage } from "./subpage";

export type PageProvider = ZyncBaseYjsProvider<
	ZyncBaseSchema,
	never,
	ZyncBasePresence
>;

export interface DocEditorProps {
	doc: Y.Doc;
	provider: PageProvider | null;
	pages: Map<string, PageRow>;
	identity: CaretIdentity;
	readOnly?: boolean;
	onNavigate: (pageId: string) => void;
	createSubPage: () => Promise<string | null>;
	onError: (error: unknown) => void;
}

function caretElement(user: Record<string, unknown>): HTMLElement {
	const caret = document.createElement("span");
	caret.className = "caret";
	caret.style.borderColor = String(user.color ?? "#999");
	const label = document.createElement("span");
	label.className = "caret__label";
	label.style.backgroundColor = String(user.color ?? "#999");
	label.textContent = String(user.name ?? "Someone");
	caret.append(label);
	return caret;
}

export function DocEditor(props: DocEditorProps) {
	const controller = new SlashMenuController();
	let editorMount: HTMLDivElement | undefined;
	let bubbleMount: HTMLDivElement | undefined;
	const [editor, setEditor] = createSignal<Editor | null>(null);

	// The editor is rebuilt when its document, provider, or editability
	// changes; the previous instance is destroyed by the effect cleanup.
	// Callbacks are read through props at call time, so their identity never
	// forces a rebuild. The assigned color changes whenever the presence
	// roster changes, and recolors in place via updateUser below.
	createEffect(
		() => [props.doc, props.provider, props.readOnly ?? false] as const,
		([doc, provider, readOnly]) => {
			if (!editorMount) return;
			const base = [
				StarterKit.configure({
					// Yjs owns undo history; a second history stack would diverge.
					undoRedo: false,
					heading: { levels: [1, 2, 3] },
					// Clicking a link while editing should place the caret, not navigate.
					link: { openOnClick: false },
				}),
				TaskList,
				TaskItem.configure({ nested: true }),
				Collaboration.configure({ document: doc }),
				SubPage.configure({
					onNavigate: (pageId: string) => props.onNavigate(pageId),
				}),
			];
			const extensions = readOnly
				? base
				: [
						...base,
						Placeholder.configure({
							placeholder: "Write something, or type / for a block",
						}),
						SlashCommand.configure({
							controller,
							createSubPage: () => props.createSubPage(),
							onError: (error) => props.onError(error),
						}),
						...(provider?.awareness
							? [
									CollaborationCaret.configure({
										provider,
										user: { ...props.identity },
										render: caretElement,
										selectionRender: (user: Record<string, unknown>) => ({
											class: "caret-selection",
											style: `background-color: ${String(user.color ?? "#999")}26`,
										}),
									}),
								]
							: []),
						// The bubble menu element is rendered below and is mounted by
						// the time effects run; the core extension positions and hides it.
						...(bubbleMount
							? [
									BubbleMenu.configure({
										element: bubbleMount,
										updateDelay: 80,
									}),
								]
							: []),
					];
			const instance = new Editor({
				element: editorMount,
				extensions,
				editable: !readOnly,
				editorProps: { attributes: { class: "prose" } },
			});
			setEditor(instance);
			return () => {
				instance.destroy();
				setEditor(null);
			};
		},
		{ ssrSource: "client" },
	);

	createEffect(
		() => props.pages,
		(pages) => {
			publishPageTitles(pages);
		},
	);

	createEffect(
		() =>
			[
				props.identity.name,
				props.identity.color,
				props.readOnly ?? false,
			] as const,
		([name, color, readOnly]) => {
			if (readOnly) return;
			editor()?.commands.updateUser({ name, color });
		},
	);

	return (
		<>
			<div
				ref={(element) => {
					editorMount = element;
				}}
			/>
			<Show when={!(props.readOnly ?? false)}>
				<SlashMenu controller={controller} />
				<div
					class="bubble"
					// Tiptap measures before setting position/width and only sets
					// visibility after the first selection; start with the final layout.
					style={{
						visibility: "hidden",
						position: "absolute",
						width: "max-content",
					}}
					ref={(element) => {
						bubbleMount = element;
					}}
				>
					<MarkButtons editor={editor} />
				</div>
			</Show>
		</>
	);
}
