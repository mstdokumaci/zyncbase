import { getOrCreateAnonymousSubject } from "./anonymous.js";
import {
	AuthRequiredError,
	ErrorCodes,
	toConnectionError,
	ZyncBaseError,
} from "./errors.js";
import type { AuthConfig, TicketResponse } from "./types.js";

const httpBaseCache = new Map<string, string>();

/**
 * Absolute ws(s) URL for `url`. A browser may pass a relative URL, resolved
 * against the page; `/auth/ticket` and `/auth/google` then live on the page's
 * origin too.
 */
export function resolveServerUrl(url: string): string {
	let resolved: URL;
	try {
		resolved = new URL(url);
	} catch {
		const page = (globalThis as { location?: { href?: string } }).location
			?.href;
		if (!page) {
			throw new TypeError(
				`ClientOptions.url must be an absolute ws:// or wss:// URL outside a browser (got "${url}")`,
			);
		}
		resolved = new URL(url, page);
	}
	if (resolved.protocol === "http:") resolved.protocol = "ws:";
	else if (resolved.protocol === "https:") resolved.protocol = "wss:";
	if (resolved.protocol !== "ws:" && resolved.protocol !== "wss:") {
		throw new TypeError(
			`ClientOptions.url must use ws:, wss:, http: or https: (got "${url}")`,
		);
	}
	return resolved.toString();
}

export function deriveHttpBase(wsUrl: string): string {
	const cached = httpBaseCache.get(wsUrl);
	if (cached) return cached;

	const url = new URL(wsUrl);
	url.protocol = url.protocol === "wss:" ? "https:" : "http:";
	url.pathname = "";
	url.search = "";
	url.hash = "";
	const result = url.toString().replace(/\/$/, "");
	httpBaseCache.set(wsUrl, result);
	return result;
}

/** A tokenProvider resolved no token: the user is signed out, so never retry. */
export function noSessionError(): AuthRequiredError {
	return new AuthRequiredError("tokenProvider returned no token");
}

async function resolveToken(auth: AuthConfig): Promise<string> {
	if ("tokenProvider" in auth) {
		const token = await auth.tokenProvider();
		if (!token) throw noSessionError();
		return token;
	}
	if ("token" in auth) {
		return auth.token;
	}
	throw new AuthRequiredError(
		"Invalid auth configuration: missing token or tokenProvider",
	);
}

function buildFetchRequest(
	endpoint: string,
	auth: AuthConfig,
): Promise<Response> {
	if ("anonymous" in auth && auth.anonymous) {
		const anonymousSubject = getOrCreateAnonymousSubject();
		const body = JSON.stringify({ anonymousSubject });
		return fetch(endpoint, {
			method: "POST",
			headers: { "Content-Type": "application/json" },
			body,
		});
	}
	return resolveToken(auth).then((token) =>
		fetch(endpoint, {
			method: "POST",
			headers: { Authorization: `Bearer ${token}` },
		}),
	);
}

async function parseTicketResponse(
	response: Response,
): Promise<TicketResponse> {
	if (!response.ok) {
		return parseErrorResponse(response);
	}
	let body: TicketResponse;
	try {
		body = (await response.json()) as TicketResponse;
	} catch {
		throw new AuthRequiredError("Failed to parse ticket response as JSON");
	}
	if (!body || typeof body !== "object" || !body.ticket) {
		throw new AuthRequiredError("Ticket response missing ticket field");
	}
	return body;
}

async function parseErrorResponse(response: Response): Promise<never> {
	let code: string = ErrorCodes.AUTH_FAILED;
	let message = "Ticket exchange failed";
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

export async function acquireTicket(
	wsUrl: string,
	auth: AuthConfig,
): Promise<TicketResponse> {
	const endpoint = `${deriveHttpBase(wsUrl)}/auth/ticket`;

	let response: Response;
	try {
		response = await buildFetchRequest(endpoint, auth);
	} catch (err) {
		throw toConnectionError(err, "Ticket request failed");
	}

	return parseTicketResponse(response);
}
