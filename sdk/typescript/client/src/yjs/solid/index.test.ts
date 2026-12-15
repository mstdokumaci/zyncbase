import { GlobalRegistrator } from "@happy-dom/global-registrator";

if (!GlobalRegistrator.isRegistered) {
	GlobalRegistrator.register();
}

import { afterEach, describe, expect, mock, test } from "bun:test";
import { dirname, join } from "node:path";
import { pathToFileURL } from "node:url";
import * as Y from "yjs";

// Bun's test resolver has no "browser" condition, so solid-js and
// @solidjs/web resolve to their server builds. Redirect both to the browser
// builds so the bindings and the renderer share one client copy.
mock.module("solid-js", async () => {
	const pkgDir = dirname(
		Bun.resolveSync("solid-js/package.json", import.meta.dir),
	);
	return import(pathToFileURL(join(pkgDir, "dist/solid.js")).href);
});
mock.module("@solidjs/web", async () => {
	const resolved = Bun.resolveSync("@solidjs/web", import.meta.dir);
	return import(pathToFileURL(join(dirname(resolved), "web.js")).href);
});

const { createComponent, createSignal, flush } = await import("solid-js");
const { createYjsDocument } = await import("./index.js");
const { ZyncBaseProvider } = await import("../../solid/index.js");
const { render } = await import("@solidjs/web");

import type { Accessor } from "solid-js";
import { ZyncBaseError } from "../../errors.js";
import type { YjsDocumentState } from "../index.js";
import { asClient, FakeClient } from "../test-helpers.js";

// ─── Harness ─────────────────────────────────────────────────────────────────

const mounted: Array<() => void> = [];

afterEach(() => {
	while (mounted.length > 0) mounted.pop()?.();
	flush();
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

async function tick(): Promise<void> {
	await new Promise((resolve) => setTimeout(resolve, 1));
	flush();
}

async function waitForPhase(
	state: Accessor<YjsDocumentState>,
	phase: YjsDocumentState["phase"],
): Promise<void> {
	for (let attempt = 0; attempt < 200; attempt++) {
		flush();
		if (state().phase === phase) return;
		await tick();
	}
	throw new Error(`document never reached ${phase}; still ${state().phase}`);
}

/** Renders `probe` under a provider for `client` (or bare when null). */
function mount(client: FakeClient | null, probe: () => void): () => void {
	const host = document.createElement("div");
	document.body.appendChild(host);
	const dispose = render(
		() =>
			client === null
				? createComponent(probe, {})
				: createComponent(ZyncBaseProvider, {
						client: asClient(client),
						get children() {
							probe();
							return null;
						},
					}),
		host,
	);
	flush();
	const unmount = () => {
		dispose();
		host.remove();
	};
	mounted.push(unmount);
	return unmount;
}

// ─── Tests ───────────────────────────────────────────────────────────────────

describe("createYjsDocument", () => {
	test("connects through <ZyncBaseProvider> and reports the synced document", async () => {
		const client = seededClient();
		let state!: Accessor<YjsDocumentState>;
		mount(client, () => {
			state = createYjsDocument(() => DOC_ID);
		});
		await waitForPhase(state, "ready");
		expect(state().doc).toBeInstanceOf(Y.Doc);
		expect(state().provider?.documentId).toBe(DOC_ID);
		expect(state().provider?.status).toBe("connected");
		expect(state().phase).toBe("ready");
		expect(state().error).toBeNull();
		expect(client.presenceNamespace).toBe("public");
	});

	test("accepts an explicit client without a provider", async () => {
		const client = seededClient();
		let state!: Accessor<YjsDocumentState>;
		mount(null, () => {
			state = createYjsDocument(
				() => DOC_ID,
				() => ({
					client: asClient(client),
				}),
			);
		});
		await waitForPhase(state, "ready");
		expect(state().provider?.documentId).toBe(DOC_ID);
	});

	test("skips a null id or a disabled document without a client", () => {
		let byNull!: Accessor<YjsDocumentState>;
		mount(null, () => {
			byNull = createYjsDocument(() => null);
		});
		flush();
		expect(byNull().doc).toBeNull();
		expect(byNull().phase).toBe("idle");

		let byDisabled!: Accessor<YjsDocumentState>;
		mount(null, () => {
			byDisabled = createYjsDocument(
				() => DOC_ID,
				() => ({
					enabled: false,
				}),
			);
		});
		flush();
		expect(byDisabled().doc).toBeNull();
		expect(byDisabled().provider).toBeNull();
	});

	test("throws the provider error when enabled without a client", () => {
		expect(() => {
			mount(null, () => {
				createYjsDocument(() => DOC_ID);
			});
		}).toThrow(/ZyncBase Solid bindings must be used inside <ZyncBaseProvider/);
	});

	test("a late id outside a provider reports failed", () => {
		const [documentId, setDocumentId] = createSignal<string | null>(null);
		let state!: Accessor<YjsDocumentState>;
		mount(null, () => {
			state = createYjsDocument(documentId);
		});
		setDocumentId(DOC_ID);
		flush();
		expect(state().phase).toBe("failed");
		expect(state().error).toBeInstanceOf(ZyncBaseError);
		expect((state().error as Error).message).toMatch(
			/ZyncBase Solid bindings must be used inside <ZyncBaseProvider/,
		);

		// Another id keeps the client missing; the failed state must survive.
		setDocumentId("doc-2");
		flush();
		expect(state().phase).toBe("failed");
		expect(state().error).toBeInstanceOf(ZyncBaseError);
	});

	test("enabling outside a provider reports failed", () => {
		const [enabled, setEnabled] = createSignal(false);
		let state!: Accessor<YjsDocumentState>;
		mount(null, () => {
			state = createYjsDocument(
				() => DOC_ID,
				() => ({
					enabled: enabled(),
				}),
			);
		});
		setEnabled(true);
		flush();
		expect(state().phase).toBe("failed");
		expect(state().error).toBeInstanceOf(ZyncBaseError);
	});

	test("an explicit client disappearing reports failed", async () => {
		const client = seededClient();
		const [explicitClient, setExplicitClient] = createSignal<
			ReturnType<typeof asClient> | undefined
		>(asClient(client));
		let state!: Accessor<YjsDocumentState>;
		mount(null, () => {
			state = createYjsDocument(
				() => DOC_ID,
				() => ({
					client: explicitClient(),
				}),
			);
		});
		await waitForPhase(state, "ready");
		const doc = state().doc;
		setExplicitClient(undefined);
		flush();
		expect(state().phase).toBe("failed");
		expect(state().doc).toBeNull();
		expect(state().error).toBeInstanceOf(ZyncBaseError);
		expect(doc?.isDestroyed).toBe(true);
	});

	test("enabled pauses and resumes the same document", async () => {
		const client = seededClient();
		const [enabled, setEnabled] = createSignal(true);
		let state!: Accessor<YjsDocumentState>;
		mount(client, () => {
			state = createYjsDocument(
				() => DOC_ID,
				() => ({
					client: asClient(client),
					enabled: enabled(),
				}),
			);
		});
		await waitForPhase(state, "ready");
		const doc = state().doc;

		setEnabled(false);
		flush();
		expect(state()).toMatchObject({ phase: "idle", doc: null });

		setEnabled(true);
		flush();
		await waitForPhase(state, "ready");
		expect(state().doc).toBe(doc);
	});

	test("inline options keep the same document across unrelated changes", async () => {
		const client = seededClient();
		const [userId, setUserId] = createSignal("u1");
		let state!: Accessor<YjsDocumentState>;
		mount(client, () => {
			state = createYjsDocument(
				() => DOC_ID,
				() => ({
					client: asClient(client),
					collections: {
						documents: "yjs_documents",
						snapshots: "yjs_snapshots",
						updates: "yjs_updates",
					},
					// Reads the signal at event time, so identity never matters.
					awareness: {
						namespace: "verse:page-1",
						toPresence: (presenceState: unknown) => ({
							...(presenceState as object),
							userId: userId(),
						}),
						fromPresence: (data: unknown) => data,
					},
				}),
			);
		});
		await waitForPhase(state, "ready");
		const doc = state().doc;

		setUserId("u2");
		flush();
		setUserId("u3");
		flush();

		expect(state().doc).toBe(doc);
		expect(client.setPresenceNamespaceCalls).toBe(1);
	});

	test("a document id change never exposes the previous document", async () => {
		const client = seededClient([DOC_ID, "doc-2"]);
		const [documentId, setDocumentId] = createSignal<string | null>(DOC_ID);
		let state!: Accessor<YjsDocumentState>;
		mount(client, () => {
			state = createYjsDocument(documentId, () => ({
				client: asClient(client),
				collections: { documents: "yjs_documents" },
			}));
		});
		expect(state().phase).toBe("loading");
		await waitForPhase(state, "ready");
		const first = state().doc;
		expect(first).toBeInstanceOf(Y.Doc);

		setDocumentId("doc-2");
		flush();
		expect(state().doc).not.toBe(first);

		await waitForPhase(state, "ready");
		expect(state().doc).not.toBe(first);
		expect(state().provider?.documentId).toBe("doc-2");
	});

	test("an option change never exposes the previous document", async () => {
		const client = seededClient();
		const [writeDebounceMs, setWriteDebounceMs] = createSignal(10);
		let state!: Accessor<YjsDocumentState>;
		mount(client, () => {
			state = createYjsDocument(
				() => DOC_ID,
				() => ({
					client: asClient(client),
					writeDebounceMs: writeDebounceMs(),
				}),
			);
		});
		await waitForPhase(state, "ready");
		const first = state().doc;

		setWriteDebounceMs(20);
		flush();
		expect(state().doc).not.toBe(first);

		await waitForPhase(state, "ready");
		expect(state().doc).not.toBe(first);
	});

	test("unmount destroys the document", async () => {
		const client = seededClient();
		let state!: Accessor<YjsDocumentState>;
		const unmount = mount(client, () => {
			state = createYjsDocument(
				() => DOC_ID,
				() => ({
					client: asClient(client),
				}),
			);
		});
		await waitForPhase(state, "ready");
		const doc = state().doc;
		unmount();
		expect(doc?.isDestroyed).toBe(true);
	});

	test("an onError closing over signals receives the latest values", async () => {
		const client = seededClient();
		const errors: string[] = [];
		const [tag, setTag] = createSignal("first");
		let state!: Accessor<YjsDocumentState>;
		mount(client, () => {
			state = createYjsDocument(
				() => DOC_ID,
				() => ({
					client: asClient(client),
					onError: () => errors.push(tag()),
				}),
			);
		});
		await waitForPhase(state, "ready");
		setTag("latest");
		flush();

		client.store.pauseNextSet = true;
		client.store.failPausedSet = "PERMISSION_DENIED";
		state().doc?.getText("errors").insert(0, "x");
		for (let i = 0; i < 200 && client.store.pausedSetCount !== 1; i++) {
			await tick();
		}
		expect(client.store.pausedSetCount).toBe(1);
		client.store.releaseSets();
		for (let i = 0; i < 200 && errors.length === 0; i++) {
			await tick();
		}
		expect(errors).toEqual(["latest"]);
	});
});
