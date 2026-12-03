import { buildBrowser } from "./build";
import { startVersoServer } from "./server";

await buildBrowser();
const handle = await startVersoServer({
	reset: process.argv.includes("--reset"),
});
console.log(`Verso on ${handle.url}`);

let stopping: Promise<void> | undefined;
const shutdown = (): Promise<void> => {
	stopping ??= (async () => {
		try {
			await handle.stop();
			process.exit(0);
		} catch {
			process.exit(1);
		}
	})();
	return stopping;
};
process.on("SIGINT", () => void shutdown());
process.on("SIGTERM", () => void shutdown());
