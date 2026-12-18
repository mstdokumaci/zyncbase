import type { AuthConfig } from "@zyncbase/client";
import { serviceAuth } from "./mint.js";

/** ZyncBase server URL for a worker process (`ZYNCBASE_URL`). */
export function databaseUrlFromEnv(): string {
	const url = process.env.ZYNCBASE_URL;
	if (!url) throw new Error("ZYNCBASE_URL must be set");
	return url;
}

/** Service auth from `ZYNCBASE_SERVICE_SECRET` for a worker process. */
export function serviceAuthFromEnv(
	sub: string,
	claims?: Record<string, unknown>,
): AuthConfig {
	const secret = process.env.ZYNCBASE_SERVICE_SECRET;
	if (!secret) throw new Error("ZYNCBASE_SERVICE_SECRET must be set");
	return serviceAuth({
		secret,
		sub,
		...(claims !== undefined ? { claims } : {}),
	});
}
