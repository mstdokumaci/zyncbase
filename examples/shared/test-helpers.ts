export type {
	WaitForHttpOptions,
	WebSocketRecorder,
} from "@zyncbase/testing";
export {
	decodeJwt,
	dropSockets,
	eventually,
	freePort,
	recordWebSockets,
	waitForHttp,
} from "@zyncbase/testing";

const INHERITED_RUNTIME_ENV = [
	"ZYNCBASE_URL",
	"ZYNCBASE_JWT_SECRET",
	"ZYNCBASE_SERVICE_SECRET",
	"ZYNCBASE_QUIET",
	"ZYNCBASE_SERVER_BIN",
	"ZYNCBASE_BINARY",
	"TLS_CERT",
	"TLS_KEY",
	"ORIGINS",
	"HOST",
] as const;

/** Builds a child environment with runtime overrides removed. */
export function isolatedRuntimeEnv(
	overrides: Record<string, string | undefined>,
): Record<string, string | undefined> {
	const env: Record<string, string | undefined> = { ...process.env };
	for (const key of INHERITED_RUNTIME_ENV) delete env[key];
	return { ...env, ...overrides };
}
