// Single-pass MessagePack reader for inbound wire frames.
// `readGenericValue` mirrors @msgpack/msgpack's default decode for every
// marker used on the wire; `readRawValue` keeps string bytes as views for
// schema-fused decoding.

import { decodeUtf8 } from "./wire_utf8.js";

const MAX_DEPTH = 100;
const MAX_CONTAINER = 100_000;
export const MSG_EXT_ERROR = "unsupported MessagePack ext marker";

export function isStringMarker(marker: number): boolean {
	return (
		(marker >= 0xa0 && marker <= 0xbf) ||
		marker === 0xd9 ||
		marker === 0xda ||
		marker === 0xdb
	);
}

export class MsgReader {
	readonly bytes: Uint8Array;
	readonly view: DataView;
	readonly end: number;
	pos: number;

	constructor(bytes: Uint8Array, start = 0, end = bytes.length) {
		this.bytes = bytes;
		this.view = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
		this.pos = start;
		this.end = end;
	}

	private ensure(length: number): void {
		if (this.pos + length > this.end) {
			throw new Error("truncated MessagePack frame");
		}
	}

	peekU8(): number {
		this.ensure(1);
		return this.bytes[this.pos];
	}

	readU8(): number {
		this.ensure(1);
		return this.bytes[this.pos++];
	}

	readU16(): number {
		this.ensure(2);
		const value = this.view.getUint16(this.pos);
		this.pos += 2;
		return value;
	}

	readU32(): number {
		this.ensure(4);
		const value = this.view.getUint32(this.pos);
		this.pos += 4;
		return value;
	}

	readF32(): number {
		this.ensure(4);
		const value = this.view.getFloat32(this.pos);
		this.pos += 4;
		return value;
	}

	readF64(): number {
		this.ensure(8);
		const value = this.view.getFloat64(this.pos);
		this.pos += 8;
		return value;
	}

	readArrayHeader(): number {
		const marker = this.readU8();
		if (marker >= 0x90 && marker <= 0x9f) return marker & 0x0f;
		if (marker === 0xdc) return this.readU16();
		if (marker === 0xdd) return this.readU32();
		throw new Error("expected MessagePack array");
	}

	readStringSpan(): { start: number; length: number } {
		const marker = this.readU8();
		let length: number;
		if (marker >= 0xa0 && marker <= 0xbf) length = marker & 0x1f;
		else if (marker === 0xd9) length = this.readU8();
		else if (marker === 0xda) length = this.readU16();
		else if (marker === 0xdb) length = this.readU32();
		else throw new Error("expected MessagePack string");
		this.ensure(length);
		const start = this.pos;
		this.pos += length;
		return { start, length };
	}

	readBinView(): Uint8Array {
		const marker = this.readU8();
		let length: number;
		if (marker === 0xc4) length = this.readU8();
		else if (marker === 0xc5) length = this.readU16();
		else if (marker === 0xc6) length = this.readU32();
		else throw new Error("expected MessagePack binary");
		this.ensure(length);
		const start = this.pos;
		this.pos += length;
		return this.bytes.subarray(start, start + length);
	}

	/** Read a value, returning strings as raw UTF-8 views. */
	readRawValue(depth = 0): unknown {
		if (depth > MAX_DEPTH) throw new Error("MessagePack depth exceeded");
		const marker = this.readU8();
		if (marker <= 0x7f) return marker;
		if (marker >= 0xe0) return marker - 0x100;
		if (marker >= 0xa0 && marker <= 0xbf) {
			return this.readStringView(marker & 0x1f);
		}
		if (marker >= 0x90 && marker <= 0x9f) {
			return this.readRawArray(marker & 0x0f, depth);
		}
		switch (marker) {
			case 0xc0:
				return null;
			case 0xc2:
				return false;
			case 0xc3:
				return true;
			case 0xc4:
				return this.readBinWithLength(this.readU8());
			case 0xc5:
				return this.readBinWithLength(this.readU16());
			case 0xc6:
				return this.readBinWithLength(this.readU32());
			case 0xca:
				return this.readF32();
			case 0xcb:
				return this.readF64();
			case 0xcc:
				return this.readU8();
			case 0xcd:
				return this.readU16();
			case 0xce:
				return this.readU32();
			case 0xcf:
				return this.readU64();
			case 0xd0:
				return this.view.getInt8(this.advance(1));
			case 0xd1:
				return this.view.getInt16(this.advance(2));
			case 0xd2:
				return this.view.getInt32(this.advance(4));
			case 0xd3:
				return this.readI64();
			case 0xd9:
				return this.readStringView(this.readU8());
			case 0xda:
				return this.readStringView(this.readU16());
			case 0xdb:
				return this.readStringView(this.readU32());
			case 0xdc:
				return this.readRawArray(this.readU16(), depth);
			case 0xdd:
				return this.readRawArray(this.readU32(), depth);
			default:
				throw new Error("unsupported MessagePack value in store delta");
		}
	}

	/** Read any MessagePack value into the same JS shapes as @msgpack.decode. */
	readGenericValue(depth = 0): unknown {
		if (depth > MAX_DEPTH) throw new Error("MessagePack depth exceeded");
		const marker = this.readU8();
		if (marker <= 0x7f) return marker;
		if (marker >= 0xe0) return marker - 0x100;
		if (marker >= 0xa0 && marker <= 0xbf) {
			return this.readString(marker & 0x1f);
		}
		if (marker >= 0x90 && marker <= 0x9f) {
			return this.readGenericArray(marker & 0x0f, depth);
		}
		if (marker >= 0x80 && marker <= 0x8f) {
			return this.readGenericMap(marker & 0x0f, depth);
		}
		switch (marker) {
			case 0xc0:
				return null;
			case 0xc2:
				return false;
			case 0xc3:
				return true;
			case 0xc4:
				return this.readBinWithLength(this.readU8());
			case 0xc5:
				return this.readBinWithLength(this.readU16());
			case 0xc6:
				return this.readBinWithLength(this.readU32());
			case 0xca:
				return this.readF32();
			case 0xcb:
				return this.readF64();
			case 0xcc:
				return this.readU8();
			case 0xcd:
				return this.readU16();
			case 0xce:
				return this.readU32();
			case 0xcf:
				return this.readU64();
			case 0xd0:
				return this.view.getInt8(this.advance(1));
			case 0xd1:
				return this.view.getInt16(this.advance(2));
			case 0xd2:
				return this.view.getInt32(this.advance(4));
			case 0xd3:
				return this.readI64();
			case 0xd9:
				return this.readString(this.readU8());
			case 0xda:
				return this.readString(this.readU16());
			case 0xdb:
				return this.readString(this.readU32());
			case 0xdc:
				return this.readGenericArray(this.readU16(), depth);
			case 0xdd:
				return this.readGenericArray(this.readU32(), depth);
			case 0xde:
				return this.readGenericMap(this.readU16(), depth);
			case 0xdf:
				return this.readGenericMap(this.readU32(), depth);
			default:
				throw new Error(MSG_EXT_ERROR);
		}
	}

	private readString(length: number): string {
		this.ensure(length);
		const start = this.pos;
		this.pos += length;
		return decodeUtf8(this.bytes, start, length);
	}

	private readGenericArray(length: number, depth: number): unknown[] {
		if (length > MAX_CONTAINER) throw new Error("MessagePack array too large");
		const result = new Array<unknown>(length);
		for (let i = 0; i < length; i++) {
			result[i] = this.readGenericValue(depth + 1);
		}
		return result;
	}

	private readGenericMap(
		length: number,
		depth: number,
	): Record<string, unknown> {
		if (length > MAX_CONTAINER) throw new Error("MessagePack map too large");
		const result: Record<string, unknown> = {};
		for (let i = 0; i < length; i++) {
			const key = this.readGenericValue(depth + 1);
			const value = this.readGenericValue(depth + 1);
			result[typeof key === "string" ? key : String(key)] = value;
		}
		return result;
	}

	private advance(length: number): number {
		this.ensure(length);
		const start = this.pos;
		this.pos += length;
		return start;
	}

	private readStringView(length: number): Uint8Array {
		this.ensure(length);
		const start = this.pos;
		this.pos += length;
		return this.bytes.subarray(start, start + length);
	}

	private readBinWithLength(length: number): Uint8Array {
		this.ensure(length);
		const start = this.pos;
		this.pos += length;
		return this.bytes.subarray(start, start + length);
	}

	private readRawArray(length: number, depth: number): unknown[] {
		if (length > MAX_CONTAINER) throw new Error("MessagePack array too large");
		const result = new Array<unknown>(length);
		for (let i = 0; i < length; i++) {
			result[i] = this.readRawValue(depth + 1);
		}
		return result;
	}

	private readU64(): number {
		this.ensure(8);
		const high = this.view.getUint32(this.pos);
		const low = this.view.getUint32(this.pos + 4);
		this.pos += 8;
		return high * 4294967296 + low;
	}

	private readI64(): number {
		this.ensure(8);
		const high = this.view.getInt32(this.pos);
		const low = this.view.getUint32(this.pos + 4);
		this.pos += 8;
		return high * 4294967296 + low;
	}

	/** Skip one value without decoding it. Understands the full grammar. */
	skipValue(depth = 0): void {
		if (depth > MAX_DEPTH) throw new Error("MessagePack depth exceeded");
		const marker = this.readU8();
		if (marker <= 0x7f || marker >= 0xe0) return;
		if (marker >= 0xa0 && marker <= 0xbf) {
			this.advance(marker & 0x1f);
			return;
		}
		if (marker >= 0x90 && marker <= 0x9f) {
			this.skipValues(marker & 0x0f, depth);
			return;
		}
		if (marker >= 0x80 && marker <= 0x8f) {
			this.skipValues((marker & 0x0f) * 2, depth);
			return;
		}
		switch (marker) {
			case 0xc0:
			case 0xc2:
			case 0xc3:
				return;
			case 0xc4:
				this.advance(this.readU8());
				return;
			case 0xc5:
				this.advance(this.readU16());
				return;
			case 0xc6:
				this.advance(this.readU32());
				return;
			case 0xc7:
				this.advance(this.readU8() + 1);
				return;
			case 0xc8:
				this.advance(this.readU16() + 1);
				return;
			case 0xc9:
				this.advance(this.readU32() + 1);
				return;
			case 0xca:
				this.advance(4);
				return;
			case 0xcb:
				this.advance(8);
				return;
			case 0xcc:
			case 0xd0:
				this.advance(1);
				return;
			case 0xcd:
			case 0xd1:
				this.advance(2);
				return;
			case 0xce:
			case 0xd2:
				this.advance(4);
				return;
			case 0xcf:
			case 0xd3:
				this.advance(8);
				return;
			case 0xd4:
				this.advance(2);
				return;
			case 0xd5:
				this.advance(3);
				return;
			case 0xd6:
				this.advance(5);
				return;
			case 0xd7:
				this.advance(9);
				return;
			case 0xd8:
				this.advance(17);
				return;
			case 0xd9:
				this.advance(this.readU8());
				return;
			case 0xda:
				this.advance(this.readU16());
				return;
			case 0xdb:
				this.advance(this.readU32());
				return;
			case 0xdc:
				this.skipValues(this.readU16(), depth);
				return;
			case 0xdd:
				this.skipValues(this.readU32(), depth);
				return;
			case 0xde:
				this.skipValues(this.readU16() * 2, depth);
				return;
			case 0xdf:
				this.skipValues(this.readU32() * 2, depth);
				return;
			default:
				throw new Error("invalid MessagePack marker");
		}
	}

	private skipValues(count: number, depth: number): void {
		if (count > MAX_CONTAINER)
			throw new Error("MessagePack container too large");
		for (let i = 0; i < count; i++) {
			this.skipValue(depth + 1);
		}
	}
}
