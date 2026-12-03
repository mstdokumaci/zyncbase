import { describe, expect, test } from "bun:test";
import { createHmac } from "node:crypto";
import { mintToken } from "./mint";

const SECRET = "test-secret-at-least-32-bytes-long";

function decodePart(part: string): Record<string, unknown> {
	return JSON.parse(Buffer.from(part, "base64url").toString()) as Record<
		string,
		unknown
	>;
}

function verify(token: string): boolean {
	const [header, payload, signature] = token.split(".");
	if (!header || !payload || !signature) return false;
	const expected = createHmac("sha256", SECRET)
		.update(`${header}.${payload}`)
		.digest("base64url");
	return expected === signature;
}

describe("mintToken", () => {
	test("mints a verifiable HS256 JWT with projected claims", () => {
		const token = mintToken({
			secret: SECRET,
			sub: "user-1",
			claims: { role: "worker", room: "room:1" },
			ttlSeconds: 600,
			issuer: "app",
			audience: "zyncbase",
		});
		const [header, payload, signature] = token.split(".");
		expect(header).toBeDefined();
		expect(payload).toBeDefined();
		expect(signature).toBeDefined();
		if (!header || !payload) throw new Error("missing token parts");

		expect(decodePart(header)).toEqual({ alg: "HS256", typ: "JWT" });
		const claims = decodePart(payload);
		expect(claims.sub).toBe("user-1");
		expect(claims.role).toBe("worker");
		expect(claims.room).toBe("room:1");
		expect(claims.iss).toBe("app");
		expect(claims.aud).toBe("zyncbase");
		expect(claims.exp).toBe((claims.iat as number) + 600);
		expect(verify(token)).toBe(true);
	});

	test("reserved claims cannot be overridden", () => {
		const token = mintToken({
			secret: SECRET,
			sub: "real-subject",
			claims: { sub: "spoofed", iat: 1, exp: 2 },
		});
		const payload = decodePart(token.split(".")[1] ?? "");
		expect(payload.sub).toBe("real-subject");
		expect(payload.iat).toBeGreaterThan(1);
		expect(payload.exp).toBeGreaterThan(2);
	});

	test("defaults to a one hour lifetime", () => {
		const token = mintToken({ secret: SECRET, sub: "user-1" });
		const payload = decodePart(token.split(".")[1] ?? "");
		expect(payload.exp).toBe((payload.iat as number) + 3600);
	});

	test("rejects invalid input", () => {
		expect(() => mintToken({ secret: "", sub: "user-1" })).toThrow();
		expect(() => mintToken({ secret: "x".repeat(31), sub: "user-1" })).toThrow(
			"at least 32 bytes",
		);
		expect(() =>
			mintToken({ secret: "x".repeat(32), sub: "user-1" }),
		).not.toThrow();
		expect(() => mintToken({ secret: SECRET, sub: "" })).toThrow();
		expect(() =>
			mintToken({ secret: SECRET, sub: "user-1", ttlSeconds: 0 }),
		).toThrow();
	});
});
