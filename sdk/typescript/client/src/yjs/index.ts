export type {
	YjsAwarenessPreset,
	ZyncBaseYjsAwarenessOptions,
} from "./awareness.js";
export type {
	WatchYjsDocumentOptions,
	YjsDocumentPhase,
	YjsDocumentState,
	YjsDocumentWatch,
} from "./document_watch.js";
export { editorDocOf, watchYjsDocument } from "./document_watch.js";
export type {
	AwarenessCursor,
	PresenceCursor,
	PresencePosition,
	RelativeId,
	RelativePositionJson,
} from "./prosemirror.js";
export {
	cursorFromPresence,
	cursorToPresence,
	PROSEMIRROR_AWARENESS_PRESET,
	pickRelativePosition,
	prosemirrorPresenceSchema,
} from "./prosemirror.js";
export type {
	YjsProviderStatus,
	ZyncBaseYjsProviderEvents,
	ZyncBaseYjsProviderOptions,
} from "./provider.js";
export {
	YjsDocumentNotFoundError,
	ZyncBaseYjsProvider,
} from "./provider.js";
// Chunk-format primitives are public because the provider and the
// `@zyncbase/backend/yjs` compactor must agree on the stored layout.
export type {
	AssembledPayload,
	ChunkPayloadRow,
	YjsCollectionRole,
	YjsStoreCollections,
	YjsStoreField,
	YjsTableSchema,
} from "./storage.js";
export {
	ChunkAssembler,
	chunkPayload,
	parseCommitted,
	YJS_DOCUMENTS_COLLECTION,
	YJS_SNAPSHOTS_COLLECTION,
	YJS_UPDATES_COLLECTION,
	yjsStoreSchema,
} from "./storage.js";
