import { expect } from "bun:test";
import { createHmac } from "node:crypto";
import { mintServiceToken, serviceAuth } from "@zyncbase/backend";
import { createClient } from "@zyncbase/client";
import { createTestJwt, E2E_SERVICE_SECRET } from "./harness";

/** An HS256 user token signed without `mintToken`'s subject checks. */
function rawUserToken(secret: string, sub: string): string {
	const encode = (value: unknown) =>
		Buffer.from(JSON.stringify(value)).toString("base64url");
	const now = Math.floor(Date.now() / 1000);
	const unsigned = `${encode({ alg: "HS256", typ: "JWT" })}.${encode({ sub, iat: now, exp: now + 600 })}`;
	const signature = createHmac("sha256", secret)
		.update(unsigned)
		.digest("base64url");
	return `${unsigned}.${signature}`;
}

async function ticketStatus(port: number, token: string): Promise<number> {
	const response = await fetch(`http://127.0.0.1:${port}/auth/ticket`, {
		method: "POST",
		headers: { Authorization: `Bearer ${token}` },
	});
	await response.body?.cancel();
	return response.status;
}

/**
 * Backend-signed service tokens get `$session.isService`; user tokens can never
 * reach the `service:` or `anon:` subject namespaces, at ticket time or on refresh.
 */
export async function run(port: number, jwtSecret: string): Promise<void> {
	const url = `ws://127.0.0.1:${port}`;
	const sub = "service:e2e";
	const serviceToken = () =>
		mintServiceToken({ secret: E2E_SERVICE_SECRET, sub });

	expect(await ticketStatus(port, serviceToken())).toBe(200);
	expect(
		await ticketStatus(port, mintServiceToken({ secret: jwtSecret, sub })),
	).toBe(401);
	expect(await ticketStatus(port, rawUserToken(jwtSecret, sub))).toBe(401);
	expect(
		await ticketStatus(port, rawUserToken(jwtSecret, `anon:${"0".repeat(32)}`)),
	).toBe(401);

	const service = createClient({
		url,
		auth: serviceAuth({ secret: E2E_SERVICE_SECRET, sub }),
	});
	// A user token carrying every mapped claim is still not a service.
	const user = createClient({
		url,
		auth: {
			token: createTestJwt(jwtSecret, "service-auth-user", { role: "admin" }),
		},
	});
	try {
		await Promise.all([service.connect(), user.connect()]);
		await service.store.set(["tasks", "by-service"], { title: "service" });
		const denied = await user.store
			.set(["tasks", "by-user"], { title: "user" })
			.then(
				() => null,
				(err: { code?: string }) => err.code,
			);
		expect(denied).toBe("PERMISSION_DENIED");

		// A fresh service token keeps the session.
		await service.authRefresh(serviceToken());
		await service.store.set(["tasks", "after-refresh"], { title: "service" });

		// A user token for the same subject ends it.
		const closed = new Promise<{ code?: string }>((resolve) => {
			service.on("disconnected", (detail) => resolve(detail));
		});
		await service.authRefresh(rawUserToken(jwtSecret, sub)).catch(() => {});
		expect((await closed).code).toBe("AUTH_FAILED");
		console.log("E2E service auth passed.");
	} finally {
		service.disconnect();
		user.disconnect();
	}
}
