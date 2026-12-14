import { createAppClient, limits } from "./schema-types";
import {
	type AppClient,
	cleanText,
	type Identity,
	STORE_NAMESPACE,
} from "./shared";

/**
 * Identity is claimed, not verified: the server mints a token for whatever
 * email you type. The identity (email, name) — not the token — lives in
 * localStorage, so reopening the browser restores the session; every load
 * and reconnect re-mints a token via /session. Caret color is not part of
 * the identity: it is assigned ephemerally from presence (assignColors).
 * Storage is best-effort: a browser that blocks localStorage still gets a
 * working session for this load, it just is not remembered. Swap this for
 * passwordless login and nothing else in the app changes.
 */
const IDENTITY_KEY = "verso:identity";

export interface VersoSession {
	client: AppClient;
	identity: Identity;
}

export function storedIdentity(): Identity | null {
	try {
		const raw = localStorage.getItem(IDENTITY_KEY);
		if (!raw) return null;
		const value = JSON.parse(raw) as Partial<Identity>;
		if (typeof value.email === "string" && typeof value.name === "string") {
			return { email: value.email, name: value.name };
		}
	} catch {}
	return null;
}

async function requestSession(
	email: string,
): Promise<{ token: string; database_url?: string }> {
	const response = await fetch("/session", {
		method: "POST",
		headers: { "content-type": "application/json" },
		body: JSON.stringify({ email }),
	});
	const body = (await response.json().catch(() => ({}))) as {
		token?: string;
		database_url?: string;
		error?: string;
	};
	if (!response.ok || !body.token) {
		throw new Error(body.error ?? "Could not start a session");
	}
	return { token: body.token, database_url: body.database_url };
}

export async function joinWorkspace(input: Identity): Promise<VersoSession> {
	const email = input.email.trim().toLowerCase();
	const initial = await requestSession(email);
	const identity: Identity = {
		email,
		name:
			cleanText(input.name, limits.store.users.name.maxLength) ||
			email.split("@")[0] ||
			"Someone",
	};
	const client = createAppClient({
		url: initial.database_url ?? "/ws",
		// Reconnects and token expiry ask the app for a fresh token.
		auth: {
			token: initial.token,
			tokenProvider: async () => (await requestSession(email)).token,
		},
		storeNamespace: STORE_NAMESPACE,
	});
	await client.connect();
	// The identity resolver already created the users row; fill in what the UI shows.
	const me = client.presence.localUserId;
	if (me) {
		await client.store
			.batch([{ op: "set", path: ["users", me, "name"], value: identity.name }])
			.catch((error: unknown) => console.warn("Profile write failed", error));
	}
	try {
		localStorage.setItem(IDENTITY_KEY, JSON.stringify(identity));
	} catch (error) {
		console.warn("Could not store identity", error);
	}
	return { client, identity };
}

export function leaveWorkspace(session: VersoSession): void {
	try {
		localStorage.removeItem(IDENTITY_KEY);
	} catch (error) {
		console.warn("Could not clear stored identity", error);
	}
	session.client.disconnect();
}
