import { afterAll, beforeAll, describe, expect, test } from "bun:test";
import { GlobalRegistrator } from "@happy-dom/global-registrator";

GlobalRegistrator.register();

const { Editor } = await import("@tiptap/core");
const { default: StarterKit } = await import("@tiptap/starter-kit");
const { default: Collaboration } = await import(
	"@tiptap/extension-collaboration"
);
const { default: TaskList } = await import("@tiptap/extension-task-list");
const { default: TaskItem } = await import("@tiptap/extension-task-item");
const { publishPageTitles, SubPage } = await import("./editor/subpage");
const { DocEditor } = await import("./editor/DocEditor");
const { MarkButtons } = await import("./editor/MarkButtons");
const { render } = await import("@solidjs/web");
const { createComponent, flush } = await import("solid-js");
const { fireEvent } = await import("@testing-library/dom");
const { cursorFromPresence, cursorToPresence } = await import(
	"@zyncbase/client/yjs"
);
const { default: CollaborationCaret } = await import(
	"@tiptap/extension-collaboration-caret"
);
const awarenessLib = await import("y-protocols/awareness");
const Y = await import("yjs");

const navigated: string[] = [];

function editorFor(doc: InstanceType<typeof Y.Doc>) {
	const element = document.createElement("div");
	document.body.append(element);
	return new Editor({
		element,
		extensions: [
			StarterKit.configure({ undoRedo: false, heading: { levels: [1, 2, 3] } }),
			TaskList,
			TaskItem.configure({ nested: true }),
			Collaboration.configure({ document: doc }),
			SubPage.configure({ onNavigate: (id) => navigated.push(id) }),
		],
	});
}

describe("editor wiring", () => {
	test("content lands in the Y.Doc and reaches a peer", () => {
		const docA = new Y.Doc();
		const docB = new Y.Doc();
		const a = editorFor(docA);
		a.commands.setContent(
			"<h2>Merging</h2><p>Two windows, one paragraph.</p><ul><li><p>a task</p></li></ul>",
		);
		const text = JSON.stringify(docA.getXmlFragment("default").toJSON());
		expect(text).toContain("Two windows, one paragraph.");

		Y.applyUpdate(docB, Y.encodeStateAsUpdate(docA));
		const b = editorFor(docB);
		expect(b.getText()).toContain("Two windows, one paragraph.");

		b.destroy();
		a.destroy();
		docA.destroy();
		docB.destroy();
	});

	test("the sub-page node renders and navigates", () => {
		const doc = new Y.Doc();
		const editor = editorFor(doc);
		editor.commands.setSubPage({ pageId: "page-9" });
		const node = document.querySelector<HTMLElement>(".sub-page");
		expect(node?.dataset.subPage).toBe("page-9");
		node?.click();
		expect(navigated).toEqual(["page-9"]);
		editor.destroy();
		doc.destroy();
	});

	test("sub-page titles follow the latest page map", () => {
		const doc = new Y.Doc();
		publishPageTitles(new Map());
		const editor = editorFor(doc);
		editor.commands.setSubPage({ pageId: "p1" });
		const title = () =>
			editor.view.dom.querySelector(".sub-page__title")?.textContent;
		expect(title()).toBe("Missing page");

		const row = (id: string, text: string) => ({
			id,
			owner_id: "u0",
			created_at: 1,
			updated_at: 1,
			title: text,
			position: 1000,
			compaction_version: 0,
		});
		publishPageTitles(new Map([["p1", row("p1", "Real title")]]));
		expect(title()).toBe("Real title");

		publishPageTitles(new Map([["p1", row("p1", "Renamed")]]));
		expect(title()).toBe("Renamed");

		editor.destroy();
		// A destroyed view must not be touched by later publishes.
		expect(() => publishPageTitles(new Map())).not.toThrow();
		doc.destroy();
	});

	// The reported crash: a caret published on an empty non-text node is a root
	// type ID with no item. Dropping the type made every peer throw
	// "Unexpected case" on the next transaction.
	test("a cursor restored from presence does not break a transaction", () => {
		const doc = new Y.Doc();
		// Awareness takes its client id from the doc, so the "remote" peer needs
		// its own document to be a different client.
		const remoteDoc = new Y.Doc();
		const awareness = new awarenessLib.Awareness(doc);
		const remote = new awarenessLib.Awareness(remoteDoc);
		expect(remote.clientID).not.toBe(awareness.clientID);
		remote.on(
			"update",
			({
				added,
				updated,
				removed,
			}: {
				added: number[];
				updated: number[];
				removed: number[];
			}) => {
				awarenessLib.applyAwarenessUpdate(
					awareness,
					awarenessLib.encodeAwarenessUpdate(remote, [
						...added,
						...updated,
						...removed,
					]),
					"remote",
				);
			},
		);
		const element = document.createElement("div");
		document.body.append(element);
		const editor = new Editor({
			element,
			extensions: [
				StarterKit.configure({ undoRedo: false }),
				Collaboration.configure({ document: doc }),
				CollaborationCaret.configure({
					provider: { awareness },
					user: { name: "Ada", color: "#c96a4b" },
				}),
			],
		});

		const emptyNode = {
			anchor: { type: { client: 99, clock: 0 }, assoc: 0 },
			head: { type: { client: 99, clock: 0 }, assoc: 0 },
		};
		const payload = cursorToPresence(emptyNode);
		expect(payload).not.toBeNull();
		const restored = cursorFromPresence(payload);
		expect(restored).toEqual(emptyNode);
		remote.setLocalState({
			user: { name: "Grace", color: "#4d74a8" },
			cursor: restored,
		});

		expect(() => editor.commands.insertContent("hello")).not.toThrow();
		expect(editor.getText()).toContain("hello");

		editor.destroy();
		awareness.destroy();
		remote.destroy();
		doc.destroy();
		remoteDoc.destroy();
	});

	test("the selection toolbar toggles marks that reach the doc", () => {
		const doc = new Y.Doc();
		const editor = editorFor(doc);
		editor.commands.setContent("<p>Hello world</p>");
		editor.commands.selectAll();

		const host = document.createElement("div");
		document.body.append(host);
		const dispose = render(
			() => createComponent(MarkButtons, { editor: () => editor }),
			host,
		);
		flush();
		const buttons = [
			...host.querySelectorAll<HTMLButtonElement>(".bubble__button"),
		];
		expect(buttons.map((button) => button.title)).toEqual([
			"Bold (⌘B)",
			"Italic (⌘I)",
			"Underline (⌘U)",
			"Strikethrough",
			"Inline code",
		]);

		fireEvent.click(buttons[0] as HTMLButtonElement);
		expect(editor.isActive("bold")).toBe(true);
		expect(editor.getHTML()).toContain("<strong>");

		fireEvent.click(buttons[1] as HTMLButtonElement);
		expect(editor.getHTML()).toMatch(/<em><strong>|<strong><em>/);

		const marks = JSON.stringify(doc.getXmlFragment("default").toJSON());
		expect(marks).toContain("bold");
		expect(marks).toContain("italic");

		dispose();
		host.remove();
		editor.destroy();
		doc.destroy();
	});

	test("the selection toolbar starts hidden and toggles with the selection", async () => {
		const doc = new Y.Doc();
		const paragraph = new Y.XmlElement("paragraph");
		doc.getXmlFragment("default").insert(0, [paragraph]);
		paragraph.insert(0, [new Y.XmlText("Hello world")]);
		const host = document.createElement("div");
		document.body.append(host);
		const dispose = render(
			() =>
				createComponent(DocEditor, {
					doc,
					provider: null,
					pages: new Map(),
					identity: { name: "Ada", color: "#c96a4b" },
					onNavigate: () => {},
					createSubPage: async () => null,
					onError: () => {},
				}),
			host,
		);
		flush();
		const bubble = host.querySelector<HTMLElement>(".bubble");
		expect(bubble?.style.visibility).toBe("hidden");
		expect(bubble?.style.position).toBe("absolute");
		expect(bubble?.style.width).toBe("max-content");

		// BubbleMenu is configured with updateDelay 80; wait past it and the
		// async positioning before asserting.
		const settle = () => new Promise((resolve) => setTimeout(resolve, 150));
		const prose = host.querySelector<HTMLElement>(".prose");
		prose?.focus();
		const textNode = prose?.querySelector("p")?.firstChild as Text;
		const selection = window.getSelection();
		const range = document.createRange();
		range.setStart(textNode, 0);
		range.setEnd(textNode, 5);
		selection?.removeAllRanges();
		selection?.addRange(range);
		document.dispatchEvent(new Event("selectionchange"));
		await settle();
		expect(bubble?.style.visibility).toBe("visible");

		selection?.collapse(textNode, 5);
		document.dispatchEvent(new Event("selectionchange"));
		await settle();
		expect(bubble?.style.visibility).toBe("hidden");

		dispose();
		host.remove();
		doc.destroy();
	});
});

afterAll(() => {
	GlobalRegistrator.unregister();
});

beforeAll(() => {});
