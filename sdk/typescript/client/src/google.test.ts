import { afterEach, beforeEach, describe, expect, test } from "bun:test";
import { ErrorCodes, ZyncBaseError } from "./errors.js";
import { createGoogleAuth, type GoogleSession } from "./google.js";

const originalFetch = globalThis.fetch;
const originalLocalStorage = globalThis.localStorage;
const originalLocation = (globalThis as { location?: unknown }).location;

function makeMemoryStorage() {
	const data = new Map<string, string>();
	return {
		getItem: (key: string) => data.get(key) ?? null,
		setItem: (key: string, value: string) => {
			data.set(key, value);
		},
		removeItem: (key: string) => {
			data.delete(key);
		},
		clear: () => data.clear(),
	};
}

function futureSession(overrides: Partial<GoogleSession> = {}): GoogleSession {
	return {
		token: "zyc_google_jwt_1",
		expiresAt: Math.floor(Date.now() / 1000) + 3600,
		user: {
			externalId: "google:12345",
			email: "alice@example.com",
			name: "Alice",
			hd: "example.com",
		},
		...overrides,
	};
}

beforeEach(() => {
	Object.defineProperty(globalThis, "localStorage", {
		value: makeMemoryStorage(),
		configurable: true,
		writable: true,
	});
});

afterEach(() => {
	globalThis.fetch = originalFetch;
	Object.defineProperty(globalThis, "localStorage", {
		value: originalLocalStorage,
		configurable: true,
		writable: true,
	});
	Object.defineProperty(globalThis, "location", {
		value: originalLocation,
		configurable: true,
		writable: true,
	});
});

describe("createGoogleAuth", () => {
	test("signInWithIdToken exchanges token, persists session, and notifies listeners", async () => {
		const session = futureSession();
		let seenUrl = "";
		let seenBody = "";
		globalThis.fetch = (async (
			input: RequestInfo | URL,
			init?: RequestInit,
		) => {
			seenUrl = String(input);
			seenBody = String(init?.body ?? "");
			return new Response(JSON.stringify(session), {
				status: 200,
				headers: { "Content-Type": "application/json" },
			});
		}) as typeof fetch;

		const seenEvents: Array<GoogleSession | null> = [];
		let signedInSession: GoogleSession | null = null;
		const google = createGoogleAuth({
			url: "wss://db.example.com/ws",
			clientId: "client-id.apps.googleusercontent.com",
			onSignIn: (s) => {
				signedInSession = s;
			},
		});
		const unsub = google.onChange((s) => seenEvents.push(s));

		expect(google.session).toBeNull();
		expect(google.user).toBeNull();

		const result = await google.signInWithIdToken("google-id-token");
		expect(seenUrl).toBe("https://db.example.com/auth/google");
		expect(JSON.parse(seenBody)).toEqual({ idToken: "google-id-token" });
		expect(result).toEqual(session);
		expect(signedInSession).toEqual(session);
		expect(google.session).toEqual(session);
		expect(google.user?.email).toBe("alice@example.com");
		expect(seenEvents).toEqual([session]);

		// tokenProvider returns the active token
		const auth = google.auth;
		expect("tokenProvider" in auth).toBe(true);
		if ("tokenProvider" in auth) {
			expect(await auth.tokenProvider()).toBe(session.token);
		}

		// Reloading from storage restores the session
		const restored = createGoogleAuth({
			url: "wss://db.example.com/ws",
			clientId: "client-id.apps.googleusercontent.com",
		});
		expect(restored.session).toEqual(session);

		unsub();
		google.signOut();
		expect(google.session).toBeNull();
		expect(google.user).toBeNull();
		expect(seenEvents).toHaveLength(1);
		expect(localStorage.getItem("zyncbase_google_session")).toBeNull();
	});

	test("resolves relative browser URLs against window.location", async () => {
		Object.defineProperty(globalThis, "location", {
			value: { href: "https://app.example.com/dashboard" },
			configurable: true,
			writable: true,
		});
		let seenUrl = "";
		globalThis.fetch = (async (input: RequestInfo | URL) => {
			seenUrl = String(input);
			return new Response(JSON.stringify(futureSession()), { status: 200 });
		}) as typeof fetch;

		const google = createGoogleAuth({
			url: "/ws",
			clientId: "client-id",
		});
		await google.signInWithIdToken("tok");
		expect(seenUrl).toBe("https://app.example.com/auth/google");
	});

	test("enforces 30-second expiry buffer and clears expired session", async () => {
		const nearlyExpired = futureSession({
			expiresAt: Math.floor(Date.now() / 1000) + 20,
		});
		localStorage.setItem(
			"zyncbase_google_session",
			JSON.stringify(nearlyExpired),
		);

		const google = createGoogleAuth({
			url: "ws://localhost:3000/ws",
			clientId: "client-id",
		});
		expect(google.session).toBeNull();
		if ("tokenProvider" in google.auth) {
			expect(await google.auth.tokenProvider()).toBeNull();
		}
		expect(localStorage.getItem("zyncbase_google_session")).toBeNull();
	});

	test("maps non-2xx server responses to ZyncBaseError", async () => {
		globalThis.fetch = (async () =>
			new Response(
				JSON.stringify({
					code: "AUTH_FAILED",
					message: "Google identity verification failed",
				}),
				{ status: 401, headers: { "Content-Type": "application/json" } },
			)) as typeof fetch;

		const google = createGoogleAuth({
			url: "ws://localhost:3000/ws",
			clientId: "client-id",
		});
		try {
			await google.signInWithIdToken("bad-token");
			expect.unreachable("expected error");
		} catch (err) {
			expect(err).toBeInstanceOf(ZyncBaseError);
			expect((err as ZyncBaseError).code).toBe(ErrorCodes.AUTH_FAILED);
		}
	});

	test("falls back to in-memory session when localStorage throws", async () => {
		Object.defineProperty(globalThis, "localStorage", {
			value: {
				getItem: () => {
					throw new Error("SecurityError");
				},
				setItem: () => {
					throw new Error("QuotaExceededError");
				},
				removeItem: () => {
					throw new Error("SecurityError");
				},
			},
			configurable: true,
			writable: true,
		});
		const session = futureSession();
		globalThis.fetch = (async () =>
			new Response(JSON.stringify(session), { status: 200 })) as typeof fetch;

		const google = createGoogleAuth({
			url: "ws://localhost:3000/ws",
			clientId: "client-id",
		});
		await google.signInWithIdToken("tok");
		expect(google.session).toEqual(session);
		google.signOut();
		expect(google.session).toBeNull();
	});

	test("falls back to in-memory session when localStorage getter throws", async () => {
		Object.defineProperty(globalThis, "localStorage", {
			get() {
				throw new Error("SecurityError");
			},
			configurable: true,
		});
		const session = futureSession();
		globalThis.fetch = (async () =>
			new Response(JSON.stringify(session), { status: 200 })) as typeof fetch;

		const google = createGoogleAuth({
			url: "ws://localhost:3000/ws",
			clientId: "client-id",
		});
		expect(google.session).toBeNull();
		await google.signInWithIdToken("tok");
		expect(google.session).toEqual(session);
		google.signOut();
		expect(google.session).toBeNull();
	});

	test("derives retryable fallback error codes from HTTP status when body has no code", async () => {
		const google = createGoogleAuth({
			url: "ws://localhost:3000/ws",
			clientId: "client-id",
		});
		const cases = [
			{
				status: 503,
				body: "Service Unavailable",
				code: ErrorCodes.INTERNAL_ERROR,
				retryable: true,
			},
			{
				status: 429,
				body: "Too Many Requests",
				code: ErrorCodes.RATE_LIMITED,
				retryable: true,
			},
			{
				status: 401,
				body: "Unauthorized",
				code: ErrorCodes.AUTH_FAILED,
				retryable: false,
			},
			{
				status: 503,
				body: JSON.stringify({ code: "AUTH_FAILED", message: "explicit" }),
				code: ErrorCodes.AUTH_FAILED,
				retryable: false,
			},
		];
		for (const c of cases) {
			globalThis.fetch = (async () =>
				new Response(c.body, { status: c.status })) as typeof fetch;
			try {
				await google.signInWithIdToken("tok");
				expect.unreachable(`expected error for status ${c.status}`);
			} catch (err) {
				expect(err).toBeInstanceOf(ZyncBaseError);
				expect((err as ZyncBaseError).code).toBe(c.code);
				expect((err as ZyncBaseError).retryable).toBe(c.retryable);
			}
		}
	});

	test("signOut invalidates an in-flight signInWithIdToken exchange", async () => {
		let resolveFetch!: (response: Response) => void;
		globalThis.fetch = (async () =>
			new Promise<Response>((resolve) => {
				resolveFetch = resolve;
			})) as typeof fetch;

		let signedInCalled = false;
		const google = createGoogleAuth({
			url: "ws://localhost:3000/ws",
			clientId: "client-id",
			onSignIn: () => {
				signedInCalled = true;
			},
		});

		const pending = google.signInWithIdToken("tok");
		google.signOut();
		resolveFetch(
			new Response(JSON.stringify(futureSession()), { status: 200 }),
		);

		try {
			await pending;
			expect.unreachable("expected superseded error");
		} catch (err) {
			expect(err).toBeInstanceOf(ZyncBaseError);
			expect((err as ZyncBaseError).code).toBe(ErrorCodes.REQUEST_SUPERSEDED);
		}
		expect(signedInCalled).toBe(false);
		expect(google.session).toBeNull();
	});

	test("re-binds global GIS callback to whichever instance calls prompt or renderButton", async () => {
		const originalGoogle = (globalThis as { google?: unknown }).google;
		let activeCallback: ((response: { credential?: string }) => void) | null =
			null;
		let initCount = 0;
		const gisApi = {
			initialize(config: {
				client_id: string;
				callback: (response: { credential?: string }) => void;
			}) {
				initCount++;
				activeCallback = config.callback;
			},
			renderButton() {},
			prompt() {},
			disableAutoSelect() {},
		};
		Object.defineProperty(globalThis, "google", {
			value: { accounts: { id: gisApi } },
			configurable: true,
			writable: true,
		});

		try {
			const sessionA = futureSession({ token: "token-a" });
			const sessionB = futureSession({ token: "token-b" });
			const signedInA: GoogleSession[] = [];
			const signedInB: GoogleSession[] = [];
			globalThis.fetch = (async (
				_url: RequestInfo | URL,
				init?: RequestInit,
			) => {
				const { idToken } = JSON.parse(String(init?.body ?? "{}")) as {
					idToken: string;
				};
				return new Response(
					JSON.stringify(idToken === "tok-a" ? sessionA : sessionB),
					{ status: 200 },
				);
			}) as typeof fetch;

			const authA = createGoogleAuth({
				url: "ws://localhost:3000/ws",
				clientId: "client-a",
				storageKey: "google-a",
				onSignIn: (s) => signedInA.push(s),
			});
			const authB = createGoogleAuth({
				url: "ws://localhost:3000/ws",
				clientId: "client-b",
				storageKey: "google-b",
				onSignIn: (s) => signedInB.push(s),
			});

			await authA.prompt();
			expect(initCount).toBe(1);
			await authB.prompt();
			expect(initCount).toBe(2);
			// Re-calling prompt() on authA must re-claim the page-global callback.
			await authA.prompt();
			expect(initCount).toBe(3);

			const cb = activeCallback as
				| ((response: { credential?: string }) => void)
				| null;
			if (!cb) expect.unreachable("expected active callback");
			cb({ credential: "tok-a" });
			await Bun.sleep(10);

			expect(signedInA).toEqual([sessionA]);
			expect(signedInB).toEqual([]);
			expect(authA.session).toEqual(sessionA);
			expect(authB.session).toBeNull();
		} finally {
			Object.defineProperty(globalThis, "google", {
				value: originalGoogle,
				configurable: true,
				writable: true,
			});
		}
	});
});
