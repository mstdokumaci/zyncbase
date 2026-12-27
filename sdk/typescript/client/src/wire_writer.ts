// Growable MessagePack writer matching @msgpack/msgpack's default encode()
// output: canonical integer widths, sorted object keys, float64 for non-ints.

const TEXT_ENCODER = new TextEncoder();
const MAX_DEPTH = 100;

export class MsgWriter {
	private bytes: Uint8Array;
	private view: DataView;
	private pos = 0;

	constructor(initialSize = 2048) {
		const buffer = new ArrayBuffer(initialSize);
		this.bytes = new Uint8Array(buffer);
		this.view = new DataView(buffer);
	}

	private ensure(length: number): void {
		const required = this.pos + length;
		if (required <= this.bytes.length) return;
		const next = Math.max(this.bytes.length * 2, required * 2);
		const buffer = new ArrayBuffer(next);
		const bytes = new Uint8Array(buffer);
		bytes.set(this.bytes.subarray(0, this.pos));
		this.bytes = bytes;
		this.view = new DataView(buffer);
	}

	/** Fresh buffer per writer instance: no scratch is shared across calls. */
	finish(): Uint8Array {
		// Copy small messages to avoid retaining a 2 KiB buffer per request;
		// for large ones, avoid a second big copy at the cost of <=2x slack.
		return this.pos <= 2048
			? this.bytes.slice(0, this.pos)
			: this.bytes.subarray(0, this.pos);
	}

	writeValue(value: unknown, depth = 1): void {
		if (depth > MAX_DEPTH) {
			throw new Error(`Too deep objects in depth ${depth}`);
		}
		if (value == null) {
			this.ensure(1);
			this.bytes[this.pos++] = 0xc0;
			return;
		}
		switch (typeof value) {
			case "boolean":
				this.ensure(1);
				this.bytes[this.pos++] = value ? 0xc3 : 0xc2;
				return;
			case "number":
				this.writeNumber(value);
				return;
			case "string":
				this.writeString(value);
				return;
		}
		if (Array.isArray(value)) {
			this.writeArrayHeader(value.length);
			for (let i = 0; i < value.length; i++) {
				this.writeValue(value[i], depth + 1);
			}
			return;
		}
		if (value instanceof Uint8Array) {
			this.writeBin(value);
			return;
		}
		if (ArrayBuffer.isView(value)) {
			this.writeBin(
				new Uint8Array(value.buffer, value.byteOffset, value.byteLength),
			);
			return;
		}
		if (typeof value === "object") {
			const keys = Object.keys(value);
			this.writeMapHeader(keys.length);
			const record = value as Record<string, unknown>;
			for (let i = 0; i < keys.length; i++) {
				this.writeString(keys[i]);
				this.writeValue(record[keys[i]], depth + 1);
			}
			return;
		}
		throw new Error(
			`Unrecognized object: ${Object.prototype.toString.apply(value)}`,
		);
	}

	private writeNumber(value: number): void {
		if (!Number.isSafeInteger(value)) {
			this.ensure(9);
			this.bytes[this.pos++] = 0xcb;
			this.view.setFloat64(this.pos, value);
			this.pos += 8;
		} else if (value >= 0) {
			this.writePositiveInt(value);
		} else {
			this.writeNegativeInt(value);
		}
	}

	private writePositiveInt(value: number): void {
		if (value < 0x80) {
			this.ensure(1);
			this.bytes[this.pos++] = value;
		} else if (value < 0x100) {
			this.ensure(2);
			this.bytes[this.pos++] = 0xcc;
			this.bytes[this.pos++] = value;
		} else if (value < 0x10000) {
			this.ensure(3);
			this.bytes[this.pos++] = 0xcd;
			this.view.setUint16(this.pos, value);
			this.pos += 2;
		} else if (value < 0x100000000) {
			this.ensure(5);
			this.bytes[this.pos++] = 0xce;
			this.view.setUint32(this.pos, value);
			this.pos += 4;
		} else {
			this.ensure(9);
			this.bytes[this.pos++] = 0xcf;
			this.view.setUint32(this.pos, value / 4294967296);
			this.view.setUint32(this.pos + 4, value);
			this.pos += 8;
		}
	}

	private writeNegativeInt(value: number): void {
		if (value >= -0x20) {
			this.ensure(1);
			this.bytes[this.pos++] = 0xe0 | (value + 0x20);
		} else if (value >= -0x80) {
			this.ensure(2);
			this.bytes[this.pos++] = 0xd0;
			this.view.setInt8(this.pos, value);
			this.pos += 1;
		} else if (value >= -0x8000) {
			this.ensure(3);
			this.bytes[this.pos++] = 0xd1;
			this.view.setInt16(this.pos, value);
			this.pos += 2;
		} else if (value >= -0x80000000) {
			this.ensure(5);
			this.bytes[this.pos++] = 0xd2;
			this.view.setInt32(this.pos, value);
			this.pos += 4;
		} else {
			this.ensure(9);
			this.bytes[this.pos++] = 0xd3;
			this.view.setUint32(this.pos, Math.floor(value / 4294967296));
			this.view.setUint32(this.pos + 4, value);
			this.pos += 8;
		}
	}

	private writeString(str: string): void {
		if (str.length < 32 && this.writeShortAscii(str)) return;
		const maxBytes = str.length * 3;
		this.ensure(5 + maxBytes);
		const start = this.pos + 5;
		const { written } = TEXT_ENCODER.encodeInto(
			str,
			this.bytes.subarray(start, start + maxBytes),
		);
		const header = this.stringHeaderSize(written);
		const payloadPos = this.pos + header;
		this.bytes.copyWithin(payloadPos, start, start + written);
		this.writeStringHeader(written, header);
		this.pos = payloadPos + written;
	}

	/** Encodes short ASCII without TextEncoder or buffer shuffle. */
	private writeShortAscii(str: string): boolean {
		for (let i = 0; i < str.length; i++) {
			if (str.charCodeAt(i) > 0x7f) return false;
		}
		this.ensure(1 + str.length);
		this.bytes[this.pos++] = 0xa0 | str.length;
		for (let i = 0; i < str.length; i++) {
			this.bytes[this.pos++] = str.charCodeAt(i);
		}
		return true;
	}

	private stringHeaderSize(length: number): number {
		if (length < 32) return 1;
		if (length < 0x100) return 2;
		return length < 0x10000 ? 3 : 5;
	}

	private writeStringHeader(length: number, header: number): void {
		if (header === 1) this.bytes[this.pos] = 0xa0 | length;
		else if (header === 2) {
			this.bytes[this.pos] = 0xd9;
			this.bytes[this.pos + 1] = length;
		} else if (header === 3) {
			this.bytes[this.pos] = 0xda;
			this.view.setUint16(this.pos + 1, length);
		} else {
			this.bytes[this.pos] = 0xdb;
			this.view.setUint32(this.pos + 1, length);
		}
	}

	private writeBin(bytes: Uint8Array): void {
		const length = bytes.length;
		if (length < 0x100) {
			this.ensure(2 + length);
			this.bytes[this.pos++] = 0xc4;
			this.bytes[this.pos++] = length;
		} else if (length < 0x10000) {
			this.ensure(3 + length);
			this.bytes[this.pos++] = 0xc5;
			this.view.setUint16(this.pos, length);
			this.pos += 2;
		} else {
			this.ensure(5 + length);
			this.bytes[this.pos++] = 0xc6;
			this.view.setUint32(this.pos, length);
			this.pos += 4;
		}
		this.bytes.set(bytes, this.pos);
		this.pos += length;
	}

	private writeArrayHeader(length: number): void {
		if (length < 16) {
			this.ensure(1);
			this.bytes[this.pos++] = 0x90 | length;
		} else if (length < 0x10000) {
			this.ensure(3);
			this.bytes[this.pos++] = 0xdc;
			this.view.setUint16(this.pos, length);
			this.pos += 2;
		} else {
			this.ensure(5);
			this.bytes[this.pos++] = 0xdd;
			this.view.setUint32(this.pos, length);
			this.pos += 4;
		}
	}

	private writeMapHeader(length: number): void {
		if (length < 16) {
			this.ensure(1);
			this.bytes[this.pos++] = 0x80 | length;
		} else if (length < 0x10000) {
			this.ensure(3);
			this.bytes[this.pos++] = 0xde;
			this.view.setUint16(this.pos, length);
			this.pos += 2;
		} else {
			this.ensure(5);
			this.bytes[this.pos++] = 0xdf;
			this.view.setUint32(this.pos, length);
			this.pos += 4;
		}
	}
}

export function writeMsgpack(value: unknown): Uint8Array {
	const writer = new MsgWriter();
	writer.writeValue(value);
	return writer.finish();
}
