import { decode, decodeMulti, encode } from "@msgpack/msgpack";
import { unpackDocId } from "./doc_id.js";
import { ErrorCodes, SchemaError, ZyncBaseError } from "./errors.js";
import { setDeepProperty } from "./path.js";
import { SchemaDictionary } from "./schema_dictionary.js";
import type {
	ActionCall,
	ActionForward,
	ActionRegister,
	ActionReply,
	ActionUnregister,
	AuthRefresh,
	ErrorResponse,
	InboundMessage,
	JsonValue,
	OkResponse,
	OutboundMessage,
	Ping,
	PresenceBroadcast,
	PresenceRemove,
	PresenceSet,
	PresenceSetNamespace,
	PresenceSetShared,
	PresenceSubscribe,
	PresenceSubscribeShared,
	PresenceUnsubscribe,
	PresenceUnsubscribeShared,
	SchemaChangeDetail,
	SchemaSync,
	SharedStateBroadcast,
	SparseFieldArray,
	StoreBatch,
	StoreDelta,
	StoreLoadMore,
	StoreQuery,
	StoreRemove,
	StoreSet,
	StoreSetNamespace,
	StoreSubscribe,
	StoreUnsubscribe,
	WriteCommitted,
	WriteError,
} from "./types.js";
import { WireBatchOp } from "./types.js";
import { isStringMarker, MsgReader, peekMessageType } from "./wire_raw.js";

/**
 * Canonical registry of every top-level wire message type ID (wire-protocol.md).
 * All IDs stay <= 0x7f so MessagePack encodes them as a one-byte positive
 * fixint. Never reuse or renumber an assigned ID.
 */
export const WireMessageType = {
	ok: 0x00,
	error: 0x01,
	Ping: 0x02,
	SchemaSync: 0x03,
	AuthRefresh: 0x04,
	ServerDisconnect: 0x05,
	StoreSetNamespace: 0x10,
	StoreSet: 0x11,
	StoreRemove: 0x12,
	StoreBatch: 0x13,
	StoreQuery: 0x14,
	StoreSubscribe: 0x15,
	StoreUnsubscribe: 0x16,
	StoreLoadMore: 0x17,
	StoreDelta: 0x18,
	WriteCommitted: 0x19,
	WriteError: 0x1a,
	PresenceSetNamespace: 0x20,
	PresenceSet: 0x21,
	PresenceSetShared: 0x22,
	PresenceSubscribe: 0x23,
	PresenceUnsubscribe: 0x24,
	PresenceSubscribeShared: 0x25,
	PresenceUnsubscribeShared: 0x26,
	PresenceRemove: 0x27,
	PresenceBroadcast: 0x28,
	SharedStateBroadcast: 0x29,
	ActionCall: 0x30,
	ActionForward: 0x31,
	ActionReply: 0x32,
	ActionRegister: 0x33,
	ActionUnregister: 0x34,
} as const;

const OUTBOUND_WIRE_TYPES = {
	Ping: WireMessageType.Ping,
	AuthRefresh: WireMessageType.AuthRefresh,
	StoreSet: WireMessageType.StoreSet,
	StoreRemove: WireMessageType.StoreRemove,
	StoreBatch: WireMessageType.StoreBatch,
	StoreSetNamespace: WireMessageType.StoreSetNamespace,
	StoreQuery: WireMessageType.StoreQuery,
	StoreSubscribe: WireMessageType.StoreSubscribe,
	StoreUnsubscribe: WireMessageType.StoreUnsubscribe,
	StoreLoadMore: WireMessageType.StoreLoadMore,
	PresenceSetNamespace: WireMessageType.PresenceSetNamespace,
	PresenceSet: WireMessageType.PresenceSet,
	PresenceSetShared: WireMessageType.PresenceSetShared,
	PresenceSubscribe: WireMessageType.PresenceSubscribe,
	PresenceUnsubscribe: WireMessageType.PresenceUnsubscribe,
	PresenceSubscribeShared: WireMessageType.PresenceSubscribeShared,
	PresenceUnsubscribeShared: WireMessageType.PresenceUnsubscribeShared,
	PresenceRemove: WireMessageType.PresenceRemove,
	ActionCall: WireMessageType.ActionCall,
	ActionReply: WireMessageType.ActionReply,
	ActionRegister: WireMessageType.ActionRegister,
	ActionUnregister: WireMessageType.ActionUnregister,
} satisfies Record<OutboundMessage["type"], number>;

const INBOUND_WIRE_TYPES: { [id: number]: InboundMessage["type"] } = {
	[WireMessageType.ok]: "ok",
	[WireMessageType.error]: "error",
	[WireMessageType.ServerDisconnect]: "ServerDisconnect",
	[WireMessageType.SchemaSync]: "SchemaSync",
	[WireMessageType.StoreDelta]: "StoreDelta",
	[WireMessageType.WriteCommitted]: "WriteCommitted",
	[WireMessageType.WriteError]: "WriteError",
	[WireMessageType.PresenceBroadcast]: "PresenceBroadcast",
	[WireMessageType.SharedStateBroadcast]: "SharedStateBroadcast",
	[WireMessageType.ActionForward]: "ActionForward",
} as const;

function isWireDocId(value: unknown): value is number | string | Uint8Array {
	return (
		typeof value === "string" ||
		value instanceof Uint8Array ||
		(Number.isSafeInteger(value) && (value as number) >= 0)
	);
}

function hasValidStoreDeltaHeader(raw: unknown[]): boolean {
	return (
		raw.length === 5 &&
		raw[0] === WireMessageType.StoreDelta &&
		Number.isSafeInteger(raw[1]) &&
		(raw[2] === 0 || raw[2] === 1) &&
		Number.isSafeInteger(raw[3])
	);
}

function isStoreReadContext(
	context?: PendingRequestContext,
): context is PendingRequestContext & { responseTableIndex: number } {
	return (
		(context?.type === "StoreQuery" ||
			context?.type === "StoreSubscribe" ||
			context?.type === "StoreLoadMore") &&
		typeof context.responseTableIndex === "number"
	);
}

const PRESENCE_EVENT_NAMES = ["join", "update", "leave"] as const;
const PRESENCE_EVENT_ARITIES = [4, 3, 2] as const;
const RAW_TEXT_DECODER = new TextDecoder();

function isNonNegativeSafeInteger(value: unknown): value is number {
	return Number.isSafeInteger(value) && (value as number) >= 0;
}

function isSparseFieldArray(value: unknown): value is SparseFieldArray {
	if (!Array.isArray(value) || value.length % 2 !== 0) return false;
	for (let i = 0; i < value.length; i += 2) {
		if (!isNonNegativeSafeInteger(value[i])) return false;
	}
	return true;
}

/** Rejects `null`, arrays, and non-POJOs (`Date`, `Map`, `Set`, `Uint8Array`). */
function isPlainObject(value: unknown): value is Record<string, unknown> {
	if (typeof value !== "object" || value === null) return false;
	const proto: unknown = Object.getPrototypeOf(value);
	return proto === Object.prototype || proto === null;
}

function isPresenceEntryHeader(
	value: unknown,
): value is [Uint8Array, 0 | 1 | 2, ...unknown[]] {
	return (
		Array.isArray(value) &&
		value.length >= 2 &&
		value[0] instanceof Uint8Array &&
		value[0].length === 16 &&
		isNonNegativeSafeInteger(value[1]) &&
		value[1] < PRESENCE_EVENT_NAMES.length
	);
}

type WithoutId<T extends { id: number }> = Omit<T, "id">;

export type OutboundRequest =
	| WithoutId<AuthRefresh>
	| WithoutId<Ping>
	| WithoutId<StoreSet>
	| WithoutId<StoreRemove>
	| WithoutId<StoreBatch>
	| WithoutId<StoreSetNamespace>
	| WithoutId<StoreQuery>
	| WithoutId<StoreSubscribe>
	| WithoutId<StoreUnsubscribe>
	| WithoutId<StoreLoadMore>
	| WithoutId<PresenceSetNamespace>
	| WithoutId<PresenceSet>
	| WithoutId<PresenceSetShared>
	| WithoutId<PresenceSubscribe>
	| WithoutId<PresenceUnsubscribe>
	| WithoutId<PresenceSubscribeShared>
	| WithoutId<PresenceUnsubscribeShared>
	| WithoutId<PresenceRemove>
	| WithoutId<ActionCall>
	| WithoutId<ActionReply>
	| WithoutId<ActionRegister>
	| WithoutId<ActionUnregister>;

export interface PendingRequestContext {
	type: OutboundMessage["type"];
	responseTableIndex?: number;
	/** Action name for ActionCall responses, used to decode returns. */
	actionName?: string;
}

export interface EncodedOutbound {
	bytes: Uint8Array;
	context: PendingRequestContext;
	debugMessage: OutboundMessage;
}

export class ConnectionWireCodec {
	readonly schema = new SchemaDictionary();

	encode(
		message: OutboundRequest,
		id: number,
		localResponseTableIndex?: number,
	): EncodedOutbound {
		const debugMessage = { ...message, id } as OutboundMessage;
		const wireType = OUTBOUND_WIRE_TYPES[debugMessage.type];
		if (wireType === undefined) {
			throw new Error(
				`Unregistered outbound message type: ${debugMessage.type}`,
			);
		}

		let wireMessage: unknown[];
		try {
			wireMessage = this.buildWireTuple(debugMessage, wireType);
		} catch (err) {
			throw this.mapSchemaEncodingError(err);
		}

		const responseTableIndex: number | undefined =
			localResponseTableIndex ??
			(debugMessage.type === "StoreQuery" ||
			debugMessage.type === "StoreSubscribe"
				? (wireMessage[2] as number)
				: undefined);

		const actionId = (debugMessage as ActionCall).action_id;
		const actionName =
			debugMessage.type === "ActionCall" && typeof actionId === "string"
				? actionId
				: undefined;

		return {
			bytes: encode(wireMessage) as Uint8Array,
			context: { type: debugMessage.type, responseTableIndex, actionName },
			debugMessage,
		};
	}

	/** Builds the positional wire tuple `[type, id, ...fields]` for a request. */
	private buildWireTuple(msg: OutboundMessage, wireType: number): unknown[] {
		switch (msg.type) {
			case "Ping":
				return [wireType, msg.id];
			case "AuthRefresh":
				return [wireType, msg.id, msg.token];
			case "StoreSetNamespace":
			case "PresenceSetNamespace":
				return [wireType, msg.id, msg.namespace];
			case "StoreSet":
				return this.tupleStoreSet(msg, wireType);
			case "StoreRemove":
				return this.tupleStoreRemove(msg, wireType);
			case "StoreBatch":
				return [wireType, msg.id, msg.ops.map((op) => this.encodeBatchOp(op))];
			case "StoreQuery":
			case "StoreSubscribe":
				return this.tupleStoreRead(msg, wireType);
			case "StoreUnsubscribe":
			case "PresenceUnsubscribe":
			case "PresenceUnsubscribeShared":
				return [wireType, msg.id, msg.subId];
			case "StoreLoadMore":
				return [wireType, msg.id, msg.subId, msg.nextCursor];
			case "PresenceSet":
				return [
					wireType,
					msg.id,
					this.schema.encodePresenceUserValue(
						msg.data as Record<string, JsonValue>,
					),
				];
			case "PresenceSetShared":
				return [
					wireType,
					msg.id,
					this.schema.encodePresenceSharedValue(
						msg.data as Record<string, JsonValue>,
					),
				];
			case "PresenceSubscribe":
			case "PresenceSubscribeShared":
			case "PresenceRemove":
				return [wireType, msg.id];
			case "ActionCall":
				return this.tupleActionCall(msg, wireType);
			case "ActionReply":
				return [wireType, msg.id, msg.execId, msg.ok, msg.payload];
			case "ActionRegister":
				return [
					wireType,
					msg.id,
					this.encodeActionIds(msg.action_ids),
					msg.pattern ?? null,
				];
			case "ActionUnregister":
				return [
					wireType,
					msg.id,
					msg.action_ids ? this.encodeActionIds(msg.action_ids) : null,
				];
		}
	}

	private encodeActionIds(actionIds: (string | number)[]): number[] {
		return actionIds.map((actionId) =>
			typeof actionId === "string"
				? this.schema.getAction(actionId).id
				: actionId,
		);
	}

	private tupleStoreSet(msg: StoreSet, wireType: number): unknown[] {
		const { path, tableIndex } = this.encodePath(msg.path);
		const value =
			msg.value !== null &&
			typeof msg.value === "object" &&
			!Array.isArray(msg.value)
				? this.schema.encodeValue(
						tableIndex,
						msg.value as Record<string, unknown>,
					)
				: msg.value;
		return [
			wireType,
			msg.id,
			path,
			value,
			msg.if ? this.encodeIf(tableIndex, msg.if) : null,
		];
	}

	private tupleStoreRemove(msg: StoreRemove, wireType: number): unknown[] {
		const { path, tableIndex } = this.encodePath(msg.path);
		return [
			wireType,
			msg.id,
			path,
			msg.if ? this.encodeIf(tableIndex, msg.if) : null,
		];
	}

	private tupleStoreRead(
		msg: StoreQuery | StoreSubscribe,
		wireType: number,
	): unknown[] {
		const tableIndex =
			typeof msg.table_index === "string"
				? this.schema.getTableIndex(msg.table_index)
				: msg.table_index;
		return [
			wireType,
			msg.id,
			tableIndex,
			this.encodeConditions(tableIndex, msg.conditions ?? []),
			this.encodeConditions(tableIndex, msg.orConditions ?? []),
			msg.orderBy ? this.encodeOrderBy(tableIndex, msg.orderBy) : null,
			msg.limit ?? null,
			(msg as StoreQuery).after ?? null,
		];
	}

	private tupleActionCall(msg: ActionCall, wireType: number): unknown[] {
		const action = this.schema.getAction(String(msg.action_id));
		const params =
			msg.params && typeof msg.params === "object"
				? (msg.params as Record<string, JsonValue>)
				: {};
		return [
			wireType,
			msg.id,
			action.id,
			msg.timeoutMs ?? null,
			this.schema.encodeActionParams(action, params),
		];
	}

	/**
	 * Decode all complete messages in a frame. The server concatenates
	 * complete MessagePack messages back-to-back into a single binary frame;
	 * a lone message decodes to a single-element array.
	 * Malformed/incomplete frames return whatever decoded before the error.
	 */
	decodeMulti(data: ArrayBuffer | Uint8Array): InboundMessage[] {
		const arr = data instanceof ArrayBuffer ? new Uint8Array(data) : data;
		if (!this.schema.isReady() || !this.schema.hasAnyTextEnums()) {
			return this.decodeGenericMulti(arr);
		}
		if (peekMessageType(arr, 0) !== WireMessageType.StoreDelta) {
			return this.decodeGenericMulti(arr);
		}
		const out: InboundMessage[] = [];
		let pos = 0;
		try {
			while (pos < arr.length) {
				if (peekMessageType(arr, pos) === WireMessageType.StoreDelta) {
					const decoded = this.decodeStoreDeltaBytes(arr, pos);
					if (decoded) {
						out.push(decoded.delta);
						pos = decoded.end;
						continue;
					}
				}
				const reader = new MsgReader(arr, pos);
				reader.skipValue();
				const msg = this.decodeMessage(decode(arr.subarray(pos, reader.pos)));
				if (msg) out.push(msg);
				pos = reader.pos;
			}
		} catch {
			// Malformed or incomplete frame — keep whatever decoded.
		}
		return out;
	}

	private decodeGenericMulti(arr: Uint8Array): InboundMessage[] {
		const out: InboundMessage[] = [];
		try {
			for (const raw of decodeMulti(arr)) {
				const msg = this.decodeMessage(raw);
				if (msg) out.push(msg);
			}
		} catch {
			// Malformed or incomplete frame — keep whatever decoded.
		}
		return out;
	}

	private decodeStoreDeltaBytes(
		bytes: Uint8Array,
		start: number,
	): { delta: StoreDelta; end: number } | null {
		try {
			const reader = new MsgReader(bytes, start);
			if (reader.readArrayHeader() !== 5) return null;
			if (reader.readRawValue() !== WireMessageType.StoreDelta) return null;
			const subId = reader.readRawValue();
			const opTag = reader.readRawValue();
			const tableIndex = reader.readRawValue();
			if (
				!isNonNegativeSafeInteger(subId) ||
				!isNonNegativeSafeInteger(tableIndex) ||
				!this.schema.hasTextEnums(tableIndex)
			) {
				return null;
			}
			if (opTag === 1) {
				const id = unpackDocId(reader.readBinView());
				return {
					delta: {
						type: "StoreDelta",
						subId,
						ops: [
							{
								op: "remove",
								path: this.schema.decodePath([tableIndex, id]),
							},
						],
					},
					end: reader.pos,
				};
			}
			if (opTag !== 0) return null;
			const value = this.decodeRawRecord(reader, tableIndex);
			if (typeof value.id !== "string") return null;
			return {
				delta: {
					type: "StoreDelta",
					subId,
					ops: [
						{
							op: "set",
							path: this.schema.decodePath([tableIndex, value.id]),
							value,
						},
					],
				},
				end: reader.pos,
			};
		} catch {
			return null;
		}
	}

	private decodeRawRecord(
		reader: MsgReader,
		tableIndex: number,
	): Record<string, JsonValue> {
		const fields = this.schema.getFields(tableIndex);
		if (reader.readArrayHeader() !== fields.length) {
			throw new Error("Invalid positional store record");
		}
		const flags = this.schema.getFieldFlagsRow(tableIndex);
		const paths = this.schema.getFieldPathsRow(tableIndex);
		const enums = this.schema.getFieldEnumsRow(tableIndex);
		const result: Record<string, JsonValue> = {};
		for (let fieldIndex = 0; fieldIndex < fields.length; fieldIndex++) {
			const value = this.readRawField(
				reader,
				tableIndex,
				fieldIndex,
				flags[fieldIndex],
				enums[fieldIndex] ?? null,
			);
			const path = paths[fieldIndex];
			if (path !== undefined) {
				setDeepProperty(result, path, value);
			} else {
				result[fields[fieldIndex]] = value;
			}
		}
		return result;
	}

	private readRawField(
		reader: MsgReader,
		tableIndex: number,
		fieldIndex: number,
		flags: number,
		enumValues: string[] | null,
	): JsonValue {
		if ((flags & 0b10) !== 0) {
			if (reader.peekU8() === 0xc0) {
				reader.pos += 1;
				return null;
			}
			return unpackDocId(reader.readBinView());
		}
		if ((flags & 0b1000) !== 0) {
			if (reader.peekU8() === 0xc0) {
				reader.pos += 1;
				return null;
			}
			return reader.readBinView();
		}
		if (enumValues !== null) {
			const marker = reader.peekU8();
			if (marker === 0xc0) {
				reader.pos += 1;
				return null;
			}
			if (isStringMarker(marker)) {
				const span = reader.readStringSpan();
				const interned = this.schema.internTextEnumSpan(
					tableIndex,
					fieldIndex,
					reader.bytes,
					span.start,
					span.length,
				);
				return (
					interned ??
					RAW_TEXT_DECODER.decode(
						reader.bytes.subarray(span.start, span.start + span.length),
					)
				);
			}
		}
		return this.materializeRaw(reader.readRawValue());
	}

	private materializeRaw(value: unknown): JsonValue {
		if (value instanceof Uint8Array) {
			return RAW_TEXT_DECODER.decode(value);
		}
		if (Array.isArray(value)) {
			return value.map((item) =>
				item instanceof Uint8Array ? RAW_TEXT_DECODER.decode(item) : item,
			) as JsonValue;
		}
		return value as JsonValue;
	}

	decodeMessage(raw: unknown): InboundMessage | null {
		if (Array.isArray(raw)) {
			switch (raw[0]) {
				case WireMessageType.StoreDelta:
					return this.decodeStoreDelta(raw);
				case WireMessageType.WriteCommitted:
					return this.decodeWriteCommitted(raw);
				case WireMessageType.WriteError:
					return this.decodeWriteError(raw);
				case WireMessageType.PresenceBroadcast:
					return this.decodePresenceBroadcast(raw);
				case WireMessageType.SharedStateBroadcast:
					return this.decodeSharedStateBroadcast(raw);
				case WireMessageType.ActionForward:
					return this.decodeActionForward(raw);
				default:
					return null;
			}
		}
		if (!raw || typeof raw !== "object" || !("type" in raw)) return null;
		const name = this.inboundTypeName(raw);
		if (!name) return null;
		const msg = raw as InboundMessage;
		msg.type = name;
		switch (msg.type) {
			case "StoreDelta":
			case "PresenceBroadcast":
			case "SharedStateBroadcast":
			case "ActionForward":
				return null;
		}
		return msg;
	}

	private inboundTypeName(raw: object): InboundMessage["type"] | null {
		const rawType = (raw as { type?: unknown }).type;
		if (
			typeof rawType !== "number" ||
			!Number.isInteger(rawType) ||
			rawType < 0
		) {
			return null;
		}
		return INBOUND_WIRE_TYPES[rawType] ?? null;
	}

	decodeOkResponse(
		ok: OkResponse,
		context?: PendingRequestContext,
	): OkResponse {
		if (isStoreReadContext(context)) {
			return this.decodeStoreRows(ok, context.responseTableIndex as number);
		}
		if (context?.type === "PresenceSubscribe" && Array.isArray(ok.users)) {
			return this.decodePresenceUsers(ok);
		}
		if (context?.type === "PresenceSubscribeShared" && ok.shared != null) {
			return {
				...ok,
				shared: this.schema.decodePresenceSharedValue(
					ok.shared as unknown as SparseFieldArray,
				),
			};
		}
		if (context?.type === "ActionCall" && context.actionName) {
			return this.decodeActionCallOk(ok, context.actionName);
		}
		return ok;
	}

	private decodeStoreRows(ok: OkResponse, tableIndex: number): OkResponse {
		if (!Array.isArray(ok.value)) {
			throw new Error("Invalid positional store response");
		}
		return {
			...ok,
			value: ok.value.map((row) =>
				this.decodeRow(tableIndex, row),
			) as OkResponse["value"],
		};
	}

	private decodePresenceUsers(ok: OkResponse): OkResponse {
		if (!Array.isArray(ok.users)) return ok;
		const entries = ok.users as unknown as unknown[][];
		return {
			...ok,
			users: entries.map((user) => {
				if (!Array.isArray(user) || user.length !== 3) {
					throw new Error("Invalid presence snapshot entry");
				}
				return {
					userId: user[0] as Uint8Array,
					data: this.schema.decodePresenceUserValue(
						user[1] as SparseFieldArray,
					),
					joinedAt: user[2] as number,
				};
			}),
		};
	}

	private decodeActionCallOk(ok: OkResponse, actionName: string): OkResponse {
		const action = this.schema.getAction(actionName);
		// Async actions acknowledge admission without a returns payload.
		if (!action.hasReturns) return ok;
		if (!Array.isArray(ok.value)) {
			throw new Error("Invalid action returns payload");
		}
		return {
			...ok,
			value: undefined,
			actionResult: this.schema.decodeActionReturns(
				action,
				ok.value as unknown as SparseFieldArray,
			),
		};
	}

	async applySchemaSync(msg: SchemaSync): Promise<SchemaChangeDetail | null> {
		return this.schema.processSchemaSync({
			version: msg.version,
			tables: msg.tables,
			fields: msg.fields,
			fieldFlags: msg.fieldFlags,
			fieldEnums: msg.fieldEnums,
			presenceUserFields: msg.presenceUserFields,
			presenceSharedFields: msg.presenceSharedFields,
			actions: msg.actions,
			actionParams: msg.actionParams,
			actionReturns: msg.actionReturns,
			actionFlags: msg.actionFlags,
		});
	}

	isSchemaReady(): boolean {
		return this.schema.isReady();
	}

	private encodePath(path: string[]): { path: unknown[]; tableIndex: number } {
		const encoded = this.schema.encodePath(path);
		return { path: encoded, tableIndex: encoded[0] as number };
	}

	private encodeIf(tableIndex: number, raw: unknown): unknown {
		if (!raw || typeof raw !== "object") return raw;
		const src = raw as { conditions?: unknown; orConditions?: unknown };
		return [
			this.encodeConditions(tableIndex, src.conditions ?? []),
			this.encodeConditions(tableIndex, src.orConditions ?? []),
		];
	}

	private encodeBatchOp(op: unknown): unknown {
		if (!Array.isArray(op) || op.length < 2) return op;
		const kind = op[0];
		const rawPath = op[1];
		if (
			!Array.isArray(rawPath) ||
			rawPath.length === 0 ||
			typeof rawPath[0] !== "string"
		) {
			return op;
		}

		const encodedPath = this.schema.encodePath(rawPath as string[]);
		const tableIndex = encodedPath[0] as number;
		const encodeIfAt = (index: number): unknown[] =>
			op.length > index ? [this.encodeIf(tableIndex, op[index])] : [];

		if (kind === WireBatchOp.remove)
			return [WireBatchOp.remove, encodedPath, ...encodeIfAt(2)];
		if (kind === WireBatchOp.increment) {
			const fieldIndex = this.schema.getFieldIndex(tableIndex, op[2] as string);
			return [
				WireBatchOp.increment,
				encodedPath,
				fieldIndex,
				op[3],
				...encodeIfAt(4),
			];
		}
		if (kind === WireBatchOp.set) {
			const value =
				op[2] !== null && typeof op[2] === "object" && !Array.isArray(op[2])
					? this.schema.encodeValue(
							tableIndex,
							op[2] as Record<string, unknown>,
						)
					: op[2];
			return [WireBatchOp.set, encodedPath, value, ...encodeIfAt(3)];
		}
		return op;
	}

	private encodeConditions(tableIndex: number, raw: unknown): unknown {
		if (!Array.isArray(raw)) return raw;
		return raw.map((cond) => {
			if (!Array.isArray(cond) || cond.length < 2) return cond;
			const field = cond[0];
			const op = cond[1];
			const fieldIndex =
				typeof field === "string"
					? this.schema.getFieldIndex(tableIndex, field)
					: field;
			return cond.length === 2
				? [fieldIndex, op]
				: [
						fieldIndex,
						op,
						this.schema.encodeFieldValue(
							tableIndex,
							fieldIndex as number,
							cond[2],
						),
					];
		});
	}

	private encodeOrderBy(tableIndex: number, raw: unknown): unknown {
		if (!Array.isArray(raw)) return raw;
		return raw.map((tuple) => {
			if (!Array.isArray(tuple) || tuple.length !== 2) return tuple;
			const field = tuple[0];
			const dir = tuple[1];
			const fieldIndex =
				typeof field === "string"
					? this.schema.getFieldIndex(tableIndex, field)
					: field;
			return [fieldIndex, dir];
		});
	}

	private decodeWriteCommitted(raw: unknown[]): WriteCommitted | null {
		if (raw.length !== 2 || !isNonNegativeSafeInteger(raw[1])) return null;
		return { type: "WriteCommitted", id: raw[1] };
	}

	private decodeWriteError(raw: unknown[]): WriteError | null {
		if (
			raw.length !== 5 ||
			!isNonNegativeSafeInteger(raw[1]) ||
			typeof raw[2] !== "string" ||
			typeof raw[3] !== "string" ||
			!(raw[4] === null || isNonNegativeSafeInteger(raw[4]))
		) {
			return null;
		}
		const message: WriteError = {
			type: "WriteError",
			id: raw[1],
			code: raw[2],
			message: raw[3],
		};
		if (raw[4] !== null) message.batchIndex = raw[4] as number;
		return message;
	}

	private decodeStoreDelta(raw: unknown[]): StoreDelta | null {
		if (!hasValidStoreDeltaHeader(raw)) return null;

		const subId = raw[1] as number;
		const tableIndex = raw[3] as number;
		if (subId < 0 || tableIndex < 0) return null;

		try {
			if (raw[2] === 1) {
				const id = raw[4];
				if (!isWireDocId(id)) return null;
				const path = this.schema.decodePath([tableIndex, id]);
				return { type: "StoreDelta", subId, ops: [{ op: "remove", path }] };
			}

			if (!Array.isArray(raw[4])) return null;
			const value = this.schema.decodeRecord(tableIndex, raw[4]);
			if (typeof value.id !== "string") return null;
			const path = this.schema.decodePath([tableIndex, value.id]);
			return {
				type: "StoreDelta",
				subId,
				ops: [{ op: "set", path, value }],
			};
		} catch {
			return null;
		}
	}

	private decodeRow(tableIndex: number, row: JsonValue): JsonValue {
		if (!Array.isArray(row)) throw new Error("Invalid positional store record");
		return this.schema.decodeRecord(tableIndex, row);
	}

	private decodePresenceBroadcast(raw: unknown[]): PresenceBroadcast | null {
		if (
			raw.length !== 3 ||
			raw[0] !== WireMessageType.PresenceBroadcast ||
			!isNonNegativeSafeInteger(raw[1]) ||
			!Array.isArray(raw[2])
		) {
			return null;
		}

		try {
			const users: PresenceBroadcast["users"] = [];
			for (const entry of raw[2]) {
				const decoded = this.decodePresenceEntry(entry);
				if (!decoded) return null;
				users.push(decoded);
			}
			return { type: "PresenceBroadcast", subId: raw[1], users };
		} catch {
			return null;
		}
	}

	private decodePresenceEntry(
		entry: unknown,
	): PresenceBroadcast["users"][number] | null {
		if (!isPresenceEntryHeader(entry)) return null;
		const [userId, tag] = entry;
		if (entry.length !== PRESENCE_EVENT_ARITIES[tag]) return null;

		const event = PRESENCE_EVENT_NAMES[tag];
		const decoded: PresenceBroadcast["users"][number] = { userId, event };
		if (event !== "leave") {
			if (!isSparseFieldArray(entry[2])) return null;
			decoded.data = this.schema.decodePresenceUserValue(entry[2]);
		}
		if (event === "join") {
			if (!isNonNegativeSafeInteger(entry[3])) return null;
			decoded.joinedAt = entry[3];
		}
		return decoded;
	}

	private decodeSharedStateBroadcast(
		raw: unknown[],
	): SharedStateBroadcast | null {
		if (
			raw.length !== 3 ||
			raw[0] !== WireMessageType.SharedStateBroadcast ||
			!isNonNegativeSafeInteger(raw[1]) ||
			!Array.isArray(raw[2])
		) {
			return null;
		}

		try {
			const data: SharedStateBroadcast["data"] = [];
			for (const patch of raw[2]) {
				if (!isSparseFieldArray(patch)) return null;
				data.push(this.schema.decodePresenceSharedValue(patch));
			}
			return { type: "SharedStateBroadcast", subId: raw[1], data };
		} catch {
			return null;
		}
	}

	private decodeActionForward(raw: unknown[]): ActionForward | null {
		if (
			raw.length !== 7 ||
			raw[0] !== WireMessageType.ActionForward ||
			!isNonNegativeSafeInteger(raw[1]) ||
			!(raw[2] instanceof Uint8Array) ||
			raw[2].length !== 16 ||
			!isNonNegativeSafeInteger(raw[3]) ||
			!isSparseFieldArray(raw[4]) ||
			!isPlainObject(raw[5]) ||
			typeof raw[6] !== "string"
		) {
			return null;
		}

		try {
			return {
				type: "ActionForward",
				execId: raw[1],
				userId: this.schema.decodeUserId(raw[2]),
				action_id: raw[3],
				params: raw[4] as SparseFieldArray,
				claims: raw[5] as Record<string, JsonValue>,
				namespace: raw[6],
			};
		} catch {
			return null;
		}
	}

	private mapSchemaEncodingError(err: unknown): ZyncBaseError {
		if (err instanceof ZyncBaseError) return err;

		if (err instanceof SchemaError) {
			if (err.code === "TABLE_NOT_FOUND") {
				return new ZyncBaseError(err.message, {
					code: ErrorCodes.COLLECTION_NOT_FOUND,
					category: "validation",
					retryable: false,
				});
			}
			if (err.code === "FIELD_NOT_FOUND") {
				return new ZyncBaseError(err.message, {
					code: ErrorCodes.FIELD_NOT_FOUND,
					category: "validation",
					retryable: false,
				});
			}
		}

		const message =
			err instanceof Error ? err.message : "Schema encoding failed";
		return new ZyncBaseError(message, {
			code: ErrorCodes.INVALID_MESSAGE,
			category: "validation",
			retryable: false,
		});
	}
}

export function errorResponseToError(err: ErrorResponse): ZyncBaseError {
	return ZyncBaseError.fromServerResponse(err);
}
