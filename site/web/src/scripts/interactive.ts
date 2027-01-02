const THEME_STORAGE_KEY = "zb-theme";

function setTheme(theme: "dark" | "light"): void {
	const root = document.documentElement;
	if (theme === "light") {
		root.dataset.theme = "light";
	} else {
		delete root.dataset.theme;
	}

	const themeMeta = document.querySelector('meta[name="theme-color"]');
	if (themeMeta) {
		themeMeta.setAttribute(
			"content",
			theme === "light" ? "#eceff4" : "#15181c",
		);
	}

	const toggle = document.querySelector<HTMLButtonElement>(
		"[data-theme-toggle]",
	);
	if (toggle) {
		toggle.setAttribute("aria-pressed", theme === "light" ? "true" : "false");
		toggle.setAttribute(
			"aria-label",
			theme === "light" ? "Toggle dark mode" : "Toggle light mode",
		);
	}

	try {
		localStorage.setItem(THEME_STORAGE_KEY, theme);
	} catch {
		// Ignore storage restrictions.
	}
}

function initThemeToggle(): void {
	const toggle = document.querySelector<HTMLButtonElement>(
		"[data-theme-toggle]",
	);
	if (!toggle) return;

	const current =
		document.documentElement.dataset.theme === "light" ? "light" : "dark";
	toggle.setAttribute("aria-pressed", current === "light" ? "true" : "false");
	toggle.setAttribute(
		"aria-label",
		current === "light" ? "Toggle dark mode" : "Toggle light mode",
	);

	toggle.addEventListener("click", () => {
		const next =
			document.documentElement.dataset.theme === "light" ? "dark" : "light";
		setTheme(next);
	});
}

function initMobileMenu(): void {
	const btn = document.querySelector<HTMLButtonElement>("[data-menu-toggle]");
	const nav = document.getElementById("mobile-nav");
	if (!btn || !nav) return;

	const closeMenu = (): void => {
		nav.hidden = true;
		btn.setAttribute("aria-expanded", "false");
	};

	btn.addEventListener("click", () => {
		const open = nav.hidden;
		nav.hidden = !open;
		btn.setAttribute("aria-expanded", String(open));
	});

	for (const link of nav.querySelectorAll("a")) {
		link.addEventListener("click", closeMenu);
	}

	window
		.matchMedia("(min-width: 981px)")
		.addEventListener("change", (event) => {
			if (event.matches) closeMenu();
		});
}

function initCliBar(): void {
	const bar = document.querySelector("[data-cli-bar]");
	if (!bar) return;

	const cmdEl = bar.querySelector<HTMLElement>("[data-cli-command]");
	const copyBtn = bar.querySelector<HTMLButtonElement>(
		"[data-copy-target='hero-cli']",
	);
	const flagBtns = Array.from(
		bar.querySelectorAll<HTMLButtonElement>("[data-cli-flag]"),
	);
	if (!cmdEl || !copyBtn) return;

	for (const btn of flagBtns) {
		btn.addEventListener("click", () => {
			const flag = btn.dataset.cliFlag ?? "--react";
			const command = `bunx zyncbase init my-app ${flag}`;
			cmdEl.textContent = command;
			copyBtn.dataset.copyText = command;
			for (const other of flagBtns) {
				other.setAttribute("aria-pressed", other === btn ? "true" : "false");
			}
		});
	}
}

function initCopyButtons(): void {
	const buttons = document.querySelectorAll<HTMLButtonElement>(
		".copy-btn[data-copy-text]",
	);
	for (const btn of buttons) {
		let timer = 0;
		btn.addEventListener("click", async () => {
			const text = btn.dataset.copyText ?? "";
			if (!text) return;
			try {
				await navigator.clipboard.writeText(text);
				btn.textContent = "Copied";
				btn.dataset.copied = "true";
			} catch {
				btn.textContent = "Failed";
			}
			window.clearTimeout(timer);
			timer = window.setTimeout(() => {
				btn.textContent = "Copy";
				delete btn.dataset.copied;
			}, 1800);
		});
	}
}

function activateTab(
	tabs: HTMLButtonElement[],
	panels: HTMLElement[],
	targetId: string,
	focusTab: boolean,
): void {
	for (const tab of tabs) {
		const id = tab.dataset.tabTarget ?? tab.dataset.wireTab;
		const active = id === targetId;
		tab.setAttribute("aria-selected", active ? "true" : "false");
		tab.tabIndex = active ? 0 : -1;
		if (active && focusTab) tab.focus();
	}
	for (const panel of panels) {
		const id = panel.dataset.tabPanel ?? panel.dataset.wirePanel;
		panel.hidden = id !== targetId;
	}
}

function attachArrowNavigation(
	tabs: HTMLButtonElement[],
	select: (index: number) => void,
): void {
	for (const [index, tab] of tabs.entries()) {
		tab.addEventListener("keydown", (event) => {
			if (event.key !== "ArrowRight" && event.key !== "ArrowLeft") return;
			event.preventDefault();
			const delta = event.key === "ArrowRight" ? 1 : -1;
			const nextIndex = (index + delta + tabs.length) % tabs.length;
			select(nextIndex);
		});
	}
}

function initTabGroups(): void {
	const groups = document.querySelectorAll<HTMLElement>("[data-tab-group]");
	for (const group of groups) {
		const tabs = Array.from(
			group.querySelectorAll<HTMLButtonElement>("[data-tab-target]"),
		);
		const panelIds = new Set(
			tabs.map((tab) => tab.getAttribute("aria-controls")),
		);
		const panels = Array.from(panelIds)
			.map((id) => (id ? document.getElementById(id) : null))
			.filter((el): el is HTMLElement => el !== null);

		const selectByIndex = (idx: number, focusTab: boolean): void => {
			const target = tabs[idx]?.dataset.tabTarget;
			if (target) activateTab(tabs, panels, target, focusTab);
		};

		for (const [idx, tab] of tabs.entries()) {
			tab.addEventListener("click", () => selectByIndex(idx, false));
		}
		attachArrowNavigation(tabs, (idx) => selectByIndex(idx, true));
	}
}

function initWireInspector(): void {
	const root = document.querySelector<HTMLElement>("[data-wire-inspector]");
	if (!root) return;

	const tabs = Array.from(
		root.querySelectorAll<HTMLButtonElement>("[data-wire-tab]"),
	);
	const panels = Array.from(
		root.querySelectorAll<HTMLElement>("[data-wire-panel]"),
	);
	if (tabs.length === 0) return;

	let currentIndex = 0;
	let timer = 0;
	const stopAuto = (): void => {
		if (timer) {
			window.clearInterval(timer);
			timer = 0;
		}
	};

	const select = (idx: number, focusTab: boolean): void => {
		currentIndex = idx;
		const target = tabs[idx]?.dataset.wireTab;
		if (target) activateTab(tabs, panels, target, focusTab);
	};

	for (const [idx, tab] of tabs.entries()) {
		tab.addEventListener("click", () => {
			stopAuto();
			select(idx, false);
		});
		tab.addEventListener("focus", stopAuto);
	}
	attachArrowNavigation(tabs, (idx) => {
		stopAuto();
		select(idx, true);
	});

	root.addEventListener("pointerenter", stopAuto, { once: true });

	const prefersReduced = window.matchMedia(
		"(prefers-reduced-motion: reduce)",
	).matches;
	if (!prefersReduced) {
		timer = window.setInterval(() => {
			select((currentIndex + 1) % tabs.length, false);
		}, 5500);
	}
}

initThemeToggle();
initMobileMenu();
initCliBar();
initCopyButtons();
initTabGroups();
initWireInspector();
