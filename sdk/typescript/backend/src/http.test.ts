import { expect, test } from "bun:test";
import { appUrl, databaseUrlFor, isAllowedOrigin } from "./http";

const ORIGINS = ["http://localhost:8080"];

function request(headers: Record<string, string>, url = "http://app.test/") {
	return new Request(url, { headers });
}

test("isAllowedOrigin allows non-browser clients", () => {
	expect(isAllowedOrigin(request({}), ORIGINS)).toBe(true);
});

test("isAllowedOrigin matches an origin case-insensitively", () => {
	expect(
		isAllowedOrigin(request({ origin: "HTTP://LOCALHOST:8080" }), ORIGINS),
	).toBe(true);
});

test("isAllowedOrigin rejects an unrelated origin", () => {
	expect(
		isAllowedOrigin(request({ origin: "http://evil.test" }), ORIGINS),
	).toBe(false);
});

test("appUrl prefers a configured origin with the same scheme and port", () => {
	expect(appUrl("0.0.0.0", 8080, false, ORIGINS)).toBe("http://localhost:8080");
	// A configured origin with another port does not match the listener.
	expect(appUrl("0.0.0.0", 9090, false, ORIGINS)).toBe("http://localhost:9090");
});

test("appUrl normalizes wildcard and loopback binds to localhost", () => {
	expect(appUrl("0.0.0.0", 8080, false)).toBe("http://localhost:8080");
	expect(appUrl("::", 8080, false)).toBe("http://localhost:8080");
	expect(appUrl("127.0.0.1", 8080, false)).toBe("http://localhost:8080");
	expect(appUrl("::1", 8443, true)).toBe("https://localhost:8443");
});

test("appUrl keeps a real host and brackets IPv6", () => {
	expect(appUrl("192.168.1.5", 8080, false)).toBe("http://192.168.1.5:8080");
	expect(appUrl("2001:db8::1", 8080, false)).toBe("http://[2001:db8::1]:8080");
	expect(appUrl("[2001:db8::1]", 8080, false)).toBe(
		"http://[2001:db8::1]:8080",
	);
});

test("databaseUrlFor derives the browser URL from the request host", () => {
	expect(databaseUrlFor(request({ host: "example.test" }), 3001)).toBe(
		"ws://example.test:3001/ws",
	);
});

test("databaseUrlFor honors forwarded host and protocol", () => {
	expect(
		databaseUrlFor(
			request({
				"x-forwarded-host": "public.test",
				"x-forwarded-proto": "https",
			}),
			3001,
		),
	).toBe("wss://public.test:3001/ws");
});

test("databaseUrlFor falls back to the request scheme", () => {
	expect(
		databaseUrlFor(
			request({ host: "example.test" }, "https://app.test/"),
			3001,
		),
	).toBe("wss://example.test:3001/ws");
});

test("databaseUrlFor lets options override the scheme and path", () => {
	expect(
		databaseUrlFor(request({ host: "example.test" }), 3001, {
			secure: true,
			path: "/db",
		}),
	).toBe("wss://example.test:3001/db");
});
