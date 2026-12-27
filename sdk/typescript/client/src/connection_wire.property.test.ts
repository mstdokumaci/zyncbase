import { describe, expect, test } from "bun:test";
import { decode, decodeMulti, encode } from "@msgpack/msgpack";
import fc from "fast-check";
import { ConnectionWireCodec, WireMessageType } from "./connection_wire.js";
import { packDocId } from "./doc_id.js";
import type { SchemaSync } from "./types.js";
import { MsgReader } from "./wire_raw.js";
import { writeMsgpack } from "./wire_writer.js";

const SCHEMA_SYNC: SchemaSync = {
	type: "SchemaSync",
	version: "1.0.0",
	tables: ["users", "tasks"],
	fields: [
		["id", "name", "active", "score", "tags", "blob"],
		[
			"id",
			"title",
			"status",
			"priority",
			"count",
			"blob",
			"meta__city",
			"meta__zip",
			"refs",
			"doc_ids",
		],
	],
	fieldFlags: [
		[0b10, 0, 0, 0, 0, 0b1000],
		[0b10, 0, 0, 0, 0, 0b1000, 0, 0, 0, 0b10],
	],
	fieldEnums: [
		[null, null, null, null, null, null],
		[
			null,
			null,
			["todo", "doing", "done"],
			null,
			null,
			null,
			null,
			null,
			null,
			null,
		],
	],
	presenceUserFields: [
		"name",
		"color",
		"role",
		"typing",
		"done",
		"cursor__anchor__type__client",
		"cursor__anchor__type__name",
		"cursor__anchor__item__clock",
		"cursor__head__type__client",
		"cursor__head__item__clock",
	],
	presenceSharedFields: ["slide", "playing", "cursor__x", "cursor__y"],
};

const idArb = (n: number): string =>
	`018f0000-0000-7000-8000-${n.toString(16).padStart(12, "0")}`;

const leafArb = fc.oneof(
	fc.constant(null),
	fc.boolean(),
	fc.integer({ min: Number.MIN_SAFE_INTEGER, max: Number.MAX_SAFE_INTEGER }),
	fc.double({ noNaN: true, noDefaultInfinity: true }),
	fc.fullUnicodeString({ maxLength: 80 }),
	fc.uint8Array({ maxLength: 40 }),
);

const genericValueArb = fc.oneof(
	leafArb,
	fc.array(leafArb, { maxLength: 8 }),
	fc.dictionary(fc.fullUnicodeString({ minLength: 0, maxLength: 8 }), leafArb, {
		maxKeys: 6,
	}),
	fc.array(fc.array(leafArb, { maxLength: 4 }), { maxLength: 4 }),
);

function readerValue(bytes: Uint8Array): unknown {
	const reader = new MsgReader(bytes);
	const value = reader.readGenericValue();
	expect(reader.pos).toBe(bytes.length);
	return value;
}

async function makePair(): Promise<{
	candidate: ConnectionWireCodec;
	reference: ConnectionWireCodec;
}> {
	const candidate = new ConnectionWireCodec();
	const reference = new ConnectionWireCodec();
	await candidate.schema.processSchemaSync(SCHEMA_SYNC);
	await reference.schema.processSchemaSync(SCHEMA_SYNC);
	return { candidate, reference };
}

function referenceDecode(
	codec: ConnectionWireCodec,
	frame: Uint8Array,
): unknown[] {
	const out: unknown[] = [];
	try {
		for (const raw of decodeMulti(frame)) {
			const msg = codec.decodeMessage(raw);
			if (msg) out.push(msg);
		}
	} catch {
		// Truncated/malformed frames yield the decoded prefix.
	}
	return out;
}

describe("ConnectionWireCodec property parity", () => {
	test("reader decodes any generic value like @msgpack", () => {
		fc.assert(
			fc.property(genericValueArb, (value) => {
				const bytes = encode(value) as Uint8Array;
				expect(readerValue(bytes)).toEqual(decode(bytes));
			}),
			{ numRuns: 200 },
		);
	});

	test("writer encodes any generic value byte-for-byte like @msgpack", () => {
		fc.assert(
			fc.property(genericValueArb, (value) => {
				expect(writeMsgpack(value)).toEqual(encode(value));
			}),
			{ numRuns: 200 },
		);
	});

	test("fused StoreDelta decoding matches generic for random records", async () => {
		const { candidate, reference } = await makePair();
		const docIds = Array.from({ length: 8 }, (_, i) => ({
			uuid: idArb(1000 + i),
			bin: packDocId(idArb(1000 + i)) as Uint8Array,
		}));
		const recordArb = fc.record({
			title: fc.fullUnicodeString({ maxLength: 60 }),
			status: fc.constantFrom("todo", "doing", "done", null),
			priority: fc.integer({ min: -1_000_000, max: 1_000_000 }),
			count: fc.integer({
				min: Number.MIN_SAFE_INTEGER,
				max: Number.MAX_SAFE_INTEGER,
			}),
			blob: fc.option(fc.uint8Array({ maxLength: 300 }), { nil: null }),
			city: fc.option(fc.fullUnicodeString({ maxLength: 20 }), { nil: null }),
			zip: fc.option(fc.fullUnicodeString({ maxLength: 10 }), { nil: null }),
			refs: fc.array(fc.fullUnicodeString({ maxLength: 10 }), { maxLength: 4 }),
			docIndexes: fc.uniqueArray(fc.integer({ min: 0, max: 7 }), {
				maxLength: 3,
			}),
		});
		fc.assert(
			fc.asyncProperty(recordArb, async (row) => {
				const record = [
					docIds[0].bin,
					row.title,
					row.status,
					row.priority,
					row.count,
					row.blob,
					row.city,
					row.zip,
					row.refs,
					row.docIndexes.map((i) => docIds[i].bin),
				];
				const frame = encode([
					WireMessageType.StoreDelta,
					7,
					0,
					1,
					record,
				]) as Uint8Array;
				expect(candidate.decodeMulti(frame)).toEqual(
					referenceDecode(reference, frame),
				);
			}),
			{ numRuns: 100 },
		);
	});

	test("fused presence decoding matches generic for random sparse payloads", async () => {
		const { candidate, reference } = await makePair();
		const userFields = SCHEMA_SYNC.presenceUserFields ?? [];
		const indexArb = fc.integer({ min: 0, max: userFields.length - 1 });
		const sparseArb = fc
			.array(
				fc.tuple(
					indexArb,
					fc.oneof(
						fc.fullUnicodeString({ maxLength: 20 }),
						fc.boolean(),
						fc.integer({ min: -1000, max: 1000 }),
						fc.constant(null),
					),
				),
				{ maxLength: 5 },
			)
			.map((pairs) => pairs.flat());
		fc.assert(
			fc.asyncProperty(
				fc.array(
					fc.tuple(
						fc.integer({ min: 0, max: 7 }),
						fc.integer({ min: 0, max: 2 }),
						sparseArb,
					),
					{ maxLength: 5 },
				),
				async (entries) => {
					for (const [n, tag, sparse] of entries) {
						expectPresenceParity(candidate, reference, n, tag, sparse);
					}
				},
			),
			{ numRuns: 60 },
		);
	});
});

function expectPresenceParity(
	candidate: ConnectionWireCodec,
	reference: ConnectionWireCodec,
	n: number,
	tag: number,
	sparse: unknown[],
): void {
	const userId = packDocId(idArb(2000 + n)) as Uint8Array;
	const check = (frame: Uint8Array) => {
		expect(candidate.decodeMulti(frame)).toEqual(
			referenceDecode(reference, frame),
		);
	};
	if (tag === 2) {
		check(
			encode([WireMessageType.PresenceBroadcast, [[userId, 2]]]) as Uint8Array,
		);
	} else if (sparse.length % 2 === 0) {
		const entry =
			tag === 0
				? [userId, 0, sparse, 1_700_000_000_000 + n]
				: [userId, 1, sparse];
		check(encode([WireMessageType.PresenceBroadcast, [entry]]) as Uint8Array);
	}
	check(
		encode([
			WireMessageType.SharedStateBroadcast,
			[sparse.map((item, i) => (i % 2 === 0 ? i % 4 : item))],
		]) as Uint8Array,
	);
}
