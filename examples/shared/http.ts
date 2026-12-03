import { readFile } from "node:fs/promises";
import {
	createServer as createHttpServer,
	type IncomingMessage,
	type RequestListener,
	type Server,
	type ServerResponse,
} from "node:http";
import { createServer as createHttpsServer } from "node:https";

export interface TlsFiles {
	certFile: string;
	keyFile: string;
}

/** HTTP by default; HTTPS when TLS files are configured. */
export async function createAppServer(
	tls: TlsFiles | undefined,
	handler: RequestListener,
): Promise<Server> {
	if (!tls) return createHttpServer(handler);
	const [cert, key] = await Promise.all([
		readFile(tls.certFile),
		readFile(tls.keyFile),
	]);
	return createHttpsServer({ cert, key }, handler);
}

export function sendJson(
	res: ServerResponse,
	status: number,
	body: unknown,
): void {
	res.writeHead(status, {
		"Content-Type": "application/json",
		"Cache-Control": "no-store",
	});
	res.end(JSON.stringify(body));
}

export async function readJsonObject(
	req: IncomingMessage,
	maxBytes = 2048,
): Promise<Record<string, unknown>> {
	const chunks: Buffer[] = [];
	let size = 0;
	for await (const chunk of req) {
		size += chunk.length;
		if (size > maxBytes) throw new Error("Request too large");
		chunks.push(Buffer.from(chunk));
	}
	if (size === 0) return {};
	const value: unknown = JSON.parse(Buffer.concat(chunks).toString());
	if (!value || typeof value !== "object" || Array.isArray(value)) {
		throw new Error("Expected a JSON object");
	}
	return value as Record<string, unknown>;
}

export function requestPath(
	req: IncomingMessage,
	base = "http://localhost",
): string {
	return new URL(req.url ?? "/", base).pathname;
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

/** Requests without an Origin are non-browser clients and are allowed. */
export function isAllowedOrigin(
	req: IncomingMessage,
	origins: readonly string[],
): boolean {
	const origin = req.headers.origin;
	if (!origin) return true;
	return origins.some(
		(allowed) => allowed.toLowerCase() === origin.toLowerCase(),
	);
}

export interface DatabaseUrlOptions {
	secure?: boolean;
	path?: string;
}

/**
 * Builds the browser-facing ZyncBase URL from the request host. `0.0.0.0`
 * and `::` are bind addresses, not connect addresses, so never use them here.
 */
export function databaseUrlFor(
	req: IncomingMessage,
	databasePort: number,
	options: DatabaseUrlOptions = {},
): string {
	const forwardedHost = req.headers["x-forwarded-host"];
	const hostHeader =
		(typeof forwardedHost === "string" ? forwardedHost : undefined) ??
		req.headers.host ??
		"localhost";
	const hostname = new URL(`http://${hostHeader}`).hostname;
	const forwardedProto = req.headers["x-forwarded-proto"];
	const secure =
		options.secure ??
		(typeof forwardedProto === "string"
			? forwardedProto.split(",")[0]?.trim() === "https"
			: (req.socket as { encrypted?: boolean }).encrypted === true);
	const protocol = secure ? "wss:" : "ws:";
	const path = options.path ?? "/ws";
	return `${protocol}//${hostname}:${databasePort}${path}`;
}
