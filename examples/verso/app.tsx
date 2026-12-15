import { createEffect, createSignal, Show } from "solid-js";
import { limits } from "./schema-types";
import {
	joinWorkspace,
	leaveWorkspace,
	storedIdentity,
	type VersoSession,
} from "./session";
import type { Identity } from "./shared";
import { Workspace } from "./workspace";

export function App() {
	const [session, setSession] = createSignal<VersoSession | null>(null);
	const [restoring, setRestoring] = createSignal(true);

	createEffect(
		() => undefined,
		() => {
			const identity = storedIdentity();
			if (!identity) {
				setRestoring(false);
				return;
			}
			void joinWorkspace(identity)
				.then(setSession)
				.catch(() => {})
				.finally(() => setRestoring(false));
		},
		{ ssrSource: "client" },
	);

	const onLeave = () => {
		const current = session();
		if (current) leaveWorkspace(current);
		setSession(null);
		location.hash = "";
	};

	return (
		<Show
			when={!restoring()}
			fallback={
				<div class="gate">
					<p class="muted">Opening your workspace…</p>
				</div>
			}
		>
			<Show when={session()} fallback={<Join onJoined={setSession} />}>
				{(current) => <Workspace session={current()} onLeave={onLeave} />}
			</Show>
		</Show>
	);
}

function Join(props: { onJoined: (session: VersoSession) => void }) {
	const [email, setEmail] = createSignal("");
	const [name, setName] = createSignal("");
	const [busy, setBusy] = createSignal(false);
	const [error, setError] = createSignal<string | null>(null);

	const submit = async (event: SubmitEvent) => {
		event.preventDefault();
		if (busy()) return;
		setBusy(true);
		setError(null);
		try {
			const identity: Identity = {
				email: email().trim(),
				name: name().trim() || email().trim().split("@")[0] || "Someone",
			};
			props.onJoined(await joinWorkspace(identity));
		} catch (cause) {
			setError(cause instanceof Error ? cause.message : "Could not join");
			setBusy(false);
		}
	};

	return (
		<div class="gate">
			<form class="gate__card" onSubmit={submit}>
				<p class="eyebrow">a very small workspace</p>
				<h1 class="wordmark">verso</h1>
				<p class="gate__blurb">
					Pages are rows. Bodies are Yjs documents. Type in the same page from
					two windows and watch the text merge.
				</p>
				<label class="field">
					<span>Email</span>
					<input
						type="email"
						required
						autocomplete="off"
						placeholder="you@example.com"
						value={email()}
						onInput={(event) => {
							setEmail(event.currentTarget.value);
						}}
					/>
				</label>
				<label class="field">
					<span>Display name</span>
					<input
						type="text"
						maxlength={limits.store.users.name.maxLength}
						placeholder="Ada"
						value={name()}
						onInput={(event) => {
							setName(event.currentTarget.value);
						}}
					/>
				</label>
				<Show when={error()}>
					{(message) => <p class="notice notice--error">{message()}</p>}
				</Show>
				<button type="submit" class="primary" disabled={busy()}>
					{busy() ? "Opening…" : "Enter workspace"}
				</button>
				<p class="fineprint">
					Public sandbox · resets daily at 04:00 UTC. Identity here is claimed,
					not verified: any email opens the same workspace under that name. Your
					caret color is assigned automatically while you're online.
				</p>
				<footer class="demo-credit">
					Built with{" "}
					<a
						href="https://zyncbase.dev"
						target="_blank"
						rel="noopener noreferrer"
					>
						ZyncBase
					</a>
					{" · "}
					<a
						href="https://docs.zyncbase.dev"
						target="_blank"
						rel="noopener noreferrer"
					>
						Docs
					</a>
					{" · "}
					<a
						href="https://github.com/mstdokumaci/zyncbase/tree/main/examples/verso"
						target="_blank"
						rel="noopener noreferrer"
					>
						Source
					</a>
				</footer>
			</form>
		</div>
	);
}
