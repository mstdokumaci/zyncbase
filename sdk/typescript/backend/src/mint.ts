// Server-only helpers. Never import this module from browser code: the JWT
// signing secret must stay on the backend.
import { createHmac } from "node:crypto";

export interface MintTokenOptions {
	/** Shared HMAC secret configured on the ZyncBase server. At least 32 bytes. */
	secret: string;
	/** JWT subject. Mapped to `$session.userId` through `subjectClaim`. */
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

function encode(value: unknown): string {
	return Buffer.from(JSON.stringify(value)).toString("base64url");
}

/**
 * Mints an HS256 JWT for the ZyncBase ticket exchange. Use it for service
 * workers and for app session endpoints; keep the secret server-side.
 */
export function mintToken(options: MintTokenOptions): string {
	const {
		secret,
		sub,
		claims = {},
		ttlSeconds = 3600,
		issuer,
		audience,
	} = options;
	// RFC 7518 §3.2: an HS256 key must be at least 32 bytes. The server rejects shorter ones too.
	if (Buffer.byteLength(secret) < 32) {
		throw new Error("mintToken: secret must be at least 32 bytes");
	}
	if (sub.length === 0) throw new Error("mintToken: sub is required");
	if (!Number.isSafeInteger(ttlSeconds) || ttlSeconds <= 0) {
		throw new Error("mintToken: ttlSeconds must be a positive integer");
	}

	const issued = Math.floor(Date.now() / 1000);
	const payload: Record<string, unknown> = {
		...claims,
		sub,
		iat: issued,
		exp: issued + ttlSeconds,
	};
	if (issuer !== undefined) payload.iss = issuer;
	if (audience !== undefined) payload.aud = audience;

	const unsigned = `${encode({ alg: "HS256", typ: "JWT" })}.${encode(payload)}`;
	const signature = createHmac("sha256", secret)
		.update(unsigned)
		.digest("base64url");
	return `${unsigned}.${signature}`;
}
