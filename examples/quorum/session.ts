import { type AppClient, createAppClient } from "./schema-types";
import { roomNamespace } from "./shared";

const NAME_KEY = "quorum:name";

function storageGet(key: string): string | null {
	try {
		return localStorage.getItem(key);
	} catch {
		return null;
	}
}

function storageSet(key: string, value: string): void {
	try {
		localStorage.setItem(key, value);
	} catch {}
}

export function savedName(): string {
	return storageGet(NAME_KEY) ?? "";
}

export function saveName(name: string): void {
	storageSet(NAME_KEY, name);
}

export interface RoomSession {
	client: AppClient;
	code: string;
	roomId: string;
	memberId: string;
	userId: string;
	readOnly: boolean;
	name: string;
}

export async function connectRoom(code: string): Promise<AppClient> {
	const client = createAppClient({
		url: import.meta.env.VITE_ZYNCBASE_URL ?? "/ws",
		auth: { anonymous: true },
		storeNamespace: roomNamespace(code),
	});
	try {
		await client.connect({ signal: AbortSignal.timeout(15_000) });
		return client;
	} catch (error) {
		client.disconnect();
		throw error;
	}
}
