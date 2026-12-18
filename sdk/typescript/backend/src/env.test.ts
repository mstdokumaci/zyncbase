import { afterEach, describe, expect, test } from "bun:test";
import { databaseUrlFromEnv, serviceAuthFromEnv } from "./env";

const SECRET = "test-secret-at-least-32-bytes-long";
const savedUrl = process.env.ZYNCBASE_URL;
const savedSecret = process.env.ZYNCBASE_SERVICE_SECRET;

afterEach(() => {
	if (savedUrl === undefined) delete process.env.ZYNCBASE_URL;
	else process.env.ZYNCBASE_URL = savedUrl;
	if (savedSecret === undefined) delete process.env.ZYNCBASE_SERVICE_SECRET;
	else process.env.ZYNCBASE_SERVICE_SECRET = savedSecret;
});

function decodePayload(token: string): Record<string, unknown> {
	return JSON.parse(
		Buffer.from(token.split(".")[1] ?? "", "base64url").toString(),
	) as Record<string, unknown>;
}

describe("databaseUrlFromEnv", () => {
	test("reads ZYNCBASE_URL", () => {
		process.env.ZYNCBASE_URL = "wss://db.example.com/ws";
		expect(databaseUrlFromEnv()).toBe("wss://db.example.com/ws");
	});

	test("fails when ZYNCBASE_URL is unset", () => {
		delete process.env.ZYNCBASE_URL;
		expect(() => databaseUrlFromEnv()).toThrow("ZYNCBASE_URL");
		process.env.ZYNCBASE_URL = "";
		expect(() => databaseUrlFromEnv()).toThrow("ZYNCBASE_URL");
	});
});

describe("serviceAuthFromEnv", () => {
	test("mints service tokens from ZYNCBASE_SERVICE_SECRET", async () => {
		process.env.ZYNCBASE_SERVICE_SECRET = SECRET;
		const auth = serviceAuthFromEnv("service:quorum", { room: "abc123" });
		expect("tokenProvider" in auth).toBe(true);
		if (!("tokenProvider" in auth)) return;
		const token = await auth.tokenProvider();
		const payload = decodePayload(token);
		expect(payload.sub).toBe("service:quorum");
		expect(payload.room).toBe("abc123");
	});

	test("fails when ZYNCBASE_SERVICE_SECRET is unset", () => {
		delete process.env.ZYNCBASE_SERVICE_SECRET;
		expect(() => serviceAuthFromEnv("service:quorum")).toThrow(
			"ZYNCBASE_SERVICE_SECRET",
		);
	});
});
