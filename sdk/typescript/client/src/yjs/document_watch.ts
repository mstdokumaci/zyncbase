// Owns one Yjs document: its Y.Doc, its ZyncBaseYjsProvider, and the phase
// framework adapters render. See docs/guides/yjs-collaboration.md.

import * as Y from "yjs";

import type { ZyncBaseClient } from "../client.js";
import type { SchemaLike } from "../types.js";
import {
	ZyncBaseYjsProvider,
	type ZyncBaseYjsProviderOptions,
} from "./provider.js";

export interface WatchYjsDocumentOptions<
	S extends object = SchemaLike,
	P = never,
> extends Omit<ZyncBaseYjsProviderOptions<S, P>, "connect"> {
	/** Connect on creation. Default `true`; see `setEnabled`. */
	enabled?: boolean;
	/**
	 * Provider errors while the document is synced (writes, subscriptions,
	 * awareness). Load errors are reported in the state's `error`.
	 */
	onError?: (error: unknown) => void;
}

/**
 * The request lifecycle of one document.
 *
 * - `idle`: disposed, or no document.
 * - `loading`: the first load of this document is in progress.
 * - `ready`: synced.
 * - `reconnecting`: synced before; the connection dropped or is resyncing.
 * - `failed`: a load failure that cannot retry; `error` is set.
 */
export type YjsDocumentPhase =
	| "idle"
	| "loading"
	| "ready"
	| "reconnecting"
	| "failed";

export type YjsDocumentState<
	S extends object = SchemaLike,
	A = never,
	P = never,
> =
	| { phase: "idle"; doc: null; provider: null; error: null }
	| {
			phase: "loading";
			doc: Y.Doc | null;
			provider: ZyncBaseYjsProvider<S, A, P> | null;
			error: unknown | null;
	  }
	| {
			phase: "ready";
			doc: Y.Doc;
			provider: ZyncBaseYjsProvider<S, A, P>;
			error: null;
	  }
	| {
			phase: "reconnecting";
			doc: Y.Doc;
			provider: ZyncBaseYjsProvider<S, A, P>;
			error: unknown | null;
	  }
	| { phase: "failed"; doc: null; provider: null; error: unknown };

export interface YjsDocumentWatch<
	S extends object = SchemaLike,
	A = never,
	P = never,
> {
	/** Current state; the same object until it changes. */
	getSnapshot(): YjsDocumentState<S, A, P>;
	/** Calls `callback` with every new state until `dispose()`; returns the unsubscribe function. */
	subscribe(callback: (state: YjsDocumentState<S, A, P>) => void): () => void;
	/**
	 * Pauses (disconnects; the document and buffered edits stay, reported like
	 * a dropped connection) or resumes the same document.
	 */
	setEnabled(enabled: boolean): void;
	/** Destroys the provider and the document without notifying subscribers. Idempotent. */
	dispose(): void;
}

/** Creates the document and its provider, and connects unless disabled. */
export function watchYjsDocument<
	S extends object = SchemaLike,
	A = never,
	P = never,
>(
	client: ZyncBaseClient<S, A, P>,
	documentId: string,
	options: WatchYjsDocumentOptions<S, P> = {},
): YjsDocumentWatch<S, A, P> {
	const { enabled: initiallyEnabled = true, onError, ...rest } = options;
	const doc = new Y.Doc();
	const provider = new ZyncBaseYjsProvider<S, A, P>(client, documentId, doc, {
		...rest,
		connect: false,
	});
	const idle: YjsDocumentState<S, A, P> = {
		phase: "idle",
		doc: null,
		provider: null,
		error: null,
	};
	const callbacks = new Set<(state: YjsDocumentState<S, A, P>) => void>();
	let enabled = initiallyEnabled;
	let disposed = false;
	let failure: unknown = null;
	let everSynced = false;
	// Pausing stops the provider too; only a stop before the pause is terminal.
	let stoppedAtPause = false;

	// Paused reads like a dropped connection: the document stays, so an
	// editor gated on it survives pause and resume.
	const derive = (): YjsDocumentState<S, A, P> => {
		if (disposed) return idle;
		// A provider that stopped is terminal. A dropped connection stays active
		// and resyncs, so its document remains usable.
		const stopped = enabled ? !provider.active : stoppedAtPause;
		if (failure !== null && stopped) {
			return { phase: "failed", doc: null, provider: null, error: failure };
		}
		if (provider.synced) return { phase: "ready", doc, provider, error: null };
		return everSynced
			? { phase: "reconnecting", doc, provider, error: failure }
			: { phase: "loading", doc, provider, error: failure };
	};
	let snapshot = derive();
	const publish = () => {
		const next = derive();
		if (
			next.phase === snapshot.phase &&
			next.doc === snapshot.doc &&
			next.provider === snapshot.provider &&
			next.error === snapshot.error
		) {
			return;
		}
		snapshot = next;
		for (const callback of [...callbacks]) {
			// A callback that changed the state already delivered the newer one.
			if (snapshot !== next) return;
			callback(next);
		}
	};
	// The provider reports connect failures through its error event.
	const connect = () => void provider.connect().catch(() => {});

	provider.on("status", publish);
	provider.on("sync", () => {
		// A successful sync is the recovery signal: clear an earlier load error.
		if (provider.synced) {
			failure = null;
			everSynced = true;
		}
		publish();
	});
	provider.on("error", (error) => {
		if (provider.synced) {
			onError?.(error);
			return;
		}
		failure = error;
		publish();
	});
	if (enabled) connect();

	return {
		getSnapshot: () => snapshot,
		subscribe(callback) {
			callbacks.add(callback);
			return () => {
				callbacks.delete(callback);
			};
		},
		setEnabled(next) {
			if (disposed || next === enabled) return;
			if (!next) stoppedAtPause = !provider.active;
			enabled = next;
			if (enabled) connect();
			else provider.disconnect();
			publish();
		},
		dispose() {
			if (disposed) return;
			disposed = true;
			callbacks.clear();
			snapshot = idle;
			provider.destroy();
			doc.destroy();
		},
	};
}

/**
 * The document an editor should hold: open after the first sync and through
 * reconnects, closed while loading, idle, or failed.
 */
export function editorDocOf<T>(
	phase: YjsDocumentPhase,
	doc: T | null,
): T | null {
	return phase === "ready" || phase === "reconnecting" ? doc : null;
}
