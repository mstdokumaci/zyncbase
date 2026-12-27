// Isolated runtime-sensitive UTF-8 string decoder for inbound wire values.
// Short ASCII spans avoid TextDecoder's flat per-call cost in Bun/Node/browsers;
// everything else uses TextDecoder for exact WHATWG UTF-8 semantics.

const TEXT_DECODER = new TextDecoder();
const ASCII_THRESHOLD = 64;

export function decodeUtf8(
	bytes: Uint8Array,
	start: number,
	length: number,
): string {
	if (length <= ASCII_THRESHOLD) {
		let result = "";
		const end = start + length;
		for (let i = start; i < end; i++) {
			const byte = bytes[i];
			if (byte > 0x7f) {
				return TEXT_DECODER.decode(bytes.subarray(start, end));
			}
			result += String.fromCharCode(byte);
		}
		return result;
	}
	return TEXT_DECODER.decode(bytes.subarray(start, start + length));
}
