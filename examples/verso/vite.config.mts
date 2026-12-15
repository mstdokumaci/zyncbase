import { relative, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import solidPlugin from "@solidjs/vite-plugin";
import { defineConfig } from "vite";

const root = fileURLToPath(new URL(".", import.meta.url));

// `zyncbase dev --run` provides these; the defaults match the example config.
const app = `http://127.0.0.1:${process.env.PORT ?? 8080}`;
const database = `ws://127.0.0.1:${process.env.ZYNCBASE_PORT ?? 3001}`;

// Runtime data lives under the root; never serve it to the browser.
const dataDir = process.env.ZYNCBASE_DATA_DIR ?? resolve(root, "data");
const relativeData = relative(root, resolve(dataDir)).replaceAll("\\", "/");

/** Escapes glob metacharacters so a path matches literally. */
function globLiteral(value: string): string {
	return value.replace(/[\\*?[\]{}()!+@|]/g, "\\$&");
}

/** Vite's defaults, plus this app's data directory. */
function denyList(): string[] {
	const deny = ["**/.env", "**/.env.*", "**/*.{crt,pem}", "**/.git/**"];
	// Matches both root-relative and absolute paths: an outside data dir has
	// no root-relative form.
	const tail = relativeData.replace(/^(\.\.\/)+/, "").replace(/^\//, "");
	if (tail.length > 0) deny.push(`**/${globLiteral(tail)}/**`);
	return deny;
}

function proxy() {
	return {
		// Regex keys: a plain "/session" would also proxy the app's session.ts.
		"^/session(\\?|$)": app,
		"^/ws(\\?|$)": { target: database, ws: true },
		"^/auth/": database.replace("ws:", "http:"),
	};
}

export default defineConfig({
	plugins: [solidPlugin()],
	server: {
		// Fixed so ORIGINS (5173) always matches the page the browser loads.
		port: 5173,
		strictPort: true,
		fs: { deny: denyList() },
		proxy: proxy(),
	},
	preview: {
		port: 4173,
		strictPort: true,
		proxy: proxy(),
	},
});
