import type { Editor } from "@tiptap/core";
import { type Accessor, createEffect, createSignal, For } from "solid-js";

const MARKS = [
	{ name: "bold", glyph: "B", title: "Bold (⌘B)", className: "mark-bold" },
	{
		name: "italic",
		glyph: "I",
		title: "Italic (⌘I)",
		className: "mark-italic",
	},
	{
		name: "underline",
		glyph: "U",
		title: "Underline (⌘U)",
		className: "mark-underline",
	},
	{
		name: "strike",
		glyph: "S",
		title: "Strikethrough",
		className: "mark-strike",
	},
	{
		name: "code",
		glyph: "</>",
		title: "Inline code",
		className: "mark-code mark-code--last",
	},
] as const;

type MarkName = (typeof MARKS)[number]["name"];

type MarkState = Record<MarkName, boolean>;

const NO_MARKS: MarkState = {
	bold: false,
	italic: false,
	underline: false,
	strike: false,
	code: false,
};

/**
 * Notion's inline formatting buttons. The floating container and its
 * positioning are Tiptap's core BubbleMenu extension (see DocEditor); this
 * component only renders the buttons and tracks the active marks.
 */
export function MarkButtons(props: { editor: Accessor<Editor | null> }) {
	const [active, setActive] = createSignal<MarkState>(NO_MARKS);
	createEffect(
		() => props.editor(),
		(editor) => {
			if (!editor) return;
			const update = () => {
				setActive({
					bold: editor.isActive("bold"),
					italic: editor.isActive("italic"),
					underline: editor.isActive("underline"),
					strike: editor.isActive("strike"),
					code: editor.isActive("code"),
				});
			};
			update();
			editor.on("transaction", update);
			editor.on("selectionUpdate", update);
			return () => {
				editor.off("transaction", update);
				editor.off("selectionUpdate", update);
			};
		},
		{ ssrSource: "client" },
	);

	return (
		<For each={MARKS}>
			{(mark) => (
				<button
					type="button"
					title={mark.title}
					aria-label={mark.title}
					aria-pressed={active()[mark.name] ? "true" : "false"}
					class={`bubble__button ${mark.className}${
						active()[mark.name] ? " is-active" : ""
					}`}
					onClick={() => {
						props.editor()?.chain().focus().toggleMark(mark.name).run();
					}}
				>
					{mark.glyph}
				</button>
			)}
		</For>
	);
}
