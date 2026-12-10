/** Browser-facing deployment URL math shared by ZyncBase app servers. */

export interface DatabaseUrlOptions {
	secure?: boolean;
	path?: string;
}

/** Requests without an Origin are non-browser clients and are allowed. */
export function isAllowedOrigin(
	req: Request,
	origins: readonly string[],
): boolean {
	const origin = req.headers.get("origin");
	if (!origin) return true;
	return origins.some(
		(allowed) => allowed.toLowerCase() === origin.toLowerCase(),
	);
}

/** Browser-facing app URL; wildcard/loopback binds display as localhost. */
function effectivePort(url: URL): number {
	if (url.port) return Number(url.port);
	return url.protocol === "https:" ? 443 : 80;
}

/** Browser-facing app URL; explicit origins win over host normalization. */
export function appUrl(
	host: string,
	port: number,
	secure: boolean,
	origins: readonly string[] = [],
): string {
	const scheme = secure ? "https:" : "http:";
	const configured = origins
		.map((origin) => new URL(origin))
		.find((url) => url.protocol === scheme && effectivePort(url) === port);
	if (configured) return configured.origin;

	const wildcard = host === "0.0.0.0" || host === "::" || host === "[::]";
	const loopback =
		host === "localhost" ||
		host === "127.0.0.1" ||
		host === "::1" ||
		host === "[::1]";
	const name = wildcard || loopback ? "localhost" : host;
	const urlHost =
		name.includes(":") && !name.startsWith("[") ? `[${name}]` : name;
	return `${scheme}//${urlHost}:${port}`;
}

/**
 * Builds the browser-facing ZyncBase URL from the request host. `0.0.0.0`
 * and `::` are bind addresses, not connect addresses, so never use them here.
 */
export function databaseUrlFor(
	req: Request,
	databasePort: number,
	options: DatabaseUrlOptions = {},
): string {
	const forwardedHost = req.headers.get("x-forwarded-host");
	const hostHeader = forwardedHost ?? req.headers.get("host") ?? "localhost";
	const hostname = new URL(`http://${hostHeader}`).hostname;
	const forwardedProto = req.headers.get("x-forwarded-proto");
	const secure =
		options.secure ??
		(forwardedProto
			? forwardedProto.split(",")[0]?.trim() === "https"
			: new URL(req.url).protocol === "https:");
	const protocol = secure ? "wss:" : "ws:";
	const path = options.path ?? "/ws";
	return `${protocol}//${hostname}:${databasePort}${path}`;
}
