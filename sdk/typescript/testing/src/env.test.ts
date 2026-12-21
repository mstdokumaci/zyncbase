import { expect, test } from "bun:test";
import { isolatedRuntimeEnv } from "./env";

test("isolatedRuntimeEnv removes inherited runtime overrides", () => {
	const saved = {
		ZYNCBASE_URL: process.env.ZYNCBASE_URL,
		ZYNCBASE_JWT_SECRET: process.env.ZYNCBASE_JWT_SECRET,
		ZYNCBASE_STATS_TOKEN: process.env.ZYNCBASE_STATS_TOKEN,
		TLS_CERT: process.env.TLS_CERT,
		ORIGINS: process.env.ORIGINS,
		HOST: process.env.HOST,
		UNRELATED_SETTING: process.env.UNRELATED_SETTING,
	};
	try {
		process.env.ZYNCBASE_URL = "ws://inherited";
		process.env.ZYNCBASE_JWT_SECRET = "inherited-secret";
		process.env.ZYNCBASE_STATS_TOKEN = "inherited-stats-token";
		process.env.TLS_CERT = "inherited.pem";
		process.env.ORIGINS = "http://inherited";
		process.env.HOST = "10.0.0.1";
		process.env.UNRELATED_SETTING = "kept";

		const env = isolatedRuntimeEnv({ HOST: "127.0.0.1" });
		expect(env.ZYNCBASE_URL).toBeUndefined();
		expect(env.ZYNCBASE_JWT_SECRET).toBeUndefined();
		expect(env.ZYNCBASE_STATS_TOKEN).toBeUndefined();
		expect(env.TLS_CERT).toBeUndefined();
		expect(env.ORIGINS).toBeUndefined();
		expect(env.UNRELATED_SETTING).toBe("kept");
		expect(env.HOST).toBe("127.0.0.1");
	} finally {
		for (const [key, value] of Object.entries(saved)) {
			if (value === undefined) delete process.env[key];
			else process.env[key] = value;
		}
	}
});
