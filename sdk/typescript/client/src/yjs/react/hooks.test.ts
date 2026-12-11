import { GlobalRegistrator } from "@happy-dom/global-registrator";

if (!GlobalRegistrator.isRegistered) {
	GlobalRegistrator.register();
}

import { afterEach, describe, expect, test } from "bun:test";
import type { ReactNode } from "react";
import { act, createElement, StrictMode } from "react";
import * as Y from "yjs";

import { createZyncBaseReact } from "../../react/index.js";
import { YjsDocumentNotFoundError } from "../provider.js";
import { asClient, FakeClient } from "../test-helpers.js";
import { editorDocOf, useYjsDocument } from "./index.js";

// Dynamic imports run after happy-dom globals exist.
const { cleanup, renderHook, waitFor } = await import("@testing-library/react");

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

	test("disabling pauses and flushes buffered edits on re-enable", async () => {
		const client = seededClient();
		const { result, rerender } = renderHook(
			({ enabled }: { enabled: boolean }) =>
				useYjsDocument(DOC_ID, {
					client: asClient(client),
					enabled,
					writeDebounceMs: 10_000,
				}),
			{ initialProps: { enabled: true } },
		);

		await waitForResult(() => result.current.phase === "ready");
		const doc = result.current.doc;
		expect(doc).toBeInstanceOf(Y.Doc);
		doc?.getText("scratch").insert(0, "buffered");

		rerender({ enabled: false });
		expect(result.current.doc).toBeNull();
		expect(result.current.provider).toBeNull();
		expect(await client.store.query("yjs_updates")).toHaveLength(0);

		rerender({ enabled: true });
		await waitFor(async () => {
			expect((await client.store.query("yjs_updates")).length).toBeGreaterThan(
				0,
			);
		});
		await waitForResult(() => result.current.phase === "ready");
		expect(result.current.doc).toBe(doc);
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

	test("a new document id replaces the document", async () => {
		const client = seededClient([DOC_ID, "doc-2"]);
		let documentId = DOC_ID;
		const { result, rerender } = renderHook(
			() =>
				useYjsDocument(documentId, {
					client: asClient(client),
					collections: { documents: "yjs_documents" },
				}),
			{ initialProps: {} },
		);

		await waitForResult(() => result.current.phase === "ready");
		const first = result.current.doc;

		documentId = "doc-2";
		rerender({});

		await waitForResult(() => result.current.phase === "ready");
		expect(result.current.doc).not.toBe(first);
		expect(result.current.provider?.documentId).toBe("doc-2");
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

	test("surfaces provider errors", async () => {
		const client = new FakeClient();
		const { result } = renderHook(() =>
			useYjsDocument(DOC_ID, { client: asClient(client) }),
		);

		await waitForResult(() => result.current.error !== null);
		expect(result.current.error).toBeInstanceOf(YjsDocumentNotFoundError);
		expect(result.current.phase).toBe("failed");
		expect(result.current.doc).toBeNull();
		expect(result.current.provider).toBeNull();
	});

	test("keeps the document when a retryable error lands while disconnected", async () => {
		const client = seededClient();
		const { result } = renderHook(() =>
			useYjsDocument(DOC_ID, { client: asClient(client) }),
		);

		await waitForResult(() => result.current.phase === "ready");
		const doc = result.current.doc;

		// Hold a write in flight, drop the client, then fail that write. The
		// provider retries it, so the local doc must stay usable.
		client.store.pauseNextSet = true;
		client.store.failPausedSet = "CONNECTION_FAILED";
		doc?.getText("offline").insert(0, "buffered");
		await waitForResult(() => client.store.pausedSetCount === 1);

		await act(async () => {
			client.disconnect();
		});
		await waitForResult(() => result.current.phase === "reconnecting");
		await act(async () => {
			client.store.releaseSets();
		});

		await waitForResult(() => result.current.error !== null);
		expect(result.current.doc).toBe(doc);

		await act(async () => {
			await client.connect();
		});
		await waitForResult(
			() => result.current.phase === "ready" && result.current.error === null,
		);
		expect(result.current.doc).toBe(doc);
	});

	test("a dropped connection reports reconnecting, not loading", async () => {
		const client = seededClient();
		const { result } = renderHook(() =>
			useYjsDocument(DOC_ID, { client: asClient(client) }),
		);

		await waitForResult(() => result.current.phase === "ready");
		const doc = result.current.doc;

		await act(async () => {
			client.disconnect();
		});
		await waitForResult(() => result.current.phase === "reconnecting");
		expect(result.current.doc).toBe(doc);

		await act(async () => {
			await client.connect();
		});
		await waitForResult(() => result.current.phase === "ready");
		expect(result.current.doc).toBe(doc);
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

	test("forwards provider errors while synced to onError", async () => {
		const client = seededClient();
		const errors: unknown[] = [];
		const { result } = renderHook(() =>
			useYjsDocument(DOC_ID, {
				client: asClient(client),
				onError: (error) => errors.push(error),
			}),
		);
		await waitForResult(() => result.current.phase === "ready");

		// A non-retryable write failure surfaces through the provider's error
		// event while the document stays synced.
		client.store.pauseNextSet = true;
		client.store.failPausedSet = "PERMISSION_DENIED";
		result.current.doc?.getText("errors").insert(0, "x");
		await waitForResult(() => client.store.pausedSetCount === 1);
		await act(async () => {
			client.store.releaseSets();
		});

		await waitForResult(() => errors.length === 1);
		// Forwarded write errors are not document state.
		expect(result.current.error).toBeNull();
	});

	test("does not forward load errors to onError", async () => {
		const client = new FakeClient();
		const errors: unknown[] = [];
		const { result } = renderHook(() =>
			useYjsDocument(DOC_ID, {
				client: asClient(client),
				onError: (error) => errors.push(error),
			}),
		);

		await waitForResult(() => result.current.error !== null);
		expect(result.current.phase).toBe("failed");
		expect(errors).toEqual([]);
	});

	test("editorDocOf keeps the document through reconnects", () => {
		const doc = new Y.Doc();
		expect(editorDocOf("ready", doc)).toBe(doc);
		expect(editorDocOf("reconnecting", doc)).toBe(doc);
		expect(editorDocOf("loading", doc)).toBeNull();
		expect(editorDocOf("failed", doc)).toBeNull();
		expect(editorDocOf("idle", null)).toBeNull();
	});
});
