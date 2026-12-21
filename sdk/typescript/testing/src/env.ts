const INHERITED_RUNTIME_ENV = [
	"ZYNCBASE_URL",
	"ZYNCBASE_JWT_SECRET",
	"ZYNCBASE_SERVICE_SECRET",
	"ZYNCBASE_STATS_TOKEN",
	"ZYNCBASE_QUIET",
	"ZYNCBASE_SERVER_BIN",
	"ZYNCBASE_BINARY",
	"TLS_CERT",
	"TLS_KEY",
	"ORIGINS",
	"HOST",
] as const;

/**
 * Builds a child environment with the shell's runtime overrides removed, so a
 * spawned app server starts its own ZyncBase instead of joining a dev one.
 * See the `zyncbase` launcher README for the environment contract.
 */
export function isolatedRuntimeEnv(
	overrides: Record<string, string | undefined>,
): Record<string, string | undefined> {
	const env: Record<string, string | undefined> = { ...process.env };
	for (const key of INHERITED_RUNTIME_ENV) delete env[key];
	return { ...env, ...overrides };
}
