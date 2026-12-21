import { expect } from "bun:test";
import { generateKeyPairSync, type KeyObject, sign } from "node:crypto";
import * as fs from "node:fs";
import * as path from "node:path";
import { createClient, createGoogleAuth } from "@zyncbase/client";
import { type E2ETestContext, SERVER_BIN } from "./harness";

const GOOGLE_CLIENT_ID = "e2e-test-client.apps.googleusercontent.com";
// Intentionally longer than 32 bytes to verify the server does not truncate it.
const GOOGLE_SECRET =
	"e2e-google-session-secret-0123456789abcdef-extra-bytes-kept";
const ALLOWED_ORIGIN = "https://app.example.test";

interface RsaKeyMaterial {
	kid: string;
	privateKey: KeyObject;
	jwk: JsonWebKey & { kid: string; alg: string; use: string };
}

function makeRsaKey(kid: string): RsaKeyMaterial {
	const { publicKey, privateKey } = generateKeyPairSync("rsa", {
		modulusLength: 2048,
	});
	const exported = publicKey.export({ format: "jwk" });
	return {
		kid,
		privateKey,
		jwk: {
			kty: "RSA",
			kid,
			alg: "RS256",
			use: "sig",
			n: exported.n,
			e: exported.e,
		},
	};
}

function signGoogleIdToken(
	key: RsaKeyMaterial,
	payload: Record<string, unknown>,
): string {
	const encode = (value: unknown) =>
		Buffer.from(JSON.stringify(value)).toString("base64url");
	const header = { alg: "RS256", typ: "JWT", kid: key.kid };
	const unsigned = `${encode(header)}.${encode(payload)}`;
	const signature = sign("RSA-SHA256", Buffer.from(unsigned), key.privateKey);
	return `${unsigned}.${signature.toString("base64url")}`;
}

async function waitForHealth(port: number, timeoutMs = 15_000): Promise<void> {
	const deadline = Date.now() + timeoutMs;
	while (Date.now() < deadline) {
		try {
			const res = await fetch(`http://127.0.0.1:${port}/health`);
			if (res.status === 200) return;
		} catch {}
		await Bun.sleep(100);
	}
	throw new Error(`Server on port ${port} did not become healthy in time`);
}

export async function run(ctx: E2ETestContext): Promise<void> {
	const key1 = makeRsaKey("google-key-1");
	const key2 = makeRsaKey("google-key-2");
	let activeKeys = [key1.jwk];

	const jwksServer = Bun.serve({
		hostname: "127.0.0.1",
		port: 0,
		fetch(req) {
			const url = new URL(req.url);
			if (url.pathname === "/certs") {
				return new Response(JSON.stringify({ keys: activeKeys }), {
					status: 200,
					headers: { "Content-Type": "application/json" },
				});
			}
			return new Response("Not Found", { status: 404 });
		},
	});

	const port = ctx.port;
	const dataDir = ctx.dataPath("google-auth");
	fs.mkdirSync(dataDir, { recursive: true });
	const authPath = path.join(ctx.artifactDir, "auth-google.json");
	const configPath = path.join(ctx.artifactDir, "zyncbase-config-google.json");

	fs.writeFileSync(
		authPath,
		JSON.stringify(
			{
				namespaces: [
					{
						pattern: "*",
						storeFilter: true,
						presenceRead: false,
						presenceWrite: false,
					},
				],
				store: [
					{
						collection: "tasks",
						read: true,
						write: {
							or: [
								{ "$session.hd": { eq: "allowed.example" } },
								{ "$session.email": { eq: "admin@other.example" } },
							],
						},
					},
					{ collection: "*", read: false, write: false },
				],
				actions: [{ action: "*", invoke: false }],
			},
			null,
			2,
		),
	);

	// Intentionally NO authentication.jwt section.
	fs.writeFileSync(
		configPath,
		JSON.stringify(
			{
				server: { host: "127.0.0.1", port },
				dataDir,
				schema: path.resolve(ctx.schemaPath("schema-sync.json")),
				authorization: authPath,
				security: {
					allowedOrigins: [ALLOWED_ORIGIN],
					allowLocalhost: true,
				},
				authentication: {
					google: {
						clientId: GOOGLE_CLIENT_ID,
						secret: GOOGLE_SECRET,
						sessionTtlSeconds: 3600,
						jwksUrl: `http://127.0.0.1:${jwksServer.port}/certs`,
					},
					session: {
						claims: {
							email: "email",
							hd: "hd",
						},
					},
				},
				logging: { level: "warn", format: "text" },
			},
			null,
			2,
		),
	);

	const proc = Bun.spawn([SERVER_BIN, "--config", configPath], {
		stdout: "pipe",
		stderr: "pipe",
	});

	try {
		await waitForHealth(port);
		const httpBase = `http://127.0.0.1:${port}`;
		const wsUrl = `ws://127.0.0.1:${port}/ws`;
		const now = Math.floor(Date.now() / 1000);

		// 1. CORS preflight checks
		const preflightOk = await fetch(`${httpBase}/auth/google`, {
			method: "OPTIONS",
			headers: { Origin: ALLOWED_ORIGIN },
		});
		expect(preflightOk.status).toBe(204);
		expect(preflightOk.headers.get("access-control-allow-origin")).toBe(
			ALLOWED_ORIGIN,
		);
		expect(preflightOk.headers.get("access-control-allow-methods")).toBe(
			"POST",
		);

		const preflightBad = await fetch(`${httpBase}/auth/google`, {
			method: "OPTIONS",
			headers: { Origin: "https://evil.example" },
		});
		expect(preflightBad.status).toBe(403);

		// 2. Full login via createGoogleAuth -> client.connect -> authorized write
		const aliceIdToken = signGoogleIdToken(key1, {
			iss: "https://accounts.google.com",
			aud: GOOGLE_CLIENT_ID,
			sub: "alice-sub-1",
			email: "alice@allowed.example",
			email_verified: true,
			hd: "allowed.example",
			name: "Alice Example",
			exp: now + 3600,
		});
		const googleAlice = createGoogleAuth({
			url: wsUrl,
			clientId: GOOGLE_CLIENT_ID,
		});
		const sessionAlice = await googleAlice.signInWithIdToken(aliceIdToken);
		expect(sessionAlice.user.externalId).toBe("google:alice-sub-1");
		expect(sessionAlice.user.email).toBe("alice@allowed.example");
		expect(sessionAlice.user.hd).toBe("allowed.example");

		const clientAlice = createClient({ url: wsUrl, auth: googleAlice.auth });
		try {
			await clientAlice.connect();
			await clientAlice.store.set(["tasks", "google-task-1"], {
				title: "created via google auth",
			});

			// AuthRefresh with a freshly exchanged Google token keeps the connection.
			const refreshed = await googleAlice.signInWithIdToken(
				signGoogleIdToken(key1, {
					iss: "accounts.google.com", // alternate valid Google issuer
					aud: GOOGLE_CLIENT_ID,
					sub: "alice-sub-1",
					email: "alice@allowed.example",
					email_verified: true,
					hd: "allowed.example",
					exp: now + 7200,
				}),
			);
			await clientAlice.authRefresh(refreshed.token);
			await clientAlice.store.set(["tasks", "google-task-2"], {
				title: "after refresh",
			});
		} finally {
			clientAlice.disconnect();
		}

		// 3. Authenticated user without matching hd/email is denied writes.
		const bobIdToken = signGoogleIdToken(key1, {
			iss: "https://accounts.google.com",
			aud: GOOGLE_CLIENT_ID,
			sub: "bob-sub-2",
			email: "bob@other.example",
			email_verified: true,
			exp: now + 3600,
		});
		const googleBob = createGoogleAuth({
			url: wsUrl,
			clientId: GOOGLE_CLIENT_ID,
		});
		await googleBob.signInWithIdToken(bobIdToken);
		const clientBob = createClient({ url: wsUrl, auth: googleBob.auth });
		try {
			await clientBob.connect();
			const deniedCode = await clientBob.store
				.set(["tasks", "bob-task"], { title: "denied" })
				.then(
					() => null,
					(err: { code?: string }) => err.code,
				);
			expect(deniedCode).toBe("PERMISSION_DENIED");
		} finally {
			clientBob.disconnect();
		}

		// 4. Rejections: expired, wrong aud, wrong iss, unverified email, raw Google token at /auth/ticket, bad origin, oversized body
		const badTokens = [
			signGoogleIdToken(key1, {
				iss: "https://accounts.google.com",
				aud: GOOGLE_CLIENT_ID,
				sub: "exp-1",
				exp: now - 10,
			}),
			signGoogleIdToken(key1, {
				iss: "https://accounts.google.com",
				aud: "wrong-client-id",
				sub: "aud-1",
				exp: now + 3600,
			}),
			signGoogleIdToken(key1, {
				iss: "https://not-google.example",
				aud: GOOGLE_CLIENT_ID,
				sub: "iss-1",
				exp: now + 3600,
			}),
			signGoogleIdToken(key1, {
				iss: "https://accounts.google.com",
				aud: GOOGLE_CLIENT_ID,
				sub: "unv-1",
				email: "x@example.com",
				email_verified: false,
				exp: now + 3600,
			}),
		];
		for (const bad of badTokens) {
			const res = await fetch(`${httpBase}/auth/google`, {
				method: "POST",
				headers: { "Content-Type": "application/json" },
				body: JSON.stringify({ idToken: bad }),
			});
			expect(res.status).toBe(401);
		}

		const rawTicketRes = await fetch(`${httpBase}/auth/ticket`, {
			method: "POST",
			headers: { Authorization: `Bearer ${aliceIdToken}` },
		});
		expect(rawTicketRes.status).toBe(401);

		const badOriginRes = await fetch(`${httpBase}/auth/google`, {
			method: "POST",
			headers: {
				Origin: "https://evil.example",
				"Content-Type": "application/json",
			},
			body: JSON.stringify({ idToken: aliceIdToken }),
		});
		expect(badOriginRes.status).toBe(403);

		const bigRes = await fetch(`${httpBase}/auth/google`, {
			method: "POST",
			headers: { "Content-Type": "application/json" },
			body: JSON.stringify({ idToken: "a".repeat(9000) }),
		});
		expect(bigRes.status).toBe(413);

		// 5. Unknown kid returns 401 (and schedules out-of-cycle refresh).
		activeKeys = [key1.jwk, key2.jwk];
		const unknownKidToken = signGoogleIdToken(key2, {
			iss: "https://accounts.google.com",
			aud: GOOGLE_CLIENT_ID,
			sub: "rotated-1",
			exp: now + 3600,
		});
		const unknownKidRes = await fetch(`${httpBase}/auth/google`, {
			method: "POST",
			headers: { "Content-Type": "application/json" },
			body: JSON.stringify({ idToken: unknownKidToken }),
		});
		expect(unknownKidRes.status).toBe(401);

		console.log("E2E Google auth passed.");
	} finally {
		proc.kill("SIGTERM");
		await proc.exited;
		jwksServer.stop(true);
	}
}
