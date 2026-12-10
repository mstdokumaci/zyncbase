export interface TlsFiles {
	certFile: string;
	keyFile: string;
}

/** Response headers every app route sets. */
export const SECURITY_HEADERS = {
	"X-Content-Type-Options": "nosniff",
	"Referrer-Policy": "no-referrer",
} as const;

/** JSON response with the app's security headers. */
export function json(body: unknown, status = 200): Response {
	return Response.json(body, { status, headers: SECURITY_HEADERS });
}

/**
 * Reads a JSON object body. Size is limited by the listener's
 * `maxRequestBodySize`, so a route never buffers more than it declared.
 */
export async function readJsonObject(
	req: Request,
): Promise<Record<string, unknown>> {
	const text = await req.text();
	if (text.length === 0) return {};
	const value: unknown = JSON.parse(text);
	if (!value || typeof value !== "object" || Array.isArray(value)) {
		throw new Error("Expected a JSON object");
	}
	return value as Record<string, unknown>;
}

export function requestPath(req: Request): string {
	return new URL(req.url).pathname;
}

/** TLS options for `Bun.serve`; files are read by Bun, not here. */
export function serveTls(tls: TlsFiles | undefined) {
	if (!tls) return undefined;
	return { cert: Bun.file(tls.certFile), key: Bun.file(tls.keyFile) };
}
