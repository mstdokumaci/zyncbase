"use client";

// React binding for one Yjs document. See specs/implementation/yjs-provider.md.

import { useEffect, useRef, useState } from "react";
import * as Y from "yjs";

import type { ZyncBaseClient } from "../../client.js";
import { useOptionalClient } from "../../react/index.js";
import type { SchemaLike } from "../../types.js";
import type { ZyncBaseYjsAwarenessOptions } from "../awareness.js";
import {
	type YjsProviderStatus,
	ZyncBaseYjsProvider,
	type ZyncBaseYjsProviderOptions,
} from "../provider.js";

export interface UseYjsDocumentOptions<
	S extends object = SchemaLike,
	A = never,
	P = never,
> extends Omit<ZyncBaseYjsProviderOptions<S, P>, "connect"> {
	/** Override the client from `<ZyncBaseProvider>`. */
	client?: ZyncBaseClient<S, A, P>;
	/** Connect only when `true` (and `documentId` is non-empty). Default `true`. */
	enabled?: boolean;
}

export interface YjsDocumentState<
	S extends object = SchemaLike,
	A = never,
	P = never,
> {
	doc: Y.Doc | null;
	provider: ZyncBaseYjsProvider<S, A, P> | null;
	status: YjsProviderStatus;
	isSynced: boolean;
	isLoading: boolean;
	error: unknown | null;
}

/**
 * Owns the `Y.Doc` and `ZyncBaseYjsProvider` for one document id.
 *
 * Options are read field by field: passing an inline `collections` or
 * `awareness` object on every render must not recreate the document.
 */
// biome-ignore lint/complexity/noExcessiveCognitiveComplexity: one hook wires the provider lifecycle and derives its public state.
export function useYjsDocument<
	S extends object = SchemaLike,
	A = never,
	P = never,
>(
	documentId: string | null | undefined,
	options?: UseYjsDocumentOptions<S, A, P>,
): YjsDocumentState<S, A, P> {
	const contextClient = useOptionalClient() as unknown as ZyncBaseClient<
		S,
		A,
		P
	> | null;
	const resolvedClient = options?.client ?? contextClient;
	const activeDocId =
		typeof documentId === "string" && documentId.length > 0 ? documentId : null;
	const enabled = options?.enabled ?? true;

	if (resolvedClient === null && enabled && activeDocId !== null) {
		throw new Error(
			"ZyncBase React hooks must be used inside <ZyncBaseProvider client={...}> " +
				"from @zyncbase/client/react. See specs/api-design/react-api.md.",
		);
	}

	const awareness = options?.awareness === false ? null : options?.awareness;
	const awarenessOn = awareness !== null && awareness !== undefined;
	const awarenessNamespace = awareness?.namespace;
	if (
		awarenessOn &&
		(typeof awarenessNamespace !== "string" || awarenessNamespace.length === 0)
	) {
		throw new Error(
			'The Yjs hook "awareness" option requires a non-empty "namespace". See specs/api-design/react-api.md.',
		);
	}
	const awarenessPreset = awareness?.preset;
	const awarenessClientIdField = awareness?.clientIdField;
	const awarenessInstance = awareness?.instance;
	const hasCustomTo = awareness?.toPresence !== undefined;
	const hasCustomFrom = awareness?.fromPresence !== undefined;

	const collections = options?.collections;
	const documentsCollection = collections?.documents;
	const snapshotsCollection = collections?.snapshots;
	const updatesCollection = collections?.updates;
	const {
		chunkSize,
		pageSize,
		writeDebounceMs,
		retryDelayMs,
		maxRetryDelayMs,
	} = options ?? {};

	// Transforms are called from provider events, so keep them out of the deps.
	const toPresence = awareness?.toPresence;
	const fromPresence = awareness?.fromPresence;
	const toPresenceRef = useRef<
		ZyncBaseYjsAwarenessOptions<P>["toPresence"] | undefined
	>(toPresence);
	const fromPresenceRef = useRef<
		ZyncBaseYjsAwarenessOptions<P>["fromPresence"] | undefined
	>(fromPresence);
	useEffect(() => {
		toPresenceRef.current = toPresence;
		fromPresenceRef.current = fromPresence;
	}, [toPresence, fromPresence]);

	// The provider owns status/synced; this only tracks the lifecycle handles
	// and the last load failure. Event handlers re-render without copying state.
	const [state, setState] = useState<{
		client: ZyncBaseClient<S, A, P> | null;
		documentId: string | null;
		doc: Y.Doc | null;
		provider: ZyncBaseYjsProvider<S, A, P> | null;
		error: unknown;
	}>({
		client: null,
		documentId: null,
		doc: null,
		provider: null,
		error: null,
	});

	// biome-ignore lint/complexity/noExcessiveCognitiveComplexity: one lifecycle block wires the provider's events.
	useEffect(() => {
		if (resolvedClient === null || activeDocId === null) {
			setState({
				client: null,
				documentId: null,
				doc: null,
				provider: null,
				error: null,
			});
			return;
		}

		let disposed = false;
		let failure: unknown | null = null;
		const doc = new Y.Doc();
		const awarenessOption: ZyncBaseYjsAwarenessOptions<P> | undefined =
			awarenessOn
				? {
						namespace: awarenessNamespace as string,
						...(awarenessInstance === undefined
							? {}
							: { instance: awarenessInstance }),
						...(awarenessClientIdField === undefined
							? {}
							: { clientIdField: awarenessClientIdField }),
						...(awarenessPreset === undefined
							? {}
							: { preset: awarenessPreset }),
						...(hasCustomTo
							? {
									toPresence: (value: Record<string, unknown>) =>
										toPresenceRef.current?.(value) ?? null,
								}
							: {}),
						...(hasCustomFrom
							? {
									fromPresence: (
										data: Record<string, unknown>,
										entry: Parameters<
											NonNullable<
												ZyncBaseYjsAwarenessOptions<P>["fromPresence"]
											>
										>[1],
									) => fromPresenceRef.current?.(data, entry) ?? null,
								}
							: {}),
					}
				: undefined;

		const provider = new ZyncBaseYjsProvider<S, A, P>(
			resolvedClient,
			activeDocId,
			doc,
			{
				collections: {
					documents: documentsCollection,
					snapshots: snapshotsCollection,
					updates: updatesCollection,
				},
				chunkSize,
				pageSize,
				writeDebounceMs,
				retryDelayMs,
				maxRetryDelayMs,
				connect: false,
				awareness: awarenessOption,
			},
		);

		const publish = () => {
			if (disposed) return;
			setState({
				client: resolvedClient,
				documentId: activeDocId,
				doc,
				provider,
				error: failure,
			});
		};
		const handleStatus = () => publish();
		const handleSync = () => {
			// A successful sync is the recovery signal: clear an earlier load error.
			if (provider.synced) failure = null;
			publish();
		};
		// Only load/sync failures are document state. Write and subscription
		// errors while synced surface through the provider's own events.
		const handleError = (error: unknown) => {
			if (provider.synced) return;
			failure = error;
			publish();
		};
		const handleDestroy = () => {
			if (disposed) return;
			setState({
				client: null,
				documentId: null,
				doc: null,
				provider: null,
				error: null,
			});
		};

		provider.on("status", handleStatus);
		provider.on("sync", handleSync);
		provider.on("error", handleError);
		provider.on("destroy", handleDestroy);
		publish();

		return () => {
			disposed = true;
			provider.off("status", handleStatus);
			provider.off("sync", handleSync);
			provider.off("error", handleError);
			provider.off("destroy", handleDestroy);
			provider.destroy();
			doc.destroy();
		};
	}, [
		resolvedClient,
		activeDocId,
		documentsCollection,
		snapshotsCollection,
		updatesCollection,
		chunkSize,
		pageSize,
		writeDebounceMs,
		retryDelayMs,
		maxRetryDelayMs,
		awarenessOn,
		awarenessNamespace,
		awarenessPreset,
		awarenessClientIdField,
		awarenessInstance,
		hasCustomTo,
		hasCustomFrom,
	]);

	// Handles are tagged with the client and document that created them: a
	// changed identity returns null for one commit instead of the old document.
	const current =
		state.client === resolvedClient && state.documentId === activeDocId;
	// `enabled` pauses the existing document instead of tearing it down, so
	// buffered edits flush after reconnecting.
	const provider = current ? state.provider : null;
	useEffect(() => {
		if (provider === null) return;
		if (!enabled) {
			provider.disconnect();
			return;
		}
		// The provider emits its own error event; handleError owns the state.
		void provider.connect().catch(() => {});
	}, [enabled, provider]);

	// A provider that stopped is terminal: `disconnect()`, `destroy()`, or a
	// load failure that cannot retry. A dropped connection stays active and
	// resyncs on client reconnect, so buffered edits keep the doc visible.
	const failed = provider !== null && state.error !== null && !provider.active;
	const visible = enabled && current && !failed;
	const error = enabled && current ? state.error : null;

	return {
		doc: visible ? state.doc : null,
		provider: visible ? provider : null,
		status: visible ? (provider?.status ?? "disconnected") : "disconnected",
		isSynced: visible ? (provider?.synced ?? false) : false,
		isLoading:
			enabled &&
			activeDocId !== null &&
			!failed &&
			error === null &&
			(provider === null || !provider.synced),
		error,
	};
}
