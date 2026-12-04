import { ChunkAssembler } from "@zyncbase/client/yjs";
import type { ChangeRow } from "./shared";

export interface ChangeEntry {
	at: number;
	bytes: Uint8Array;
	/** The connection that wrote this update, so the person who typed it. */
	ownerId?: string;
}

/**
 * Rebuilds the page's change log from its chunked rows, with the same
 * completeness rules the provider uses when it replays them.
 */
export function assembleChanges(rows: readonly ChangeRow[]): ChangeEntry[] {
	const assembler = new ChunkAssembler();
	// The assembler returns bytes only; an update's first row carries its
	// time and writer.
	const firstRows = new Map<string, ChangeRow>();
	const entries: ChangeEntry[] = [];
	for (const row of rows) {
		if (!firstRows.has(row.update_id)) firstRows.set(row.update_id, row);
		const assembled = assembler.add({ ...row, payloadId: row.update_id });
		if (!assembled) continue;
		const first = firstRows.get(row.update_id) ?? row;
		firstRows.delete(row.update_id);
		entries.push({
			at: first.created_at ?? 0,
			bytes: assembled.bytes,
			ownerId: first.owner_id,
		});
	}
	return entries;
}
