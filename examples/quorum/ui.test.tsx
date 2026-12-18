import { afterAll, expect, setDefaultTimeout, test } from "bun:test";
import { GlobalRegistrator } from "@happy-dom/global-registrator";
import { startQuorumTestRuntime } from "./test-runtime";

setDefaultTimeout(120_000);

const NativeWebSocket = globalThis.WebSocket;
const NativeAbortController = globalThis.AbortController;
const NativeAbortSignal = globalThis.AbortSignal;
const previousUrl = process.env.VITE_ZYNCBASE_URL;
const runtime = await startQuorumTestRuntime();
process.env.VITE_ZYNCBASE_URL = runtime.url;
GlobalRegistrator.register({ url: "http://localhost:5173/" });
globalThis.WebSocket = NativeWebSocket;
globalThis.AbortController = NativeAbortController;
globalThis.AbortSignal = NativeAbortSignal;

const { act, render, screen, fireEvent, waitFor, cleanup } = await import(
	"@testing-library/react"
);
const { createElement } = await import("react");
const { App } = await import("./app");

afterAll(async () => {
	await act(async () => {
		cleanup();
		await new Promise((resolve) => setTimeout(resolve, 0));
	});
	await GlobalRegistrator.unregister();
	await runtime.stop();
	if (previousUrl === undefined) delete process.env.VITE_ZYNCBASE_URL;
	else process.env.VITE_ZYNCBASE_URL = previousUrl;
});

test("the anonymous landing can run a demo room through reveal", async () => {
	const originalConfirm = window.confirm;
	render(createElement(App));
	try {
		fireEvent.change(screen.getByLabelText("Your name"), {
			target: { value: "UI Host" },
		});
		fireEvent.click(screen.getByRole("button", { name: "Try the demo" }));

		await waitFor(
			() => expect(screen.getByText("Demo: Sprint 42")).toBeTruthy(),
			{ timeout: 20_000 },
		);
		await waitFor(
			() =>
				expect(
					(
						screen.getByRole("button", {
							name: "Start voting",
						}) as HTMLButtonElement
					).disabled,
				).toBe(false),
			{ timeout: 10_000 },
		);
		fireEvent.click(screen.getByRole("button", { name: "Start voting" }));
		await waitFor(() => expect(screen.getByText(/votes left/)).toBeTruthy(), {
			timeout: 10_000,
		});

		const addVote = screen.getAllByRole("button", { name: "Add one vote" })[0];
		if (!addVote) throw new Error("No vote button rendered");
		fireEvent.click(addVote);
		await waitFor(
			() =>
				expect(
					screen.getByText(
						(_, element) =>
							element?.tagName === "STRONG" &&
							/4\s*of\s*5\s*votes left/.test(element.textContent ?? ""),
					),
				).toBeTruthy(),
			{ timeout: 10_000 },
		);

		window.confirm = () => true;
		fireEvent.click(screen.getByRole("button", { name: "Close and reveal" }));
		await waitFor(
			() => expect(screen.getByText("The room has decided.")).toBeTruthy(),
			{ timeout: 15_000 },
		);
	} finally {
		await act(async () => {
			cleanup();
			await new Promise((resolve) => setTimeout(resolve, 0));
		});
		window.confirm = originalConfirm;
	}
});
