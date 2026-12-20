"use client";

// React binding for one Yjs document: a thin adapter over `watchYjsDocument`.
// See docs/reference/react.md.

import { useEffect, useEffectEvent, useState } from "react";

import type { ZyncBaseClient } from "../../client.js";
import { useOptionalClient } from "../../react/index.js";
import type { PresenceEntry, SchemaLike } from "../../types.js";
import {
	type WatchYjsDocumentOptions,
	watchYjsDocument,
	type YjsDocumentState,
	type YjsDocumentWatch,
} from "../index.js";

export interface UseYjsDocumentOptions<
	S extends object = SchemaLike,
	A = never,
	P = never,
> extends WatchYjsDocumentOptions<S, P> {
	/** Override the client from `<ZyncBaseProvider>`. */
	client?: ZyncBaseClient<S, A, P>;
}

const IDLE = { phase: "idle", doc: null, provider: null, error: null } as const;
const LOADING = {
	phase: "loading",
	doc: null,
	provider: null,
	error: null,
} as const;

/**
 * Owns the document for one id while mounted. Options are compared field by
 * field: inline `collections` or `awareness` objects do not recreate it.
 */
export function useYjsDocument<
	S extends object = SchemaLike,
	A = never,
	P = never,
>(
	documentId: string | null | undefined,
	options?: UseYjsDocumentOptions<S, A, P>,
): YjsDocumentState<S, A, P> {
	const id =
		typeof documentId === "string" && documentId.length > 0 ? documentId : null;
	const enabled = options?.enabled ?? true;
	const client = useOptionalClient<S, A, P>(
		options?.client ?? (id !== null ? undefined : null),
	);
	if (client === null && enabled && id !== null) {
		throw new Error(
			"ZyncBase React hooks must be used inside <ZyncBaseProvider client={...}> " +
				"from @zyncbase/client/react. See https://docs.zyncbase.dev/reference/react.",
		);
	}

	// Called from provider events, so their identity is not part of the document's.
	const awareness = options?.awareness || undefined;
	const onWatchError = useEffectEvent((error: unknown) => {
		options?.onError?.(error);
	});
	const mapToPresence = useEffectEvent((value: Record<string, unknown>) => {
		return awareness?.toPresence?.(value) ?? null;
	});
	const mapFromPresence = useEffectEvent(
		(data: Record<string, unknown>, entry: PresenceEntry<P>) => {
			return awareness?.fromPresence?.(data, entry) ?? null;
		},
	);
	const readEnabled = useEffectEvent(() => enabled);

	const documents = options?.collections?.documents;
	const snapshots = options?.collections?.snapshots;
	const updates = options?.collections?.updates;
	const chunkSize = options?.chunkSize;
	const pageSize = options?.pageSize;
	const writeDebounceMs = options?.writeDebounceMs;
	const retryDelayMs = options?.retryDelayMs;
	const maxRetryDelayMs = options?.maxRetryDelayMs;
	const hasAwareness = awareness !== undefined;
	const namespace = awareness?.namespace;
	const preset = awareness?.preset;
	const clientIdField = awareness?.clientIdField;
	const instance = awareness?.instance;
	const hasTo = awareness?.toPresence !== undefined;
	const hasFrom = awareness?.fromPresence !== undefined;
	const identity = [
		client,
		id,
		documents,
		snapshots,
		updates,
		chunkSize,
		pageSize,
		writeDebounceMs,
		retryDelayMs,
		maxRetryDelayMs,
		hasAwareness,
		namespace,
		preset,
		clientIdField,
		instance,
		hasTo,
		hasFrom,
	];
	const [state, setState] = useState<{
		identity: unknown[];
		watch: YjsDocumentWatch<S, A, P>;
		snapshot: YjsDocumentState<S, A, P>;
	} | null>(null);

	useEffect(() => {
		if (client === null || id === null) return;
		let disposed = false;
		const collections =
			documents !== undefined ||
			snapshots !== undefined ||
			updates !== undefined
				? { documents, snapshots, updates }
				: undefined;
		const nextIdentity = [
			client,
			id,
			documents,
			snapshots,
			updates,
			chunkSize,
			pageSize,
			writeDebounceMs,
			retryDelayMs,
			maxRetryDelayMs,
			hasAwareness,
			namespace,
			preset,
			clientIdField,
			instance,
			hasTo,
			hasFrom,
		];
		const watch = watchYjsDocument<S, A, P>(client, id, {
			collections,
			chunkSize,
			pageSize,
			writeDebounceMs,
			retryDelayMs,
			maxRetryDelayMs,
			enabled: readEnabled(),
			onError: (error) => onWatchError(error),
			awareness:
				hasAwareness && namespace !== undefined
					? {
							namespace,
							preset,
							clientIdField,
							instance,
							toPresence: hasTo ? (value) => mapToPresence(value) : undefined,
							fromPresence: hasFrom
								? (data, entry) => mapFromPresence(data, entry)
								: undefined,
						}
					: undefined,
		});
		const publish = (snapshot: YjsDocumentState<S, A, P>) => {
			if (!disposed) setState({ identity: nextIdentity, watch, snapshot });
		};
		publish(watch.getSnapshot());
		watch.subscribe(publish);
		return () => {
			disposed = true;
			watch.dispose();
			// `watch.dispose()` destroys `Y.Doc`; clear state so hidden `<Activity>`
			// never exposes a destroyed document when revealed.
			setState(null);
		};
	}, [
		client,
		id,
		documents,
		snapshots,
		updates,
		chunkSize,
		pageSize,
		writeDebounceMs,
		retryDelayMs,
		maxRetryDelayMs,
		hasAwareness,
		namespace,
		preset,
		clientIdField,
		instance,
		hasTo,
		hasFrom,
	]);

	// Handles belong to the identity that created them: a changed one shows no
	// document until its own watch exists.
	const current = state?.identity.every((dep, i) => Object.is(dep, identity[i]))
		? state
		: null;
	const watch = current?.watch ?? null;
	useEffect(() => {
		watch?.setEnabled(enabled);
	}, [watch, enabled]);

	if (!enabled || id === null) return IDLE;
	return current ? current.snapshot : LOADING;
}
