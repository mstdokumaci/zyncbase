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
	const toPresenceRef = useRef<
		ZyncBaseYjsAwarenessOptions<P>["toPresence"] | undefined
	>(undefined);
	toPresenceRef.current = awareness?.toPresence;
	const fromPresenceRef = useRef<
		ZyncBaseYjsAwarenessOptions<P>["fromPresence"] | undefined
	>(undefined);
	fromPresenceRef.current = awareness?.fromPresence;

	const [state, setState] = useState<YjsDocumentState<S, A, P>>({
		doc: null,
		provider: null,
		status: "disconnected",
		isSynced: false,
		isLoading: false,
		error: null,
	});

	// biome-ignore lint/complexity/noExcessiveCognitiveComplexity: one lifecycle block wires the provider's events and async connect.
	useEffect(() => {
		if (resolvedClient === null || activeDocId === null || !enabled) {
			setState({
				doc: null,
				provider: null,
				status: "disconnected",
				isSynced: false,
				isLoading: false,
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
				doc,
				provider,
				status: provider.status,
				isSynced: provider.synced,
				isLoading: !provider.synced && failure === null,
				error: failure,
			});
		};
		const handleStatus = () => publish();
		const handleSync = () => publish();
		const handleError = (error: unknown) => {
			failure = error;
			publish();
		};
		const handleDestroy = () => publish();

		provider.on("status", handleStatus);
		provider.on("sync", handleSync);
		provider.on("error", handleError);
		provider.on("destroy", handleDestroy);
		publish();
		provider.connect().catch(handleError);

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
		enabled,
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

	return state;
}
