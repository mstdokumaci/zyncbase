import { describe, expect, test } from "bun:test";
import * as Y from "yjs";

import { editorDocOf, watchYjsDocument } from "./document_watch.js";
import { YjsDocumentNotFoundError } from "./provider.js";
import { asClient, FakeClient, waitFor } from "./test-helpers.js";

const DOC_ID = "doc-1";

function seededClient(): FakeClient {
	const client = new FakeClient();
	client.store.seed("yjs_documents", DOC_ID, { compaction_version: 0 });
	return client;
}

describe("watchYjsDocument", () => {
	test("loads, then reports the synced document", async () => {
		const watch = watchYjsDocument(asClient(seededClient()), DOC_ID);
		const loading = watch.getSnapshot();
		expect(loading.phase).toBe("loading");
		expect(loading.doc).toBeInstanceOf(Y.Doc);

		const phases: string[] = [];
		watch.subscribe((state) => phases.push(state.phase));
		await waitFor(() => watch.getSnapshot().phase === "ready");
		expect(phases.at(-1)).toBe("ready");
		expect(watch.getSnapshot().doc).toBe(loading.doc);
		expect(watch.getSnapshot().provider?.status).toBe("connected");
		watch.dispose();
	});

	test("a load failure is terminal and stays out of onError", async () => {
		const errors: unknown[] = [];
		const watch = watchYjsDocument(asClient(new FakeClient()), DOC_ID, {
			onError: (error) => errors.push(error),
		});
		await waitFor(() => watch.getSnapshot().phase === "failed");
		const state = watch.getSnapshot();
		expect(state.error).toBeInstanceOf(YjsDocumentNotFoundError);
		expect(state.doc).toBeNull();
		expect(errors).toEqual([]);
		watch.setEnabled(false);
		expect(watch.getSnapshot().phase).toBe("failed");
		watch.dispose();
	});

	test("a dropped connection reports reconnecting with the same document", async () => {
		const client = seededClient();
		const watch = watchYjsDocument(asClient(client), DOC_ID);
		await waitFor(() => watch.getSnapshot().phase === "ready");
		const doc = watch.getSnapshot().doc;
		const states: unknown[] = [];
		watch.subscribe((state) => states.push(state));

		client.disconnect();
		await waitFor(() => watch.getSnapshot().phase === "reconnecting");
		expect(watch.getSnapshot().doc).toBe(doc);
		// The provider's sync and status events both fire; only a change notifies.
		expect(states).toHaveLength(1);

		await client.connect();
		await waitFor(() => watch.getSnapshot().phase === "ready");
		expect(watch.getSnapshot().doc).toBe(doc);
		watch.dispose();
	});

	test("a retryable error while disconnected keeps the document", async () => {
		const client = seededClient();
		const watch = watchYjsDocument(asClient(client), DOC_ID);
		await waitFor(() => watch.getSnapshot().phase === "ready");
		const doc = watch.getSnapshot().doc;

		// Hold a write in flight, drop the client, then fail that write. The
		// provider retries it, so the local doc must stay usable.
		client.store.pauseNextSet = true;
		client.store.failPausedSet = "CONNECTION_FAILED";
		doc?.getText("offline").insert(0, "buffered");
		await waitFor(() => client.store.pausedSetCount === 1);
		client.disconnect();
		await waitFor(() => watch.getSnapshot().phase === "reconnecting");
		client.store.releaseSets();
		await waitFor(() => watch.getSnapshot().error !== null);
		expect(watch.getSnapshot().doc).toBe(doc);

		// Pausing is not a failure: the retained error keeps the document.
		watch.setEnabled(false);
		expect(watch.getSnapshot()).toMatchObject({ phase: "reconnecting", doc });
		watch.setEnabled(true);

		await client.connect();
		await waitFor(
			() =>
				watch.getSnapshot().phase === "ready" &&
				watch.getSnapshot().error === null,
		);
		expect(watch.getSnapshot().doc).toBe(doc);
		watch.dispose();
	});

	test("errors while synced go to onError, not the state", async () => {
		const client = seededClient();
		const errors: unknown[] = [];
		const watch = watchYjsDocument(asClient(client), DOC_ID, {
			onError: (error) => errors.push(error),
		});
		await waitFor(() => watch.getSnapshot().phase === "ready");

		client.store.pauseNextSet = true;
		client.store.failPausedSet = "PERMISSION_DENIED";
		watch.getSnapshot().doc?.getText("errors").insert(0, "x");
		await waitFor(() => client.store.pausedSetCount === 1);
		client.store.releaseSets();

		await waitFor(() => errors.length === 1);
		expect(watch.getSnapshot().error).toBeNull();
		watch.dispose();
	});

	test("pausing keeps buffered edits and resumes the same document", async () => {
		const client = seededClient();
		const watch = watchYjsDocument(asClient(client), DOC_ID, {
			writeDebounceMs: 10_000,
		});
		await waitFor(() => watch.getSnapshot().phase === "ready");
		const doc = watch.getSnapshot().doc;
		doc?.getText("scratch").insert(0, "buffered");

		watch.setEnabled(false);
		expect(watch.getSnapshot()).toMatchObject({ phase: "reconnecting", doc });
		expect(client.store.collection("yjs_updates").size).toBe(0);

		watch.setEnabled(true);
		await waitFor(() => client.store.collection("yjs_updates").size > 0);
		await waitFor(() => watch.getSnapshot().phase === "ready");
		expect(watch.getSnapshot().doc).toBe(doc);
		watch.dispose();
	});

	test("created disabled never connects until enabled", async () => {
		const client = seededClient();
		const watch = watchYjsDocument(asClient(client), DOC_ID, {
			enabled: false,
		});
		await new Promise((resolve) => setTimeout(resolve, 10));
		expect(watch.getSnapshot().phase).toBe("loading");
		expect(client.store.queries).toHaveLength(0);

		watch.setEnabled(true);
		await waitFor(() => watch.getSnapshot().phase === "ready");
		watch.dispose();
	});

	test("a subscriber that pauses supersedes the state it was handed", async () => {
		const watch = watchYjsDocument(asClient(seededClient()), DOC_ID);
		watch.subscribe(({ phase }) => {
			if (phase === "ready") watch.setEnabled(false);
		});
		const later: string[] = [];
		watch.subscribe(({ phase }) => later.push(phase));

		await waitFor(() => watch.getSnapshot().phase === "reconnecting");
		expect(later.at(-1)).toBe("reconnecting");
		watch.dispose();
	});

	test("dispose destroys the document once and goes idle", async () => {
		const watch = watchYjsDocument(asClient(seededClient()), DOC_ID);
		await waitFor(() => watch.getSnapshot().phase === "ready");
		const { doc, provider } = watch.getSnapshot();
		const calls: string[] = [];
		watch.subscribe((state) => calls.push(state.phase));

		watch.dispose();
		watch.dispose();
		watch.setEnabled(false);
		expect(doc?.isDestroyed).toBe(true);
		expect(provider?.active).toBe(false);
		expect(watch.getSnapshot().phase).toBe("idle");
		expect(calls).toEqual([]);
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
