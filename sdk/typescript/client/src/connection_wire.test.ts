import { describe, expect, test } from "bun:test";
import { decode, decodeMulti, encode } from "@msgpack/msgpack";
import { ConnectionWireCodec, WireMessageType } from "./connection_wire.js";
import { packDocId } from "./doc_id.js";
import { buildBatch, buildSet } from "./store_wire.js";
import { encodeToBuffer } from "./test-helpers.js";
import type { InboundMessage, StoreDelta } from "./types.js";
import { generateUUIDv7 } from "./uuid.js";

async function makeCodec(): Promise<ConnectionWireCodec> {
	const codec = new ConnectionWireCodec();
	await codec.applySchemaSync({
		type: "SchemaSync",
		version: "1.0.0",
		tables: ["users"],
		fields: [["id", "name", "address__city"]],
		fieldFlags: [[0b10, 0, 0]],
		presenceUserFields: ["cursor__x", "cursor__y", "status"],
		presenceSharedFields: ["slide", "playing"],
		actions: ["checkout", "player_move"],
		actionParams: [["cart_id", "qty"], ["direction"]],
		actionReturns: [["order_id"], []],
		actionFlags: [0b01, 0b10],
	});
	return codec;
}

async function makeAddressCodec(): Promise<ConnectionWireCodec> {
	const codec = new ConnectionWireCodec();
	await codec.applySchemaSync({
		type: "SchemaSync",
		version: "1.0.0",
		tables: ["users"],
		fields: [["id", "name", "address__city", "address__zip"]],
		fieldFlags: [[0b10, 0, 0, 0]],
		presenceUserFields: ["cursor__x", "cursor__y", "status"],
		presenceSharedFields: ["slide", "playing"],
		actions: ["checkout", "player_move"],
		actionParams: [["cart_id", "qty"], ["direction"]],
		actionReturns: [["order_id"], []],
		actionFlags: [0b01, 0b10],
	});
	return codec;
}

/** First message in a frame, or null when the frame decodes to nothing. */
const decodeOne = (
	codec: ConnectionWireCodec,
	data: ArrayBuffer | Uint8Array,
): InboundMessage | null => codec.decodeMulti(data)[0] ?? null;

describe("ConnectionWireCodec", () => {
	test("preserves Unix-microsecond timestamps as exact numbers", () => {
		const timestamp = 1_800_000_000_000_003;
		expect(decode(encode(timestamp))).toBe(timestamp);
	});

	test("strips client-only presence target metadata from the wire", async () => {
		const codec = await makeCodec();
		const encoded = codec.encode(
			{
				type: "PresenceSet",
				data: { status: "active" },
				targetNamespace: "room-a",
			} as unknown as Parameters<typeof codec.encode>[0],
			9,
		);
		const wire = decode(encoded.bytes) as unknown[];
		expect(wire).toEqual([WireMessageType.PresenceSet, 9, [2, "active"]]);
	});

	test("encodes schema-aware query fields", async () => {
		const codec = await makeCodec();
		const encoded = codec.encode(
			{
				type: "StoreQuery",
				table_index: "users",
				conditions: [["name", 0, "Ada"]],
				orderBy: [
					["address__city", 1],
					["name", 0],
				],
			},
			7,
		);

		expect(encoded.context).toEqual({
			type: "StoreQuery",
			responseTableIndex: 0,
		});
		expect(decode(encoded.bytes)).toEqual([
			WireMessageType.StoreQuery,
			7,
			0,
			[[1, 0, "Ada"]],
			[],
			[
				[2, 1],
				[1, 0],
			],
			null,
			null,
		]);
	});

	test("keeps load-more response table context off the wire", async () => {
		const codec = await makeCodec();
		const encoded = codec.encode(
			{
				type: "StoreLoadMore",
				subId: 9,
				nextCursor: "next",
			},
			8,
			0,
		);

		expect(encoded.context).toEqual({
			type: "StoreLoadMore",
			responseTableIndex: 0,
		});
		expect(decode(encoded.bytes)).toEqual([
			WireMessageType.StoreLoadMore,
			8,
			9,
			"next",
		]);
	});

	test("decodes schema-aware deltas", async () => {
		const codec = await makeCodec();
		const msg = decodeOne(
			codec,
			encodeToBuffer({
				type: "StoreDelta",
				subId: 1,
				ops: [
					{
						op: "set",
						path: [0, "u1"],
						value: ["u1", "Ada", "London"],
					},
				],
			}),
		) as StoreDelta;

		expect(msg).toEqual({
			type: "StoreDelta",
			subId: 1,
			ops: [
				{
					op: "set",
					path: ["users", "u1"],
					value: { id: "u1", name: "Ada", address: { city: "London" } },
				},
			],
		});
	});

	test("decodes numeric remove ids and rejects old or malformed deltas", async () => {
		const codec = await makeCodec();
		expect(
			decodeOne(codec, encode([WireMessageType.StoreDelta, 1, 1, 0, 42])),
		).toEqual({
			type: "StoreDelta",
			subId: 1,
			ops: [{ op: "remove", path: ["users", "42"] }],
		});
		expect(
			decodeOne(codec, encode([WireMessageType.StoreDelta, 1, 0, 0, ["u1"]])),
		).toBeNull();
		expect(
			decodeOne(
				codec,
				encode([WireMessageType.StoreDelta, 1, 0, 0, "u1", null]),
			),
		).toBeNull();
		expect(
			decodeOne(codec, encode([WireMessageType.StoreDelta, 1, 1, 0, null])),
		).toBeNull();
		expect(
			decodeOne(codec, encode([WireMessageType.StoreDelta, 1, 0, 99, []])),
		).toBeNull();
	});

	test("decodes compact presence and shared-state broadcasts", async () => {
		const codec = await makeCodec();
		const joinId = new Uint8Array(16).fill(1);
		const updateId = new Uint8Array(16).fill(2);
		const leaveId = new Uint8Array(16).fill(3);

		expect(
			decodeOne(
				codec,
				encode([
					WireMessageType.PresenceBroadcast,
					7,
					[
						[joinId, 0, [0, 10, 1, 20, 2, "active"], 1234],
						[updateId, 1, [0, 11]],
						[leaveId, 2],
					],
				]),
			),
		).toEqual({
			type: "PresenceBroadcast",
			subId: 7,
			users: [
				{
					userId: joinId,
					event: "join",
					data: { cursor: { x: 10, y: 20 }, status: "active" },
					joinedAt: 1234,
				},
				{
					userId: updateId,
					event: "update",
					data: { cursor: { x: 11 } },
				},
				{ userId: leaveId, event: "leave" },
			],
		});

		expect(
			decodeOne(
				codec,
				encode([
					WireMessageType.SharedStateBroadcast,
					8,
					[
						[0, 4],
						[1, true],
					],
				]),
			),
		).toEqual({
			type: "SharedStateBroadcast",
			subId: 8,
			data: [{ slide: 4 }, { playing: true }],
		});
	});

	test("rejects malformed compact presence pushes and old map forms", async () => {
		const codec = await makeCodec();
		const id = new Uint8Array(16);
		const presence = WireMessageType.PresenceBroadcast;
		const shared = WireMessageType.SharedStateBroadcast;
		const malformed: Array<[string, unknown]> = [
			["unknown array type", [0x7f, 1, []]],
			["short top level", [presence, 1]],
			["long top level", [presence, 1, [], null]],
			["negative subId", [presence, -1, []]],
			["fractional subId", [presence, 1.5, []]],
			["unsafe subId", [presence, Number.MAX_SAFE_INTEGER + 1, []]],
			["non-array payload", [presence, 1, null]],
			["non-array entry", [presence, 1, [null]]],
			["short entry", [presence, 1, [[id]]]],
			["invalid tag", [presence, 1, [[id, 3]]]],
			["fractional tag", [presence, 1, [[id, 1.5, []]]]],
			["string event", [presence, 1, [[id, "join", [], 1]]]],
			["join arity mismatch", [presence, 1, [[id, 0, []]]]],
			["leave arity mismatch", [presence, 1, [[id, 2, null]]]],
			["non-binary userId", [presence, 1, [["id", 2]]]],
			["wrong userId length", [presence, 1, [[new Uint8Array(15), 2]]]],
			["non-array data", [presence, 1, [[id, 1, null]]]],
			["odd-length data", [presence, 1, [[id, 1, [0]]]]],
			["negative field index", [presence, 1, [[id, 1, [-1, 1]]]]],
			["fractional field index", [presence, 1, [[id, 1, [0.5, 1]]]]],
			["unknown user field", [presence, 1, [[id, 1, [99, 1]]]]],
			["negative joinedAt", [presence, 1, [[id, 0, [], -1]]]],
			["fractional joinedAt", [presence, 1, [[id, 0, [], 1.5]]]],
			[
				"unsafe joinedAt",
				[presence, 1, [[id, 0, [], Number.MAX_SAFE_INTEGER + 1]]],
			],
			["shared top-level arity", [shared, 1, [], null]],
			["shared non-array payload", [shared, 1, null]],
			["shared non-array patch", [shared, 1, [null]]],
			["shared odd-length patch", [shared, 1, [[0]]]],
			["shared invalid field index", [shared, 1, [[99, 1]]]],
		];

		for (const [name, raw] of malformed) {
			expect(decodeOne(codec, encode(raw)), name).toBeNull();
		}
		expect(
			decodeOne(codec, encode({ type: presence, subId: 1, users: [] })),
		).toBeNull();
		expect(
			decodeOne(codec, encode({ type: shared, subId: 1, data: [] })),
		).toBeNull();
	});

	test("decodeMulti decodes compact presence and shared pushes", async () => {
		const codec = await makeCodec();
		const id = new Uint8Array(16);
		const frame = new Uint8Array([
			...encode([WireMessageType.PresenceBroadcast, 1, [[id, 2]]]),
			...encode([WireMessageType.SharedStateBroadcast, 2, [[0, 3]]]),
			...new Uint8Array(encodeToBuffer({ type: "ok", id: 7 })),
		]);

		expect(codec.decodeMulti(frame)).toEqual([
			{
				type: "PresenceBroadcast",
				subId: 1,
				users: [{ userId: id, event: "leave" }],
			},
			{ type: "SharedStateBroadcast", subId: 2, data: [{ slide: 3 }] },
			{ type: "ok", id: 7 },
		]);
	});

	test("decodeMulti drops malformed compact presence between valid messages", async () => {
		const codec = await makeCodec();
		const frame = new Uint8Array([
			...new Uint8Array(encodeToBuffer({ type: "ok", id: 1 })),
			...encode([
				WireMessageType.PresenceBroadcast,
				1,
				[[new Uint8Array(15), 2]],
			]),
			...new Uint8Array(encodeToBuffer({ type: "ok", id: 2 })),
		]);

		expect(codec.decodeMulti(frame)).toEqual([
			{ type: "ok", id: 1 },
			{ type: "ok", id: 2 },
		]);
	});

	test("decodeMulti decodes all concatenated messages in a frame", async () => {
		const codec = await makeCodec();
		const ok = encodeToBuffer({ type: "ok", id: 7 });
		const delta = encodeToBuffer({
			type: "StoreDelta",
			subId: 1,
			ops: [
				{
					op: "set",
					path: [0, "u1"],
					value: ["u1", "Ada", "London"],
				},
			],
		});
		const frame = new Uint8Array(ok.byteLength + delta.byteLength);
		frame.set(new Uint8Array(ok), 0);
		frame.set(new Uint8Array(delta), ok.byteLength);

		const msgs = codec.decodeMulti(frame);
		expect(msgs).toHaveLength(2);
		expect(msgs[0]).toEqual({ type: "ok", id: 7 });
		expect(msgs[1]).toEqual({
			type: "StoreDelta",
			subId: 1,
			ops: [
				{
					op: "set",
					path: ["users", "u1"],
					value: { id: "u1", name: "Ada", address: { city: "London" } },
				},
			],
		});
	});

	test("decodeMulti handles single-message, empty, and invalid frames", async () => {
		const codec = await makeCodec();
		const single = codec.decodeMulti(encodeToBuffer({ type: "ok", id: 1 }));
		expect(single).toHaveLength(1);
		expect(single[0]).toEqual({ type: "ok", id: 1 });
		expect(codec.decodeMulti(new ArrayBuffer(0))).toEqual([]);
		expect(codec.decodeMulti(new Uint8Array([0xc1]))).toEqual([]);
		expect(
			decodeOne(codec, encode([WireMessageType.StoreDelta, 1, 0, 0, null])),
		).toBeNull();
	});

	test("decodeMulti drops a malformed delta and continues", async () => {
		const codec = await makeCodec();
		const malformed = encode([WireMessageType.StoreDelta, 1, 0, 0, ["u1"]]);
		const ok = new Uint8Array(encodeToBuffer({ type: "ok", id: 7 }));
		const frame = new Uint8Array(malformed.byteLength + ok.byteLength);
		frame.set(malformed, 0);
		frame.set(ok, malformed.byteLength);

		expect(codec.decodeMulti(frame)).toEqual([{ type: "ok", id: 7 }]);
	});

	test("decodes WriteCommitted and WriteError by request id", async () => {
		const codec = await makeCodec();
		// The server's 11-byte WriteCommitted: [0x19, id: u64 42].
		const committed = new Uint8Array([
			0x92, 0x19, 0xcf, 0, 0, 0, 0, 0, 0, 0, 42,
		]);
		expect(decodeOne(codec, committed)).toEqual({
			type: "WriteCommitted",
			id: 42,
		});

		const failed = encodeToBuffer({
			type: "WriteError",
			id: 43,
			code: "UNIQUE_CONSTRAINT_VIOLATED",
			message: "duplicate",
			batchIndex: 1,
		});
		expect(decodeOne(codec, failed)).toEqual({
			type: "WriteError",
			id: 43,
			code: "UNIQUE_CONSTRAINT_VIOLATED",
			message: "duplicate",
			batchIndex: 1,
		});
	});

	test("decodes every correlated store row through one nested record path", async () => {
		const codec = await makeCodec();
		for (const type of [
			"StoreQuery",
			"StoreSubscribe",
			"StoreLoadMore",
		] as const) {
			const ok = codec.decodeOkResponse(
				{
					type: "ok",
					id: 2,
					value: [["u1", "Ada", "London"]] as never,
				},
				{ type, responseTableIndex: 0 },
			);

			expect(ok.value).toEqual([
				{ id: "u1", name: "Ada", address: { city: "London" } },
			]);
		}
	});

	test("rejects malformed correlated store rows", async () => {
		const codec = await makeCodec();
		for (const type of [
			"StoreQuery",
			"StoreSubscribe",
			"StoreLoadMore",
		] as const) {
			expect(() =>
				codec.decodeOkResponse(
					{ type: "ok", id: 2, value: null },
					{ type, responseTableIndex: 0 },
				),
			).toThrow("Invalid positional store response");
			expect(() =>
				codec.decodeOkResponse(
					{ type: "ok", id: 2, value: [null] },
					{ type, responseTableIndex: 0 },
				),
			).toThrow("Invalid positional store record");
			expect(() =>
				codec.decodeOkResponse(
					{ type: "ok", id: 2, value: [["u1"]] as never },
					{ type, responseTableIndex: 0 },
				),
			).toThrow("record field count 1 does not match schema field count 3");
		}
	});
});

describe("ConnectionWireCodec actions", () => {
	test("encodes ActionCall params and correlates the action name", async () => {
		const codec = await makeCodec();
		const encoded = codec.encode(
			{
				type: "ActionCall",
				action_id: "checkout",
				params: { cart_id: "c1", qty: 2 },
				timeoutMs: 500,
			},
			9,
		);

		expect(encoded.context).toEqual({
			type: "ActionCall",
			responseTableIndex: undefined,
			actionName: "checkout",
		});
		expect(decode(encoded.bytes)).toEqual([
			WireMessageType.ActionCall,
			9,
			0,
			500,
			[0, "c1", 1, 2],
		]);
	});

	test("omits timeoutMs when not provided", async () => {
		const codec = await makeCodec();
		const encoded = codec.encode(
			{ type: "ActionCall", action_id: "checkout", params: { cart_id: "c1" } },
			10,
		);
		expect(decode(encoded.bytes)).toEqual([
			WireMessageType.ActionCall,
			10,
			0,
			null,
			[0, "c1"],
		]);
	});

	test("encodes ActionRegister action ids", async () => {
		const codec = await makeCodec();
		const encoded = codec.encode(
			{ type: "ActionRegister", action_ids: ["checkout"] },
			3,
		);
		expect(decode(encoded.bytes)).toEqual([
			WireMessageType.ActionRegister,
			3,
			[0],
			null,
		]);
		const pattern = codec.encode(
			{ type: "ActionRegister", action_ids: ["checkout"], pattern: "room:*" },
			4,
		);
		expect(decode(pattern.bytes)).toEqual([
			WireMessageType.ActionRegister,
			4,
			[0],
			"room:*",
		]);
	});

	test("encodes ActionUnregister for listed or all actions", async () => {
		const codec = await makeCodec();
		const all = codec.encode({ type: "ActionUnregister" }, 5);
		expect(decode(all.bytes)).toEqual([
			WireMessageType.ActionUnregister,
			5,
			null,
		]);
		const listed = codec.encode(
			{ type: "ActionUnregister", action_ids: ["checkout"] },
			6,
		);
		expect(decode(listed.bytes)).toEqual([
			WireMessageType.ActionUnregister,
			6,
			[0],
		]);
	});

	test("encodes ActionReply payloads verbatim", async () => {
		const codec = await makeCodec();
		const encoded = codec.encode(
			{
				type: "ActionReply",
				execId: 4,
				ok: false,
				payload: ["INSUFFICIENT_FUNDS", "too poor"],
			},
			0,
		);
		expect(decode(encoded.bytes)).toEqual([
			WireMessageType.ActionReply,
			0,
			4,
			false,
			["INSUFFICIENT_FUNDS", "too poor"],
		]);
	});

	test("decodes ActionForward tuples with bin16 userId and claims", async () => {
		const codec = await makeCodec();
		const userId = generateUUIDv7();
		const decoded = codec.decodeMessage([
			WireMessageType.ActionForward,
			5,
			packDocId(userId, "INVALID_MESSAGE"),
			2,
			[0, "up"],
			{ role: "member", tenant_id: 42 },
			"room:a",
		]);

		expect(decoded).toEqual({
			type: "ActionForward",
			execId: 5,
			userId,
			action_id: 2,
			params: [0, "up"],
			claims: { role: "member", tenant_id: 42 },
			namespace: "room:a",
		});
	});

	test("rejects malformed ActionForward tuples", async () => {
		const codec = await makeCodec();
		expect(codec.decodeMessage([WireMessageType.ActionForward, 5])).toBeNull();
		const userId = generateUUIDv7();
		const forward = (
			params: unknown,
			claims: unknown,
			...namespace: unknown[]
		): unknown[] => [
			WireMessageType.ActionForward,
			5,
			packDocId(userId, "INVALID_MESSAGE"),
			2,
			params,
			claims,
			...namespace,
		];
		// The six-element tuple without the namespace is invalid.
		expect(codec.decodeMessage(forward([0, "up"], {}))).toBeNull();
		// The namespace must be a string.
		expect(codec.decodeMessage(forward([0, "up"], {}, 7))).toBeNull();
		// Params must be an even-length sparse field array.
		expect(
			codec.decodeMessage(forward([0], { role: "member" }, "room:a")),
		).toBeNull();
		// Claims must be a plain map, not an array or null.
		expect(codec.decodeMessage(forward([0, "up"], [], "room:a"))).toBeNull();
		expect(codec.decodeMessage(forward([0, "up"], null, "room:a"))).toBeNull();
		// Binary values decode from msgpack `bin` and must not pass as a claims map.
		expect(
			codec.decodeMessage(forward([0, "up"], new Uint8Array([1]), "room:a")),
		).toBeNull();
		// Class instances (e.g. a msgpack timestamp decoded as `Date`) must not
		// pass the plain-object guard.
		expect(
			codec.decodeMessage(forward([0, "up"], new Date(0), "room:a")),
		).toBeNull();
	});

	test("decodes sync ActionCall ok responses into actionResult", async () => {
		const codec = await makeCodec();
		const ok = codec.decodeOkResponse(
			{ type: "ok", id: 1, value: [0, "order-9"] },
			{ type: "ActionCall", actionName: "checkout" },
		);
		expect(ok.actionResult).toEqual({ order_id: "order-9" });
		expect(ok.value).toBeUndefined();
	});

	test("leaves async ActionCall ok responses untouched", async () => {
		const codec = await makeCodec();
		const ok = codec.decodeOkResponse(
			{ type: "ok", id: 2 },
			{ type: "ActionCall", actionName: "player_move" },
		);
		expect(ok.actionResult).toBeUndefined();
		expect(ok.id).toBe(2);
	});
});

describe("ConnectionWireCodec conditional writes", () => {
	test("encodes StoreSet if conditions and increment batch ops", async () => {
		const codec = await makeCodec();
		const id = generateUUIDv7();

		const setEncoded = codec.encode(
			{
				type: "StoreSet",
				path: ["users", id],
				value: { name: "Ada" },
				if: { conditions: [["name", 0, "Ada"]] },
			},
			1,
		);
		const setWire = decode(setEncoded.bytes) as unknown[];
		expect(setWire[0]).toBe(WireMessageType.StoreSet);
		expect(setWire[2]).toEqual([0, expect.any(Uint8Array)]);
		expect(setWire[3]).toEqual([1, "Ada"]);
		expect(setWire[4]).toEqual([[[1, 0, "Ada"]], []]);

		const batchEncoded = codec.encode(
			{
				type: "StoreBatch",
				ops: [
					[
						0,
						["users", id],
						{ name: "Ada" },
						{ conditions: [["name", 0, "old"]] },
					],
					[2, ["users", id], "name", -5, { conditions: [["name", 4, 5]] }],
				],
			},
			2,
		);
		const batchWire = decode(batchEncoded.bytes) as unknown[];
		expect(batchWire[0]).toBe(WireMessageType.StoreBatch);
		const ops = batchWire[2] as unknown[][];
		expect(ops[0]).toEqual([
			0,
			[0, expect.any(Uint8Array)],
			[1, "Ada"],
			[[[1, 0, "old"]], []],
		]);
		expect(ops[1]).toEqual([
			2,
			[0, expect.any(Uint8Array)],
			1,
			-5,
			[[[1, 4, 5]], []],
		]);
	});

	test("encodes nested field sets and namespace clears to sparse indices", async () => {
		const codec = await makeAddressCodec();

		const nested = codec.encode(
			buildSet(["users", "u1", "address.city"], "London").message,
			1,
		);
		const nestedWire = decode(nested.bytes) as unknown[];
		expect(nestedWire[2]).toEqual([0, expect.any(Uint8Array)]);
		expect(nestedWire[3]).toEqual([2, "London"]);

		const cleared = codec.encode(
			buildSet(["users", "u1", "address"], null).message,
			2,
		);
		const clearedWire = decode(cleared.bytes) as unknown[];
		expect(clearedWire[3]).toEqual([2, null, 3, null]);

		const batch = codec.encode(
			buildBatch([
				{ op: "set", path: ["users", "u1", "address"], value: null },
			]),
			3,
		);
		const batchWire = decode(batch.bytes) as unknown[];
		const batchOps = batchWire[2] as unknown[][];
		expect(batchOps[0]).toEqual([
			0,
			[0, expect.any(Uint8Array)],
			[2, null, 3, null],
		]);
	});

	test("rejects an unknown nested field before sending", async () => {
		const codec = await makeAddressCodec();
		expect(() =>
			codec.encode(buildSet("users.u1.address.state", null).message, 1),
		).toThrow("unknown field");
	});

	test("encodes a dotted conditional if to the flattened field index", async () => {
		const codec = await makeCodec();
		const command = buildSet(
			"users.u1",
			{ name: "Ada" },
			{ if: { "address.city": "London" } },
		);
		const encoded = codec.encode(command.message, 1);
		const wire = decode(encoded.bytes) as unknown[];
		expect(wire[4]).toEqual([[[2, 0, "London"]], []]);
	});
});

describe("ConnectionWireCodec raw StoreDelta decoding", () => {
	async function makeEnumCodec(): Promise<ConnectionWireCodec> {
		const codec = new ConnectionWireCodec();
		await codec.applySchemaSync({
			type: "SchemaSync",
			version: "1.0.0",
			tables: ["tasks"],
			fields: [
				[
					"id",
					"title",
					"status",
					"priority",
					"done",
					"tags",
					"blob",
					"meta__city",
				],
			],
			fieldFlags: [[0b10, 0, 0, 0, 0, 0, 0b1000, 0]],
			fieldEnums: [
				[null, null, ["todo", "doing", "done"], null, null, null, null, null],
			],
		});
		return codec;
	}

	test("decodes a set delta with enums, bytes, arrays, and nested fields", async () => {
		const codec = await makeEnumCodec();
		const id = generateUUIDv7();
		const frame = encode([
			WireMessageType.StoreDelta,
			9,
			0,
			0,
			[
				packDocId(id),
				"Write docs",
				"doing",
				5,
				true,
				["a", "b"],
				new Uint8Array([1, 2, 3]),
				"Berlin",
			],
		]) as Uint8Array;

		expect(codec.decodeMulti(frame)).toEqual([
			{
				type: "StoreDelta",
				subId: 9,
				ops: [
					{
						op: "set",
						path: ["tasks", id],
						value: {
							id,
							title: "Write docs",
							status: "doing",
							priority: 5,
							done: true,
							tags: ["a", "b"],
							blob: new Uint8Array([1, 2, 3]),
							meta: { city: "Berlin" },
						},
					},
				],
			},
		]);
	});

	test("decodes remove and mixed frames in order", async () => {
		const codec = await makeEnumCodec();
		const removedId = generateUUIDv7();
		const frame = new Uint8Array([
			...encode([WireMessageType.WriteCommitted, 3]),
			...encode([WireMessageType.StoreDelta, 4, 1, 0, packDocId(removedId)]),
		]);

		expect(codec.decodeMulti(frame)).toEqual([
			{ type: "WriteCommitted", id: 3 },
			{
				type: "StoreDelta",
				subId: 4,
				ops: [{ op: "remove", path: ["tasks", removedId] }],
			},
		]);
	});

	test("decodes a delta followed by an ack in the same frame", async () => {
		const codec = await makeEnumCodec();
		const id = generateUUIDv7();
		const frame = new Uint8Array([
			...encode([
				WireMessageType.StoreDelta,
				4,
				0,
				0,
				[packDocId(id), "x", "todo", 0, false, [], null, null],
			]),
			...encode([WireMessageType.WriteCommitted, 5]),
		]);

		const decoded = codec.decodeMulti(frame);
		expect(decoded.map((message) => message.type)).toEqual([
			"StoreDelta",
			"WriteCommitted",
		]);
	});

	test("keeps earlier messages when a later delta is truncated", async () => {
		const codec = await makeEnumCodec();
		const id = generateUUIDv7();
		const valid = encode([
			WireMessageType.StoreDelta,
			1,
			0,
			0,
			[packDocId(id), "x", "todo", 0, false, [], null, null],
		]) as Uint8Array;
		const trailing = encode([
			WireMessageType.StoreDelta,
			2,
			0,
			0,
			[packDocId(id), "y", "done", 0, false, [], null, null],
		]) as Uint8Array;
		const frame = new Uint8Array([...valid, ...trailing.slice(0, -2)]);

		expect(codec.decodeMulti(frame)).toEqual([
			{
				type: "StoreDelta",
				subId: 1,
				ops: [
					{
						op: "set",
						path: ["tasks", id],
						value: {
							id,
							title: "x",
							status: "todo",
							priority: 0,
							done: false,
							tags: [],
							blob: null,
							meta: { city: null },
						},
					},
				],
			},
		]);
	});

	test("preserves nil enum values", async () => {
		const codec = await makeEnumCodec();
		const id = generateUUIDv7();
		const frame = encode([
			WireMessageType.StoreDelta,
			1,
			0,
			0,
			[packDocId(id), "x", null, 0, false, [], null, null],
		]) as Uint8Array;

		const decoded = codec.decodeMulti(frame)[0] as StoreDelta;
		const value = decoded.ops[0].value as Record<string, unknown>;
		expect(value.status).toBeNull();
		expect(value.blob).toBeNull();
	});

	test("falls back to the generic decoder for non-enum tables", async () => {
		const codec = await makeCodec();
		const id = generateUUIDv7();
		const frame = encode([
			WireMessageType.StoreDelta,
			2,
			0,
			0,
			[packDocId(id), "Ada", "London"],
		]) as Uint8Array;

		const decoded = codec.decodeMulti(frame) as StoreDelta[];
		expect(decoded[0].ops[0].value).toEqual({
			id,
			name: "Ada",
			address: { city: "London" },
		});
	});

	test("matches the generic decoder for mixed scalar shapes", async () => {
		const codec = new ConnectionWireCodec();
		await codec.applySchemaSync({
			type: "SchemaSync",
			version: "1.0.0",
			tables: ["tasks"],
			fields: [
				[
					"id",
					"title",
					"status",
					"count",
					"ratio",
					"flag",
					"tags",
					"blob",
					"nested__x",
					"nested__y",
				],
			],
			fieldFlags: [[0b10, 0, 0, 0, 0, 0, 0, 0b1000, 0, 0]],
			fieldEnums: [
				[null, null, ["a", "b"], null, null, null, null, null, null, null],
			],
		});
		const ids = [generateUUIDv7(), generateUUIDv7()];
		const frame = new Uint8Array([
			...encode([
				WireMessageType.StoreDelta,
				1,
				0,
				0,
				[
					packDocId(ids[0]),
					"Grüße",
					"a",
					-42,
					1.5,
					true,
					["x", "y"],
					new Uint8Array([0, 255, 7]),
					7,
					null,
				],
			]),
			...encode([
				WireMessageType.StoreDelta,
				2,
				0,
				0,
				[packDocId(ids[1]), "", "b", 0, -0.25, false, [], null, -1, 2],
			]),
		]);

		const generic: InboundMessage[] = [];
		for (const raw of decodeMulti(frame)) {
			const message = codec.decodeMessage(raw);
			if (message) generic.push(message);
		}
		expect(codec.decodeMulti(frame)).toEqual(generic);
	});
});
