/**
 * Tiptap publishes its selection as two `Y.RelativePosition` objects. Their
 * serialized shape is `{ type: ID?, tname?: string, item: ID?, assoc }` where
 * `ID` is `{ client, clock }`. Presence fields are typed and sparse, so both
 * directions are normalized here:
 *
 * - a position with none of `type`/`tname`/`item` is dropped: it cannot be
 *   resolved, and yjs throws `Unexpected case` when a peer tries;
 * - absent leaves are written as explicit nulls so presence's leaf-wise merge
 *   cannot resurrect a stale `item` from the previous cursor.
 */
export interface RelativeId {
	client: number;
	clock: number;
}

export interface RelativePositionJson {
	type?: RelativeId;
	tname?: string;
	item?: RelativeId;
	assoc?: number;
}

export interface PresencePosition {
	type: { client: number | null; clock: number | null };
	tname: string | null;
	item: { client: number | null; clock: number | null };
	assoc: number;
}

export interface PresenceCursor {
	anchor: PresencePosition;
	head: PresencePosition;
}

export interface AwarenessCursor {
	anchor: RelativePositionJson;
	head: RelativePositionJson;
}

const presencePositionSchema = {
	type: "object",
	fields: {
		type: {
			type: "object",
			fields: { client: { type: "integer" }, clock: { type: "integer" } },
		},
		tname: { type: "string" },
		item: {
			type: "object",
			fields: { client: { type: "integer" }, clock: { type: "integer" } },
		},
		assoc: { type: "integer" },
	},
} as const;

/** Built-in awareness preset name for the ProseMirror cursor mapping. */
export const PROSEMIRROR_AWARENESS_PRESET = "prosemirror" as const;

/**
 * `presence.user` fields the ProseMirror awareness preset reads and writes,
 * with the default `clientIdField` (`yjsClientId`). Merge into the app's
 * presence definition; app-owned fields (such as `user`) are additions, and a
 * custom `clientIdField` is app-owned too. See specs/implementation/yjs-provider.md.
 */
export const prosemirrorPresenceSchema = {
	yjsClientId: { type: "integer", minimum: 0, maximum: 0xffff_ffff },
	cursor: {
		type: "object",
		fields: { anchor: presencePositionSchema, head: presencePositionSchema },
	},
} as const;

function isRecord(value: unknown): value is Record<string, unknown> {
	return typeof value === "object" && value !== null && !Array.isArray(value);
}

function readId(value: unknown): RelativeId | null {
	if (!isRecord(value)) return null;
	const { client, clock } = value;
	if (
		typeof client === "number" &&
		typeof clock === "number" &&
		Number.isInteger(client) &&
		Number.isInteger(clock)
	) {
		return { client, clock };
	}
	return null;
}

const MAX_TNAME_LENGTH = 128;

// shortcut: a peer-supplied tname can still create a named type in every
// receiver's doc; validate against doc.share when presence writers are untrusted.
function readTname(value: unknown): string | null {
	return typeof value === "string" &&
		value.length > 0 &&
		value.length <= MAX_TNAME_LENGTH
		? value
		: null;
}

/** Whitelists one awareness position into a presence position. */
export function pickRelativePosition(value: unknown): PresencePosition | null {
	if (!isRecord(value)) return null;
	const type = readId(value.type);
	const tname = readTname(value.tname);
	const item = readId(value.item);
	if (!type && !tname && !item) return null;
	return {
		type: type ?? { client: null, clock: null },
		tname,
		item: item ?? { client: null, clock: null },
		assoc: typeof value.assoc === "number" ? value.assoc : 0,
	};
}

/** Awareness state → presence payload. Both ends are needed to draw a caret. */
export function cursorToPresence(value: unknown): PresenceCursor | null {
	if (!isRecord(value)) return null;
	const anchor = pickRelativePosition(value.anchor);
	const head = pickRelativePosition(value.head);
	if (!anchor || !head) return null;
	return { anchor, head };
}

function fromPresencePosition(value: unknown): RelativePositionJson | null {
	if (!isRecord(value)) return null;
	const out: RelativePositionJson = {};
	const type = readId(value.type);
	if (type) out.type = type;
	const tname = readTname(value.tname);
	if (tname) out.tname = tname;
	const item = readId(value.item);
	if (item) out.item = item;
	if (typeof value.assoc === "number") out.assoc = value.assoc;
	if (!out.type && !out.tname && !out.item) return null;
	return out;
}

/** Presence payload → awareness state. An unusable cursor is omitted. */
export function cursorFromPresence(value: unknown): AwarenessCursor | null {
	if (!isRecord(value)) return null;
	const anchor = fromPresencePosition(value.anchor);
	const head = fromPresencePosition(value.head);
	if (!anchor || !head) return null;
	return { anchor, head };
}

/** Local awareness state → presence user fields for `preset: "prosemirror"`. */
export function prosemirrorToPresence(
	state: Record<string, unknown>,
): Record<string, unknown> | null {
	const out: Record<string, unknown> = {};
	for (const [key, value] of Object.entries(state)) {
		// A dropped cursor key is nulled by the bridge against the last shape,
		// which clears the peer's caret. `lastSelection` is the cursor plugin's
		// own bookkeeping (y-tiptap sets it alongside the cursor); it is not a
		// presence field, and forwarding it makes the encoder reject the patch.
		if (key === "cursor" || key === "lastSelection" || value === undefined)
			continue;
		out[key] = value;
	}
	const cursor = cursorToPresence(state.cursor);
	if (cursor !== null) out.cursor = cursor;
	return Object.keys(out).length > 0 ? out : null;
}

/** Presence user fields → remote awareness state for `preset: "prosemirror"`. */
export function prosemirrorFromPresence(
	data: Record<string, unknown>,
): Record<string, unknown> {
	const out = stripNulls(data);
	const cursor = cursorFromPresence(out.cursor);
	delete out.cursor;
	if (cursor !== null) out.cursor = cursor;
	return out;
}

/** Drops null/undefined leaves and the objects they empty. */
export function stripNulls(
	value: Record<string, unknown>,
): Record<string, unknown> {
	const out: Record<string, unknown> = {};
	for (const [key, nested] of Object.entries(value)) {
		if (nested === null || nested === undefined) continue;
		if (isRecord(nested)) {
			const child = stripNulls(nested);
			if (Object.keys(child).length > 0) out[key] = child;
		} else {
			out[key] = nested;
		}
	}
	return out;
}
