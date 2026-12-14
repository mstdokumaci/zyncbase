/**
 * Canonical string for a JSON-like value: object keys sorted, `undefined`
 * entries skipped (as JSON would), and `Uint8Array` encoded by content so
 * equal bytes compare equal. Stateless, so separate bundles can each inline it.
 */
export function stableStringify(value: unknown): string {
	if (value === null) return "null";
	if (value === undefined) return "undefined";
	if (typeof value !== "object") return String(JSON.stringify(value));
	if (value instanceof Uint8Array) {
		let hex = "u8:";
		for (const byte of value) hex += byte.toString(16).padStart(2, "0");
		return hex;
	}
	if (Array.isArray(value)) {
		return `[${value.map(stableStringify).join(",")}]`;
	}
	const entries = Object.entries(value as Record<string, unknown>)
		.filter(([, entry]) => entry !== undefined)
		.sort(([a], [b]) => (a < b ? -1 : a > b ? 1 : 0));
	return `{${entries
		.map(([key, entry]) => `${JSON.stringify(key)}:${stableStringify(entry)}`)
		.join(",")}}`;
}
