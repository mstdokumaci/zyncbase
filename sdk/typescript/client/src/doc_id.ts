import { ErrorCodes, ZyncBaseError } from "./errors.js";

export const DOC_ID_BYTE_LENGTH = 16;
export const SHORT_ID_MAX_LENGTH = 24;
export const SHORT_ID_ALPHABET = "-0123456789_abcdefghijklmnopqrstuvwxyz";

const SHORT_BASE = 39n;
const SHORT_DIGITS = 24;
const HEX_NIBBLE = new Int8Array(103).fill(-1);
for (let i = 0; i < 10; i += 1) HEX_NIBBLE[48 + i] = i;
for (let i = 0; i < 6; i += 1) HEX_NIBBLE[97 + i] = 10 + i;
const DOC_ID_CACHE_LIMIT = 4096;
const shortDocIdHotCache: Array<
	{ packed: Uint8Array; id: string } | undefined
> = new Array(DOC_ID_CACHE_LIMIT);
const docIdSortFamilyCache = new Map<string, 0 | 1 | 2>();
const uuidDecodeCachePrimary: Array<
	{ packed: Uint8Array; id: string } | undefined
> = new Array(DOC_ID_CACHE_LIMIT);
const uuidDecodeCacheSecondary: Array<
	{ packed: Uint8Array; id: string } | undefined
> = new Array(DOC_ID_CACHE_LIMIT);

const shortCharToDigit = new Map<string, number>(
	Array.from(SHORT_ID_ALPHABET, (char, index) => [char, index + 1]),
);

function invalidDocIdError(message: string, code: string): ZyncBaseError {
	return new ZyncBaseError(message, {
		code,
		category: code === ErrorCodes.INVALID_PATH ? "client" : "validation",
		retryable: false,
	});
}

function bytesToBigInt(bytes: Uint8Array): bigint {
	// DataView 2×64 vs 16× loop: 7x faster for short path (20ms vs 143ms)
	const view = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
	const hi = view.getBigUint64(0, false);
	const lo = view.getBigUint64(8, false);
	return (hi << 64n) | lo;
}

function bigIntToBytes(value: bigint): Uint8Array {
	const bytes = new Uint8Array(DOC_ID_BYTE_LENGTH);
	let remaining = value;
	for (let i = DOC_ID_BYTE_LENGTH - 1; i >= 0; i -= 1) {
		bytes[i] = Number(remaining & 0xffn);
		remaining >>= 8n;
	}
	return bytes;
}

const HEX2 = (() => {
	const table: string[] = new Array(256);
	for (let i = 0; i < 256; i += 1) {
		table[i] = i.toString(16).padStart(2, "0");
	}
	return table;
})();

export function formatUuidBytes(bytes: Uint8Array): string {
	return (
		HEX2[bytes[0]] +
		HEX2[bytes[1]] +
		HEX2[bytes[2]] +
		HEX2[bytes[3]] +
		"-" +
		HEX2[bytes[4]] +
		HEX2[bytes[5]] +
		"-" +
		HEX2[bytes[6]] +
		HEX2[bytes[7]] +
		"-" +
		HEX2[bytes[8]] +
		HEX2[bytes[9]] +
		"-" +
		HEX2[bytes[10]] +
		HEX2[bytes[11]] +
		HEX2[bytes[12]] +
		HEX2[bytes[13]] +
		HEX2[bytes[14]] +
		HEX2[bytes[15]]
	);
}

function encodeShortDocId(id: string): Uint8Array {
	let value = 0n;
	for (let i = 0; i < SHORT_DIGITS; i += 1) {
		const digit = i < id.length ? (shortCharToDigit.get(id[i]) ?? 0) : 0;
		value = value * SHORT_BASE + BigInt(digit);
	}
	return bigIntToBytes(value);
}

function decodeShortDocId(value: bigint): string {
	const digits = new Array<number>(SHORT_DIGITS).fill(0);
	let remaining = value;
	for (let i = SHORT_DIGITS - 1; i >= 0; i -= 1) {
		digits[i] = Number(remaining % SHORT_BASE);
		remaining /= SHORT_BASE;
	}
	if (remaining !== 0n || digits[0] === 0) {
		throw invalidDocIdError(
			"Invalid packed short document ID",
			ErrorCodes.INVALID_MESSAGE,
		);
	}

	let result = "";
	let seenEnd = false;
	for (const digit of digits) {
		if (digit === 0) {
			seenEnd = true;
			continue;
		}
		if (seenEnd) {
			throw invalidDocIdError(
				"Invalid non-canonical short document ID",
				ErrorCodes.INVALID_MESSAGE,
			);
		}
		result += SHORT_ID_ALPHABET[digit - 1];
	}
	return result;
}

/** Direct inverse of `decodeUuidV7DocId`, avoiding BigInt and string splits. */
function encodeUuidV7DocId(uuid: string): Uint8Array {
	const b = new Uint8Array(DOC_ID_BYTE_LENGTH);
	for (let i = 0; i < DOC_ID_BYTE_LENGTH; i += 1) {
		const pos = i * 2 + (i < 4 ? 0 : i < 6 ? 1 : i < 8 ? 2 : i < 10 ? 3 : 4);
		b[i] =
			(HEX_NIBBLE[uuid.charCodeAt(pos)] << 4) |
			HEX_NIBBLE[uuid.charCodeAt(pos + 1)];
	}
	return Uint8Array.of(
		0x80 | (b[0] >> 6),
		((b[0] & 0x3f) << 2) | (b[1] >> 6),
		((b[1] & 0x3f) << 2) | (b[2] >> 6),
		((b[2] & 0x3f) << 2) | (b[3] >> 6),
		((b[3] & 0x3f) << 2) | (b[4] >> 6),
		((b[4] & 0x3f) << 2) | (b[5] >> 6),
		((b[5] & 0x3f) << 2) | ((b[6] >> 2) & 3),
		((b[6] & 3) << 6) | (b[7] >> 2),
		((b[7] & 3) << 6) | (b[8] & 0x3f),
		b[9],
		b[10],
		b[11],
		b[12],
		b[13],
		b[14],
		b[15],
	);
}

function lookupCachedUuid(
	packed: Uint8Array,
	entry: { packed: Uint8Array; id: string } | undefined,
): string | undefined {
	if (entry === undefined) return undefined;
	for (let i = 0; i < DOC_ID_BYTE_LENGTH; i += 1) {
		if (packed[i] !== entry.packed[i]) return undefined;
	}
	return entry.id;
}

function decodeUuidV7DocId(packed: Uint8Array): string {
	// Reserved bits 122..126 (packed[0] bits 2..6) must be zero.
	if ((packed[0] & 0x7c) !== 0) {
		throw invalidDocIdError(
			"Invalid packed UUIDv7 document ID",
			ErrorCodes.INVALID_MESSAGE,
		);
	}
	const cacheIndex =
		((packed[14] << 8) | packed[15]) & (DOC_ID_CACHE_LIMIT - 1);
	const primary = uuidDecodeCachePrimary[cacheIndex];
	const primaryHit = lookupCachedUuid(packed, primary);
	if (primaryHit !== undefined) return primaryHit;

	const secondary = uuidDecodeCacheSecondary[cacheIndex];
	const secondaryHit = lookupCachedUuid(packed, secondary);
	if (secondaryHit !== undefined) return secondaryHit;

	// Inverse of packUuidV7Bytes: the 122-bit payload is packed as
	// [B0..B5 (48b)] [B6&0x0f (4b)] [B7 (8b)] [B8&0x3f (6b)] [B9..B15 (56b)].
	const bytes = new Uint8Array(DOC_ID_BYTE_LENGTH);
	bytes[0] = ((packed[0] & 0x03) << 6) | (packed[1] >> 2);
	bytes[1] = ((packed[1] & 0x03) << 6) | (packed[2] >> 2);
	bytes[2] = ((packed[2] & 0x03) << 6) | (packed[3] >> 2);
	bytes[3] = ((packed[3] & 0x03) << 6) | (packed[4] >> 2);
	bytes[4] = ((packed[4] & 0x03) << 6) | (packed[5] >> 2);
	bytes[5] = ((packed[5] & 0x03) << 6) | (packed[6] >> 2);
	bytes[6] = 0x70 | (((packed[6] & 0x03) << 2) | (packed[7] >> 6));
	bytes[7] = ((packed[7] & 0x3f) << 2) | (packed[8] >> 6);
	bytes[8] = 0x80 | (packed[8] & 0x3f);
	bytes[9] = packed[9];
	bytes[10] = packed[10];
	bytes[11] = packed[11];
	bytes[12] = packed[12];
	bytes[13] = packed[13];
	bytes[14] = packed[14];
	bytes[15] = packed[15];

	const id = formatUuidBytes(bytes);
	// Two-way set-associative cache; move previous primary to secondary on miss.
	uuidDecodeCacheSecondary[cacheIndex] = primary;
	uuidDecodeCachePrimary[cacheIndex] = { packed: packed.slice(), id };
	return id;
}

export function isCanonicalUUIDv7(id: string): boolean {
	if (id.length !== 36) return false;
	for (let i = 0; i < 36; i += 1) {
		const code = id.charCodeAt(i);
		if (i === 8 || i === 13 || i === 18 || i === 23) {
			if (code !== 45) return false;
		} else if (code >= HEX_NIBBLE.length || HEX_NIBBLE[code] < 0) {
			return false;
		}
	}
	const variant = id.charCodeAt(19);
	return (
		id.charCodeAt(14) === 55 &&
		(variant === 0x38 ||
			variant === 0x39 ||
			variant === 0x61 ||
			variant === 0x62)
	);
}

export function isValidShortDocId(id: string): boolean {
	if (id.length === 0 || id.length > SHORT_ID_MAX_LENGTH) return false;
	for (const char of id) {
		if (!shortCharToDigit.has(char)) return false;
	}
	return true;
}

export function packDocId(
	id: string,
	errorCode: string = ErrorCodes.INVALID_MESSAGE,
): Uint8Array {
	if (isCanonicalUUIDv7(id)) {
		return encodeUuidV7DocId(id);
	}
	if (isValidShortDocId(id)) {
		return encodeShortDocId(id);
	}
	throw invalidDocIdError(
		`Invalid document ID "${id}". Expected canonical UUIDv7 or [a-z0-9_-]{1,24}.`,
		errorCode,
	);
}

export function unpackDocId(bytes: Uint8Array): string {
	if (bytes.byteLength !== DOC_ID_BYTE_LENGTH) {
		throw invalidDocIdError(
			`Invalid document ID byte length ${bytes.byteLength}; expected 16.`,
			ErrorCodes.INVALID_MESSAGE,
		);
	}

	if ((bytes[0] & 0x80) !== 0) {
		return decodeUuidV7DocId(bytes);
	}

	const cacheIndex =
		(((bytes[0] << 8) | bytes[1]) ^
			((bytes[6] << 8) | bytes[7]) ^
			((bytes[12] << 8) | bytes[13])) &
		(DOC_ID_CACHE_LIMIT - 1);
	const hot = shortDocIdHotCache[cacheIndex];
	if (hot !== undefined) {
		let matches = true;
		for (let i = 0; i < DOC_ID_BYTE_LENGTH; i += 1) {
			if (bytes[i] !== hot.packed[i]) {
				matches = false;
				break;
			}
		}
		if (matches) return hot.id;
	}

	const value = bytesToBigInt(bytes);
	const id = decodeShortDocId(value);
	shortDocIdHotCache[cacheIndex] = { packed: bytes.slice(), id };
	return id;
}

/**
 * Compare document IDs in packed order without allocating packed bytes.
 * Invalid strings sort lexically after both canonical ID families so callers
 * such as materialized-view comparators remain total and non-throwing.
 */
export function compareDocIds(a: string, b: string): number {
	const aFamily = docIdSortFamily(a);
	const bFamily = docIdSortFamily(b);
	if (aFamily !== bFamily) return aFamily - bFamily;
	return a < b ? -1 : a > b ? 1 : 0;
}

function docIdSortFamily(id: string): 0 | 1 | 2 {
	const cached = docIdSortFamilyCache.get(id);
	if (cached !== undefined) return cached;

	const family = isCanonicalUUIDv7(id) ? 1 : isValidShortDocId(id) ? 0 : 2;
	if (docIdSortFamilyCache.size >= DOC_ID_CACHE_LIMIT) {
		const first = docIdSortFamilyCache.keys().next().value;
		if (first !== undefined) docIdSortFamilyCache.delete(first);
	}
	docIdSortFamilyCache.set(id, family);
	return family;
}
