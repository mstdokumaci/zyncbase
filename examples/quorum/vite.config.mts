import react from "@vitejs/plugin-react";
import { defineConfig } from "vite";

// `zyncbase dev --run` provides these; the defaults match the example config.
const app = `http://127.0.0.1:${process.env.PORT ?? 8080}`;
const database = `ws://127.0.0.1:${process.env.ZYNCBASE_PORT ?? 3001}`;

function proxy() {
	return {
		// Regex keys: a plain "/session" would also proxy the app's session.ts.
		"^/session(\\?|$)": app,
		"^/ws(\\?|$)": { target: database, ws: true },
		"^/auth/": database.replace("ws:", "http:"),
	};
}

export default defineConfig({
	plugins: [react()],
	server: { proxy: proxy() },
	preview: { proxy: proxy() },
});
