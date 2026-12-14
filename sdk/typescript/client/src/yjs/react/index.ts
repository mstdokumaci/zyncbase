"use client";

// React binding for one Yjs document: a thin adapter over `watchYjsDocument`.
// See docs/reference/react.md.

import { useEffect, useRef, useState } from "react";

import type { ZyncBaseClient } from "../../client.js";
import { useOptionalClient } from "../../react/index.js";
import type { SchemaLike } from "../../types.js";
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
	const contextClient = useOptionalClient() as unknown as ZyncBaseClient<
		S,
		A,
		P
	> | null;
	const client = options?.client ?? contextClient;
	const id =
		typeof documentId === "string" && documentId.length > 0 ? documentId : null;
	const enabled = options?.enabled ?? true;
	if (client === null && enabled && id !== null) {
		throw new Error(
			"ZyncBase React hooks must be used inside <ZyncBaseProvider client={...}> " +
				"from @zyncbase/client/react. See https://docs.zyncbase.dev/reference/react.",
		);
	}

	// Called from provider events, so their identity is not part of the document's.
	const awareness = options?.awareness || undefined;
	const handlers = {
		onError: options?.onError,
		toPresence: awareness?.toPresence,
		fromPresence: awareness?.fromPresence,
	};
	const handlersRef = useRef(handlers);
	useEffect(() => {
		handlersRef.current = handlers;
	});

	const collections = options?.collections;
	const hasTo = handlers.toPresence !== undefined;
	const hasFrom = handlers.fromPresence !== undefined;
	const deps = [
		client,
		id,
		collections?.documents,
		collections?.snapshots,
		collections?.updates,
		options?.chunkSize,
		options?.pageSize,
		options?.writeDebounceMs,
		options?.retryDelayMs,
		options?.maxRetryDelayMs,
		awareness?.namespace,
		awareness?.preset,
		awareness?.clientIdField,
		awareness?.instance,
		hasTo,
		hasFrom,
	];
	const [state, setState] = useState<{
		deps: unknown[];
		watch: YjsDocumentWatch<S, A, P>;
		snapshot: YjsDocumentState<S, A, P>;
	} | null>(null);

	useEffect(() => {
		if (client === null || id === null) return;
		const watch = watchYjsDocument<S, A, P>(client, id, {
			collections,
			chunkSize: options?.chunkSize,
			pageSize: options?.pageSize,
			writeDebounceMs: options?.writeDebounceMs,
			retryDelayMs: options?.retryDelayMs,
			maxRetryDelayMs: options?.maxRetryDelayMs,
			enabled,
			onError: (error) => handlersRef.current.onError?.(error),
			awareness: awareness && {
				namespace: awareness.namespace,
				preset: awareness.preset,
				clientIdField: awareness.clientIdField,
				instance: awareness.instance,
				toPresence: hasTo
					? (value) => handlersRef.current.toPresence?.(value) ?? null
					: undefined,
				fromPresence: hasFrom
					? (data, entry) =>
							handlersRef.current.fromPresence?.(data, entry) ?? null
					: undefined,
			},
		});
		const publish = (snapshot: YjsDocumentState<S, A, P>) =>
			setState({ deps, watch, snapshot });
		publish(watch.getSnapshot());
		watch.subscribe(publish);
		return () => {
			watch.dispose();
			// A later watch with the same identity starts loading, not from this state.
			setState(null);
		};
		// biome-ignore lint/correctness/useExhaustiveDependencies: `deps` lists every field that defines the document; `enabled` only applies at creation.
	}, deps);

	// Handles belong to the identity that created them: a changed one shows no
	// document until its own watch exists.
	const current = state?.deps.every((dep, i) => Object.is(dep, deps[i]))
		? state
		: null;
	const watch = current?.watch ?? null;
	useEffect(() => {
		watch?.setEnabled(enabled);
	}, [watch, enabled]);

	if (!enabled || id === null) return IDLE;
	return current ? current.snapshot : LOADING;
}
