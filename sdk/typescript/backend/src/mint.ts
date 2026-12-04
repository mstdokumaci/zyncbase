// Server-only helpers. Never import this module from browser code: the JWT
// signing secrets must stay on the backend.
import { createHmac } from "node:crypto";

/** Header `kid` that routes a token to the server's service verifier. */
const SERVICE_KID = "zyncbase-service";
const SERVICE_PREFIX = "service:";
const ANONYMOUS_PREFIX = "anon:";

export interface MintTokenOptions {
	/** `authentication.jwt.secret` on the ZyncBase server. At least 32 bytes. */
	secret: string;
	/** JWT subject. Becomes `$session.externalId` through `subjectClaim`. */
	sub: string;
	/** Additional claims, projected through `authentication.session.claims`. */
	claims?: Record<string, unknown>;
	/** Lifetime in seconds. Defaults to one hour. */
	ttlSeconds?: number;
	/** Optional `iss` claim. Must match `authentication.jwt.issuer` when set. */
	issuer?: string;
	/** Optional `aud` claim. Must match `authentication.jwt.audience` when set. */
	audience?: string;
}

export interface MintServiceTokenOptions {
	/** `authentication.service.secret` on the ZyncBase server. At least 32 bytes. */
	secret: string;
	/** Service identity; must start with `service:`. */
	sub: string;
	/**
	 * `$session` variables by their session names, not the IdP's claim names.
	 * Only names declared in `authentication.session.claims` are projected.
	 * `sub`, `iat`, and `exp` are reserved JWT claims and are rejected.
	 */
	claims?: Record<string, unknown>;
	/** Lifetime in seconds. Defaults to one hour. */
	ttlSeconds?: number;
}

function encode(value: unknown): string {
	return Buffer.from(JSON.stringify(value)).toString("base64url");
}

function sign(
	name: string,
	header: Record<string, string>,
	options: { secret: string; sub: string; ttlSeconds?: number },
	payload: Record<string, unknown>,
): string {
	const { secret, sub, ttlSeconds = 3600 } = options;
	// RFC 7518 §3.2: an HS256 key must be at least 32 bytes. The server rejects shorter ones too.
	if (Buffer.byteLength(secret) < 32) {
		throw new Error(`${name}: secret must be at least 32 bytes`);
	}
	if (sub.length === 0) throw new Error(`${name}: sub is required`);
	if (!Number.isSafeInteger(ttlSeconds) || ttlSeconds <= 0) {
		throw new Error(`${name}: ttlSeconds must be a positive integer`);
	}

	const issued = Math.floor(Date.now() / 1000);
	const unsigned = `${encode(header)}.${encode({
		...payload,
		sub,
		iat: issued,
		exp: issued + ttlSeconds,
	})}`;
	const signature = createHmac("sha256", secret)
		.update(unsigned)
		.digest("base64url");
	return `${unsigned}.${signature}`;
}

/**
 * Signs a user token with your own HS256 secret, for apps that are their own
 * identity provider. Mint it only after your login has verified the user; for
 * backend processes use `mintServiceToken` instead.
 */
export function mintToken(options: MintTokenOptions): string {
	const { sub, claims = {}, issuer, audience } = options;
	if (sub.startsWith(SERVICE_PREFIX) || sub.startsWith(ANONYMOUS_PREFIX)) {
		throw new Error(
			`mintToken: sub "${sub}" is in a reserved namespace; use mintServiceToken for backend processes`,
		);
	}
	const payload: Record<string, unknown> = { ...claims };
	if (issuer !== undefined) payload.iss = issuer;
	if (audience !== undefined) payload.aud = audience;
	return sign("mintToken", { alg: "HS256", typ: "JWT" }, options, payload);
}

/**
 * Signs a token for one of your backend processes (action workers, compactors,
 * simulations). Its sessions get `$session.isService`, which no user token can
 * claim, so authorization rules can trust it.
 */
export function mintServiceToken(options: MintServiceTokenOptions): string {
	const { sub, claims = {} } = options;
	if (!sub.startsWith(SERVICE_PREFIX) || sub.length === SERVICE_PREFIX.length) {
		throw new Error(
			`mintServiceToken: sub must start with "${SERVICE_PREFIX}" and name the service`,
		);
	}
	for (const claim of ["sub", "iat", "exp"]) {
		if (Object.hasOwn(claims, claim)) {
			throw new Error(
				`mintServiceToken: claim "${claim}" is reserved; use the sub option or ttlSeconds instead`,
			);
		}
	}
	return sign(
		"mintServiceToken",
		{ alg: "HS256", typ: "JWT", kid: SERVICE_KID },
		options,
		{ ...claims },
	);
}

/**
 * Client auth for a backend process: a fresh service token for every
 * connection and refresh, so reconnects and expiry need no extra code.
 */
export function serviceAuth(options: MintServiceTokenOptions): {
	tokenProvider: () => Promise<string>;
} {
	mintServiceToken(options); // fail at configuration time, not on first connect
	return { tokenProvider: async () => mintServiceToken(options) };
}
