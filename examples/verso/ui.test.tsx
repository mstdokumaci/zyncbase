import { afterAll, beforeAll, expect, setDefaultTimeout, test } from "bun:test";
import { mkdtemp, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { GlobalRegistrator } from "@happy-dom/global-registrator";
import {
	dropSockets,
	eventually,
	freePort,
	isolatedRuntimeEnv,
	once,
	recordWebSockets,
	waitForHttp,
} from "@zyncbase/testing";

setDefaultTimeout(120_000);

const NativeFetch = globalThis.fetch;
const NativeWebSocket = globalThis.WebSocket;

const APP_PORT = await freePort();
const DATA_DIR = await mkdtemp(join(tmpdir(), "verso-ui-"));

GlobalRegistrator.register({ url: `http://localhost:${APP_PORT}/` });
globalThis.WebSocket = NativeWebSocket;
let sessionRequests = 0;
globalThis.fetch = ((input: RequestInfo | URL, init?: RequestInit) => {
	if (typeof input === "string" && input.startsWith("/")) {
		if (input === "/session") sessionRequests += 1;
		return NativeFetch(`http://localhost:${APP_PORT}${input}`, init);
	}
	return NativeFetch(input, init);
}) as typeof fetch;

const { within, fireEvent, waitFor } = await import("@testing-library/dom");
// `screen` binds to the body of the first DOM registered in this process;
// bind queries to the body this test file just registered instead.
const screen = within(document.body);
const { render } = await import("@solidjs/web");
const { flush } = await import("solid-js");
const { App } = await import("./app");

const disposers: Array<() => void> = [];
function renderApp(): void {
	const dispose = render(() => <App />, document.body);
	flush();
	disposers.push(dispose);
}
function cleanup(): void {
	while (disposers.length > 0) disposers.pop()?.();
	flush();
}
const { joinWorkspace, leaveWorkspace, storedIdentity } = await import(
	"./session"
);

let dev: Bun.Subprocess | undefined;

beforeAll(async () => {
	const { buildBrowser } = await import("./build");
	const assetsDir = join(DATA_DIR, "assets");
	await buildBrowser(assetsDir);
	dev = Bun.spawn(["bun", "examples/verso/server.ts"], {
		cwd: process.cwd(),
		env: isolatedRuntimeEnv({
			PORT: String(APP_PORT),
			HOST: "127.0.0.1",
			ORIGINS: `http://localhost:${APP_PORT}`,
			ZYNCBASE_PORT: "0",
			ZYNCBASE_DATA_DIR: DATA_DIR,
			VERSO_ASSETS_DIR: assetsDir,
		}),
		stdout: "ignore",
		stderr: "ignore",
	});
	await waitForHttp(`http://127.0.0.1:${APP_PORT}/health`, {
		timeoutMs: 60_000,
		label: "Verso dev server",
	});
});

afterAll(async () => {
	cleanup();
	dev?.kill("SIGINT");
	await dev?.exited.catch(() => {});
	await GlobalRegistrator.unregister();
	await rm(DATA_DIR, { recursive: true, force: true });
});

test("joining opens the seeded welcome page in the editor", async () => {
	renderApp();
	// Solid controlled inputs listen to the native input event; fireEvent.change does not dispatch one here.
	fireEvent.input(screen.getByPlaceholderText("you@example.com"), {
		target: { value: "ada@verso.test" },
	});
	flush();
	fireEvent.input(screen.getByPlaceholderText("Ada"), {
		target: { value: "Ada Lovelace" },
	});
	flush();
	fireEvent.click(screen.getByRole("button", { name: "Enter workspace" }));

	await waitFor(
		() => expect(screen.getByDisplayValue("Welcome")).toBeTruthy(),
		{ timeout: 30_000 },
	);
	await waitFor(
		() =>
			expect(document.querySelector(".prose")?.textContent ?? "").toContain(
				"Everything here is a row",
			),
		{ timeout: 30_000 },
	);
	expect(screen.getByText("Ada Lovelace")).toBeTruthy();
	// The identity persists in localStorage (not the token, not sessionStorage),
	// so reopening the browser restores this session.
	expect(localStorage.getItem("verso:identity")).toContain("ada@verso.test");
	// Color is assigned from presence at runtime, never stored with identity.
	expect(localStorage.getItem("verso:identity")).not.toContain('"color"');
	expect(sessionStorage.getItem("verso:identity")).toBeNull();

	// The local user is rendered once: awareness also carries this client.
	await waitFor(
		() =>
			expect(document.querySelectorAll(".page__tools .avatar")).toHaveLength(1),
		{ timeout: 10_000 },
	);

	// Connected before mount: no offline banner, and the pill says live.
	expect(document.querySelector(".notice")).toBeNull();
	expect(document.querySelector(".link-pill")?.textContent).toBe("live");

	// The seeded page was written by the service account, so it has no name;
	// a page this person creates names them in the meta line.
	expect(document.querySelector(".page__meta")?.textContent ?? "").toContain(
		"Created",
	);
	fireEvent.click(screen.getByText("+ New"));
	await waitFor(
		() =>
			expect(
				document.querySelector(".page__meta")?.textContent ?? "",
			).toContain("Ada Lovelace"),
		{ timeout: 30_000 },
	);
});

test("a reconnecting browser client asks the app for a fresh token", async () => {
	const recorder = recordWebSockets();
	const before = sessionRequests;
	const session = await joinWorkspace({
		email: "grace@verso.test",
		name: "Grace Hopper",
	}).finally(recorder.restore);
	try {
		expect(sessionRequests).toBe(before + 1);
		const dropped = once(session.client, "disconnected");
		dropSockets(recorder);
		await dropped;
		await eventually(
			"browser client reconnected",
			() => session.client.status === "connected",
			15_000,
		);
		// A static token would expire under a long-lived tab.
		expect(sessionRequests).toBe(before + 2);
	} finally {
		leaveWorkspace(session);
	}
});

test("blocked localStorage does not break joining, restoring, or leaving", async () => {
	// defineProperty because happy-dom's proxied Storage ignores plain
	// assignment/delete; counters prove the stubs ran (no vacuous pass).
	// Covers throwing accessors only, not real browser storage errors.
	const calls = { getItem: 0, setItem: 0, removeItem: 0 };
	const denied = (method: keyof typeof calls) => (): never => {
		calls[method] += 1;
		throw new Error("denied");
	};
	const original = {
		getItem: localStorage.getItem,
		setItem: localStorage.setItem,
		removeItem: localStorage.removeItem,
	};
	localStorage.clear();
	for (const method of Object.keys(calls) as (keyof typeof calls)[]) {
		Object.defineProperty(localStorage, method, {
			value: denied(method),
			configurable: true,
			writable: true,
		});
	}
	try {
		// Restore reads storage first: a throw there means "no identity",
		// not a wedged loading screen.
		expect(storedIdentity()).toBeNull();
		expect(calls.getItem).toBeGreaterThanOrEqual(1);
		const session = await joinWorkspace({
			email: "storage-blocked@verso.test",
			name: "Blocked Storage",
		});
		expect(session.identity.email).toBe("storage-blocked@verso.test");
		expect(session.client.status).toBe("connected");
		// The only save attempt threw, so nothing was persisted — asserting
		// that after leaveWorkspace could mask a save+remove pair.
		expect(calls.setItem).toBeGreaterThanOrEqual(1);
		leaveWorkspace(session);
		expect(calls.removeItem).toBeGreaterThanOrEqual(1);
		expect(session.client.status).not.toBe("connected");
	} finally {
		for (const method of Object.keys(calls) as (keyof typeof calls)[]) {
			Object.defineProperty(localStorage, method, {
				value: original[method],
				configurable: true,
				writable: true,
			});
		}
	}
	// The blocked save really did not persist anything.
	expect(localStorage.getItem("verso:identity")).toBeNull();
});

test("opening with a missing page hash falls back to the seeded welcome page", async () => {
	localStorage.clear();
	location.hash = "#/missing-after-reset";
	renderApp();
	fireEvent.input(screen.getByPlaceholderText("you@example.com"), {
		target: { value: "reset-check@verso.test" },
	});
	flush();
	fireEvent.click(screen.getByRole("button", { name: "Enter workspace" }));

	await waitFor(
		() => expect(screen.getByDisplayValue("Welcome")).toBeTruthy(),
		{ timeout: 30_000 },
	);
	await waitFor(() => expect(location.hash).not.toBe("#/missing-after-reset"), {
		timeout: 10_000,
	});
	cleanup();
});
