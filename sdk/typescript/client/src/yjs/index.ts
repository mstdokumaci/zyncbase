export type { ZyncBaseYjsAwarenessOptions } from "./awareness.js";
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
export type { AssembledPayload, ChunkPayloadRow } from "./storage.js";
export {
	ChunkAssembler,
	chunkPayload,
	parseCommitted,
	YJS_DOCUMENTS_COLLECTION,
	YJS_SNAPSHOTS_COLLECTION,
	YJS_UPDATES_COLLECTION,
	yjsStoreSchema,
} from "./storage.js";
