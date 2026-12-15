// Solid binding for one Yjs document: a thin adapter over
// `watchYjsDocument`. See docs/reference/solid.md.

import {
	type Accessor,
	createEffect,
	createMemo,
	createSignal,
	untrack,
} from "solid-js";

import type { ZyncBaseClient } from "../../client.js";
import { ErrorCodes, ZyncBaseError } from "../../errors.js";
import { useOptionalClient } from "../../solid/index.js";
import type { SchemaLike } from "../../types.js";
import {
	type WatchYjsDocumentOptions,
	watchYjsDocument,
	type YjsDocumentState,
} from "../index.js";

export interface CreateYjsDocumentOptions<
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
 * Owns the document for one id while its owner lives. The id and options are
 * accessors: the watch is recreated only when a structural field they read
 * actually changes (`enabled` excluded — it pauses/resumes the same watch).
 * Handler callbacks are captured at creation; close over signals in them to
 * always read the latest values when events fire.
 */
export function createYjsDocument<
	S extends object = SchemaLike,
	A = never,
	P = never,
>(
	documentId: () => string | null | undefined,
	options?: () => CreateYjsDocumentOptions<S, A, P> | undefined,
): Accessor<YjsDocumentState<S, A, P>> {
	type Client = ZyncBaseClient<S, A, P>;
	const contextClient = useOptionalClient() as unknown as Client | null;
	const readOptions = () => options?.();
	const readId = (): string | null => {
		const id = documentId();
		return typeof id === "string" && id.length > 0 ? id : null;
	};
	const readEnabled = () => readOptions()?.enabled ?? true;
	const providerMessage =
		"ZyncBase Solid bindings must be used inside <ZyncBaseProvider client={...}> " +
		"from @zyncbase/client/solid. See https://docs.zyncbase.dev/reference/solid.";
	const providerError = () => new Error(providerMessage);

	{
		const client = untrack(() => readOptions()?.client) ?? contextClient;
		if (client === null && untrack(readEnabled) && untrack(readId) !== null) {
			throw providerError();
		}
	}

	const [watchState, setWatchState] = createSignal<YjsDocumentState<S, A, P>>(
		untrack(readEnabled) === false || untrack(readId) === null ? IDLE : LOADING,
	);
	let currentWatch: ReturnType<typeof watchYjsDocument<S, A, P>> | null = null;

	// Structural identity of the watch. `enabled` and handler identities are
	// deliberately absent; field-wise equality keeps inline option objects
	// from recreating the document.
	const watchKey = createMemo(
		() => {
			const opts = readOptions();
			const awareness = opts?.awareness || undefined;
			return [
				(opts?.client ?? contextClient) as Client | null,
				readId(),
				opts?.collections?.documents,
				opts?.collections?.snapshots,
				opts?.collections?.updates,
				opts?.chunkSize,
				opts?.pageSize,
				opts?.writeDebounceMs,
				opts?.retryDelayMs,
				opts?.maxRetryDelayMs,
				awareness?.namespace,
				awareness?.preset,
				awareness?.clientIdField,
				awareness?.instance,
				awareness?.toPresence !== undefined,
				awareness?.fromPresence !== undefined,
			] as const;
		},
		{
			equals: (prev, next) =>
				prev.length === next.length &&
				prev.every((value, index) => Object.is(value, next[index])),
		},
	);

	createEffect(
		() => watchKey(),
		(key) => {
			const [client, id] = key;
			if (client === null || id === null) {
				setWatchState(IDLE);
				return;
			}
			const opts = untrack(readOptions);
			const watch = watchYjsDocument<S, A, P>(client, id, {
				collections: opts?.collections,
				chunkSize: opts?.chunkSize,
				pageSize: opts?.pageSize,
				writeDebounceMs: opts?.writeDebounceMs,
				retryDelayMs: opts?.retryDelayMs,
				maxRetryDelayMs: opts?.maxRetryDelayMs,
				enabled: readEnabled(),
				onError: opts?.onError,
				awareness: opts?.awareness,
			});
			currentWatch = watch;
			setWatchState(watch.getSnapshot());
			const unsubscribe = watch.subscribe((snapshot) => {
				setWatchState(snapshot);
			});
			return () => {
				unsubscribe();
				watch.dispose();
				if (currentWatch === watch) currentWatch = null;
			};
		},
		{ ssrSource: "client" },
	);

	createEffect(
		() => readEnabled(),
		(enabled) => {
			currentWatch?.setEnabled(enabled);
		},
		{ ssrSource: "client" },
	);

	// A missing client that appears later (id/enabled/client option changes)
	// reports failed; declared after the watch so its cleanup runs first.
	const missingClient = createMemo(() => {
		const client = (readOptions()?.client ?? contextClient) as Client | null;
		return client === null && readEnabled() && readId() !== null;
	});
	createEffect(
		() => missingClient(),
		(missing) => {
			if (!missing) return;
			setWatchState({
				phase: "failed",
				doc: null,
				provider: null,
				error: new ZyncBaseError(providerMessage, {
					code: ErrorCodes.INVALID_MESSAGE,
					category: "client",
					retryable: false,
				}),
			});
		},
		{ ssrSource: "client" },
	);

	return createMemo(() => {
		if (!readEnabled() || readId() === null) return IDLE;
		return watchState();
	});
}
