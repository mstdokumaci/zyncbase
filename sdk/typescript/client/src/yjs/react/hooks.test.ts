import { GlobalRegistrator } from "@happy-dom/global-registrator";

if (!GlobalRegistrator.isRegistered) {
	GlobalRegistrator.register();
}

import { afterEach, describe, expect, test } from "bun:test";
import type { ReactNode } from "react";
import { Activity, act, createElement, StrictMode } from "react";
import * as Y from "yjs";

import { createZyncBaseReact } from "../../react/index.js";
import { asClient, FakeClient } from "../test-helpers.js";
import { useYjsDocument } from "./index.js";

// Dynamic imports run after happy-dom globals exist.
const { cleanup, render, renderHook, waitFor } = await import(
	"@testing-library/react"
);

/** `renderHook` publishes `result.current` from a passive effect; flush it. */
async function waitForResult(predicate: () => boolean): Promise<void> {
	await waitFor(() => {
		expect(predicate()).toBe(true);
	});
	await act(async () => {});
}

afterEach(() => {
	cleanup();
});

const DOC_ID = "doc-1";

function seededClient(documentIds: string[] = [DOC_ID]): FakeClient {
	const client = new FakeClient();
	for (const documentId of documentIds) {
		client.store.seed("yjs_documents", documentId, {
			compaction_version: 0,
		});
	}
	return client;
}

const { ZyncBaseProvider } = createZyncBaseReact();

function wrapperFor(client: FakeClient) {
	return ({ children }: { children: ReactNode }) =>
		createElement(ZyncBaseProvider, { client: asClient(client) }, children);
}

describe("useYjsDocument", () => {
	test("connects through <ZyncBaseProvider> and reports the synced document", async () => {
		const client = seededClient();
		const { result } = renderHook(() => useYjsDocument(DOC_ID), {
			wrapper: wrapperFor(client),
		});

		await waitForResult(() => result.current.phase === "ready");
		expect(result.current.doc).toBeInstanceOf(Y.Doc);
		expect(result.current.provider?.documentId).toBe(DOC_ID);
		expect(result.current.provider?.status).toBe("connected");
		expect(result.current.phase).toBe("ready");
		expect(result.current.error).toBeNull();
		expect(client.presenceNamespace).toBe("public");
	});

	test("accepts an explicit client without a provider", async () => {
		const client = seededClient();
		const { result } = renderHook(() =>
			useYjsDocument(DOC_ID, {
				client: asClient(client),
			}),
		);

		await waitForResult(() => result.current.phase === "ready");
		expect(result.current.provider?.documentId).toBe(DOC_ID);
	});

	test("skips a null id or a disabled document without a client", () => {
		const noClient = renderHook(() => useYjsDocument(null));
		expect(noClient.result.current.doc).toBeNull();
		expect(noClient.result.current.phase).toBe("idle");
		noClient.unmount();

		const disabled = renderHook(() =>
			useYjsDocument(DOC_ID, { enabled: false }),
		);
		expect(disabled.result.current.doc).toBeNull();
		expect(disabled.result.current.provider).toBeNull();
	});

	test("throws the provider error when enabled without a client", () => {
		expect(() => renderHook(() => useYjsDocument(DOC_ID))).toThrow(
			/ZyncBase React hooks must be used inside <ZyncBaseProvider/,
		);
	});

	test("enabled pauses and resumes the same document", async () => {
		const client = seededClient();
		const seen: Array<Y.Doc | null> = [];
		const { result, rerender } = renderHook(
			({ enabled }: { enabled: boolean }) => {
				const state = useYjsDocument(DOC_ID, {
					client: asClient(client),
					enabled,
				});
				seen.push(state.doc);
				return state;
			},
			{ initialProps: { enabled: true } },
		);
		await waitForResult(() => result.current.phase === "ready");
		const doc = result.current.doc;

		rerender({ enabled: false });
		expect(result.current).toMatchObject({ phase: "idle", doc: null });

		// Resuming keeps the editor's document from the first render on.
		seen.length = 0;
		rerender({ enabled: true });
		await waitForResult(() => result.current.phase === "ready");
		expect(seen.every((each) => each === doc)).toBe(true);
	});

	test("inline options keep the same document across re-renders", async () => {
		const client = seededClient();
		const render = () =>
			renderHook(
				({ userId }: { userId: string }) =>
					useYjsDocument(DOC_ID, {
						client: asClient(client),
						collections: {
							documents: "yjs_documents",
							snapshots: "yjs_snapshots",
							updates: "yjs_updates",
						},
						onError: () => {},
						awareness: {
							namespace: "verse:page-1",
							toPresence: (state) => ({ ...state, userId }),
							fromPresence: (data) => data,
						},
					}),
				{ initialProps: { userId: "u1" } },
			);

		const { result, rerender } = render();
		await waitForResult(() => result.current.phase === "ready");
		const doc = result.current.doc;

		rerender({ userId: "u2" });
		rerender({ userId: "u3" });

		expect(result.current.doc).toBe(doc);
		expect(client.setPresenceNamespaceCalls).toBe(1);
	});

	test("a document id change never exposes the previous document", async () => {
		const client = seededClient([DOC_ID, "doc-2"]);
		let documentId = DOC_ID;
		const seen: Array<{ doc: Y.Doc | null; phase: string }> = [];
		const { result, rerender } = renderHook(() => {
			const state = useYjsDocument(documentId, {
				client: asClient(client),
				collections: { documents: "yjs_documents" },
			});
			seen.push({ doc: state.doc, phase: state.phase });
			return state;
		});

		expect(seen[0]?.phase).toBe("loading");
		await waitForResult(() => result.current.phase === "ready");
		const first = result.current.doc;
		expect(first).toBeInstanceOf(Y.Doc);
		seen.length = 0;

		documentId = "doc-2";
		rerender({});
		expect(seen.map(({ doc }) => doc)).not.toContain(first);

		await waitForResult(() => result.current.phase === "ready");
		expect(result.current.doc).not.toBe(first);
		expect(result.current.provider?.documentId).toBe("doc-2");
	});

	test("an option change never exposes the previous document", async () => {
		const client = seededClient();
		let writeDebounceMs = 10;
		const seen: Array<Y.Doc | null> = [];
		const { result, rerender } = renderHook(() => {
			const state = useYjsDocument(DOC_ID, {
				client: asClient(client),
				writeDebounceMs,
			});
			seen.push(state.doc);
			return state;
		});
		await waitForResult(() => result.current.phase === "ready");
		const first = result.current.doc;
		seen.length = 0;

		writeDebounceMs = 20;
		rerender({});
		expect(seen).not.toContain(first);
		await waitForResult(() => result.current.phase === "ready");
		expect(result.current.doc).not.toBe(first);
	});

	test("unmount destroys the document", async () => {
		const client = seededClient();
		const { result, unmount } = renderHook(() =>
			useYjsDocument(DOC_ID, { client: asClient(client) }),
		);

		await waitForResult(() => result.current.phase === "ready");
		const doc = result.current.doc;
		unmount();
		expect(doc?.isDestroyed).toBe(true);
	});

	test("StrictMode remount leaves one live document", async () => {
		const client = seededClient();
		const { result } = renderHook(() => useYjsDocument(DOC_ID), {
			wrapper: ({ children }) =>
				createElement(
					StrictMode,
					null,
					createElement(
						ZyncBaseProvider,
						{ client: asClient(client) },
						children,
					),
				),
		});

		await waitForResult(() => result.current.phase === "ready");
		expect(result.current.doc).toBeInstanceOf(Y.Doc);
		expect(result.current.doc?.isDestroyed).toBe(false);
		expect(result.current.provider?.status).toBe("connected");
	});

	test("the latest onError receives errors while synced", async () => {
		const client = seededClient();
		const errors: string[] = [];
		const { result, rerender } = renderHook(
			({ tag }: { tag: string }) =>
				useYjsDocument(DOC_ID, {
					client: asClient(client),
					onError: () => errors.push(tag),
				}),
			{ initialProps: { tag: "first" } },
		);
		await waitForResult(() => result.current.phase === "ready");
		rerender({ tag: "latest" });

		client.store.pauseNextSet = true;
		client.store.failPausedSet = "PERMISSION_DENIED";
		result.current.doc?.getText("errors").insert(0, "x");
		await waitForResult(() => client.store.pausedSetCount === 1);
		await act(async () => {
			client.store.releaseSets();
		});
		await waitForResult(() => errors.length === 1);
		expect(errors).toEqual(["latest"]);
	});

	test("explicit client does not subscribe to ZyncBaseProvider context changes", async () => {
		const explicit = seededClient();
		const providerA = seededClient();
		const providerB = seededClient();
		let renders = 0;
		let phase = "idle";

		function Probe() {
			renders += 1;
			phase = useYjsDocument(DOC_ID, { client: asClient(explicit) }).phase;
			return null;
		}

		const probe = createElement(Probe);
		const tree = render(
			createElement(ZyncBaseProvider, { client: asClient(providerA) }, probe),
		);
		await waitForResult(() => phase === "ready");
		const settledRenders = renders;

		tree.rerender(
			createElement(ZyncBaseProvider, { client: asClient(providerB) }, probe),
		);
		expect(renders).toBe(settledRenders);
	});

	test("enabled pauses and resumes the same document with a provider client", async () => {
		const client = seededClient();
		const seen: Array<Y.Doc | null> = [];
		const { result, rerender } = renderHook(
			({ enabled }: { enabled: boolean }) => {
				const state = useYjsDocument(DOC_ID, { enabled });
				seen.push(state.doc);
				return state;
			},
			{ initialProps: { enabled: true }, wrapper: wrapperFor(client) },
		);
		await waitForResult(() => result.current.phase === "ready");
		const doc = result.current.doc;

		rerender({ enabled: false });
		expect(result.current).toMatchObject({ phase: "idle", doc: null });

		seen.length = 0;
		rerender({ enabled: true });
		await waitForResult(() => result.current.phase === "ready");
		expect(seen.every((each) => each === doc)).toBe(true);
	});

	test("Activity hidden destroys the document and reveal syncs a fresh live document", async () => {
		const client = seededClient();
		const seen: Array<{ doc: Y.Doc | null; phase: string }> = [];

		function Probe() {
			const state = useYjsDocument(DOC_ID);
			seen.push({ doc: state.doc, phase: state.phase });
			return null;
		}

		const tree = render(
			createElement(
				ZyncBaseProvider,
				{ client: asClient(client) },
				createElement(Activity, { mode: "visible" }, createElement(Probe)),
			),
		);
		await waitForResult(() => seen.at(-1)?.phase === "ready");
		const first = seen.at(-1)?.doc;
		expect(first).toBeInstanceOf(Y.Doc);

		tree.rerender(
			createElement(
				ZyncBaseProvider,
				{ client: asClient(client) },
				createElement(Activity, { mode: "hidden" }, createElement(Probe)),
			),
		);
		await waitFor(() => expect(first?.isDestroyed).toBe(true));

		seen.length = 0;
		tree.rerender(
			createElement(
				ZyncBaseProvider,
				{ client: asClient(client) },
				createElement(Activity, { mode: "visible" }, createElement(Probe)),
			),
		);
		await waitForResult(() => seen.at(-1)?.phase === "ready");
		expect(seen.map(({ doc }) => doc)).not.toContain(first);
		const second = seen.at(-1)?.doc;
		expect(second).toBeInstanceOf(Y.Doc);
		expect(second?.isDestroyed).toBe(false);
		expect(second).not.toBe(first);
	});
});
