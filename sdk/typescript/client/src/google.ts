import { deriveHttpBase, resolveServerUrl } from "./auth.js";
import {
	AuthRequiredError,
	ErrorCodes,
	toConnectionError,
	ZyncBaseError,
} from "./errors.js";
import type { AuthConfig } from "./types.js";

const DEFAULT_STORAGE_KEY = "zyncbase_google_session";
const EXPIRY_BUFFER_SECONDS = 30;
const GIS_SCRIPT_URL = "https://accounts.google.com/gsi/client";

export interface GoogleUser {
	externalId: string;
	email?: string;
	name?: string;
	picture?: string;
	hd?: string;
}

export interface GoogleSession {
	token: string;
	expiresAt: number;
	user: GoogleUser;
}

export interface GoogleButtonOptions {
	type?: "standard" | "icon";
	theme?: "outline" | "filled_blue" | "filled_black";
	size?: "large" | "medium" | "small";
	text?: "signin_with" | "signup_with" | "continue_with" | "signin";
	shape?: "rectangular" | "pill" | "circle" | "square";
	logo_alignment?: "left" | "center";
	width?: number;
	locale?: string;
}

/**
 * Options for `createGoogleAuth`. Note: Google Identity Services
 * (`renderButton` / `prompt`) is a page-global singleton, so only one active
 * `GoogleAuth` instance should drive GIS per page.
 */
export interface GoogleAuthOptions {
	/** ZyncBase server URL (ws/wss/http/https, or relative like `"/ws"` in a browser). */
	url: string;
	/** Public Google OAuth 2.0 Web Client ID (matches `authentication.google.clientId`). */
	clientId: string;
	/** localStorage key used to persist the session. Defaults to `"zyncbase_google_session"`. */
	storageKey?: string;
	/** Called after a successful `signInWithIdToken` (including GIS button/One Tap callbacks). */
	onSignIn?: (session: GoogleSession) => void;
	/** Called when a GIS button/One Tap callback fails to exchange the credential. */
	onError?: (error: unknown) => void;
}

export interface GoogleAuth {
	/** Pass directly to `createClient({ url, auth: google.auth, ... })`. */
	readonly auth: AuthConfig;
	/** Currently active non-expired session, or `null`. */
	readonly session: GoogleSession | null;
	/** Currently signed-in user profile, or `null`. */
	readonly user: GoogleUser | null;
	/** Exchanges a Google OIDC `id_token` for a ZyncBase Google session token. */
	signInWithIdToken(idToken: string): Promise<GoogleSession>;
	/** Clears the stored session and disables GIS auto-select if loaded. */
	signOut(): void;
	/** Subscribes to sign-in / sign-out / expiry transitions. Returns an unsubscribe function. */
	onChange(listener: (session: GoogleSession | null) => void): () => void;
	/** Lazily loads Google Identity Services and renders the Sign in with Google button. */
	renderButton(
		element: HTMLElement,
		options?: GoogleButtonOptions,
	): Promise<void>;
	/** Lazily loads Google Identity Services and triggers One Tap / FedCM prompt. */
	prompt(): Promise<void>;
}

interface GisIdApi {
	initialize(config: {
		client_id: string;
		callback: (response: { credential?: string }) => void;
		auto_select?: boolean;
		cancel_on_tap_outside?: boolean;
	}): void;
	renderButton(parent: HTMLElement, options: GoogleButtonOptions): void;
	prompt(): void;
	disableAutoSelect(): void;
}

function getGisIdApi(): GisIdApi | undefined {
	const g = (globalThis as { google?: { accounts?: { id?: GisIdApi } } })
		.google;
	return g?.accounts?.id;
}

let gisLoadPromise: Promise<GisIdApi> | null = null;
let activeGisOwner: object | null = null;

function loadGis(): Promise<GisIdApi> {
	const existing = getGisIdApi();
	if (existing) return Promise.resolve(existing);
	if (typeof document === "undefined") {
		return Promise.reject(
			new Error("Google Identity Services requires a browser DOM"),
		);
	}
	if (gisLoadPromise) return gisLoadPromise;
	gisLoadPromise = new Promise<GisIdApi>((resolve, reject) => {
		const script = document.createElement("script");
		script.src = GIS_SCRIPT_URL;
		script.async = true;
		script.defer = true;
		script.onload = () => {
			const api = getGisIdApi();
			if (api) {
				resolve(api);
			} else {
				gisLoadPromise = null;
				reject(
					new Error(
						"Google Identity Services script loaded without google.accounts.id",
					),
				);
			}
		};
		script.onerror = () => {
			gisLoadPromise = null;
			reject(new Error("Failed to load Google Identity Services script"));
		};
		document.head.appendChild(script);
	});
	return gisLoadPromise;
}

function isValidSession(value: unknown): value is GoogleSession {
	if (!value || typeof value !== "object") return false;
	const s = value as Record<string, unknown>;
	if (typeof s.token !== "string" || s.token.length === 0) return false;
	if (typeof s.expiresAt !== "number" || !Number.isFinite(s.expiresAt)) {
		return false;
	}
	if (!s.user || typeof s.user !== "object") return false;
	const u = s.user as Record<string, unknown>;
	return typeof u.externalId === "string" && u.externalId.length > 0;
}

function isExpired(session: GoogleSession): boolean {
	const nowSeconds = Math.floor(Date.now() / 1000);
	return session.expiresAt - EXPIRY_BUFFER_SECONDS <= nowSeconds;
}

function readStoredSession(storageKey: string): GoogleSession | null {
	try {
		if (typeof localStorage === "undefined") return null;
		const raw = localStorage.getItem(storageKey);
		if (!raw) return null;
		const parsed: unknown = JSON.parse(raw);
		if (!isValidSession(parsed)) return null;
		if (isExpired(parsed)) {
			try {
				localStorage.removeItem(storageKey);
			} catch {}
			return null;
		}
		return parsed;
	} catch {
		return null;
	}
}

function writeStoredSession(storageKey: string, session: GoogleSession): void {
	try {
		if (typeof localStorage === "undefined") return;
		localStorage.setItem(storageKey, JSON.stringify(session));
	} catch {}
}

function clearStoredSession(storageKey: string): void {
	try {
		if (typeof localStorage === "undefined") return;
		localStorage.removeItem(storageKey);
	} catch {}
}

function fallbackErrorCodeForStatus(status: number): string {
	if (status === 429) return ErrorCodes.RATE_LIMITED;
	if (status >= 500) return ErrorCodes.INTERNAL_ERROR;
	if (status === 403) return ErrorCodes.PERMISSION_DENIED;
	return ErrorCodes.AUTH_FAILED;
}

async function parseErrorResponse(response: Response): Promise<never> {
	let code = fallbackErrorCodeForStatus(response.status);
	let message = "Google sign-in failed";
	try {
		const body = (await response.json()) as {
			code?: string;
			message?: string;
		};
		if (body.code) code = body.code;
		if (body.message) message = body.message;
	} catch {}
	throw ZyncBaseError.fromServerResponse({ code, message });
}

export function createGoogleAuth(options: GoogleAuthOptions): GoogleAuth {
	const storageKey = options.storageKey ?? DEFAULT_STORAGE_KEY;
	const listeners = new Set<(session: GoogleSession | null) => void>();
	const gisOwner = {};
	let current: GoogleSession | null = readStoredSession(storageKey);
	let authGeneration = 0;

	const getHttpBase = () => deriveHttpBase(resolveServerUrl(options.url));

	const notify = (next: GoogleSession | null) => {
		for (const listener of listeners) {
			try {
				listener(next);
			} catch (err) {
				console.error("GoogleAuth onChange listener threw:", err);
			}
		}
	};

	const setSession = (next: GoogleSession | null) => {
		current = next;
		if (next) {
			writeStoredSession(storageKey, next);
		} else {
			clearStoredSession(storageKey);
		}
		notify(next);
	};

	const activeSession = (): GoogleSession | null => {
		if (!current) return null;
		if (isExpired(current)) {
			setSession(null);
			return null;
		}
		return current;
	};

	const signInWithIdToken = async (idToken: string): Promise<GoogleSession> => {
		if (!idToken || typeof idToken !== "string") {
			throw new AuthRequiredError("Google idToken must be a non-empty string");
		}
		const generation = ++authGeneration;
		const endpoint = `${getHttpBase()}/auth/google`;
		let response: Response;
		try {
			response = await fetch(endpoint, {
				method: "POST",
				headers: { "Content-Type": "application/json" },
				body: JSON.stringify({ idToken }),
			});
		} catch (err) {
			throw toConnectionError(err, "Google auth request failed");
		}

		if (!response.ok) {
			return parseErrorResponse(response);
		}

		let body: unknown;
		try {
			body = await response.json();
		} catch {
			throw new AuthRequiredError(
				"Failed to parse Google auth response as JSON",
			);
		}
		if (!isValidSession(body)) {
			throw new AuthRequiredError("Invalid Google auth response payload");
		}
		if (generation !== authGeneration) {
			throw ZyncBaseError.fromServerResponse({
				code: ErrorCodes.REQUEST_SUPERSEDED,
				message: "Google sign-in was superseded",
			});
		}
		setSession(body);
		options.onSignIn?.(body);
		return body;
	};

	const ensureGis = async (): Promise<GisIdApi> => {
		const api = await loadGis();
		if (activeGisOwner !== gisOwner) {
			activeGisOwner = gisOwner;
			api.initialize({
				client_id: options.clientId,
				callback: (response) => {
					if (activeGisOwner !== gisOwner) return;
					const credential = response?.credential;
					if (!credential) {
						options.onError?.(
							new AuthRequiredError("Google sign-in returned no credential"),
						);
						return;
					}
					void signInWithIdToken(credential).catch((err: unknown) => {
						if (
							err instanceof ZyncBaseError &&
							err.code === ErrorCodes.REQUEST_SUPERSEDED
						) {
							return;
						}
						options.onError?.(err);
					});
				},
			});
		}
		return api;
	};

	const auth: AuthConfig = {
		tokenProvider: async () => activeSession()?.token ?? null,
	};

	return {
		auth,
		get session() {
			return activeSession();
		},
		get user() {
			return activeSession()?.user ?? null;
		},
		signInWithIdToken,
		signOut() {
			authGeneration++;
			setSession(null);
			try {
				getGisIdApi()?.disableAutoSelect();
			} catch {}
		},
		onChange(listener) {
			listeners.add(listener);
			return () => {
				listeners.delete(listener);
			};
		},
		async renderButton(element, buttonOptions) {
			const api = await ensureGis();
			api.renderButton(element, buttonOptions ?? {});
		},
		async prompt() {
			const api = await ensureGis();
			api.prompt();
		},
	};
}
