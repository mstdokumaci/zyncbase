import { buildBrowser } from "./build";
import { startQuorumServer } from "./server";

await buildBrowser();
const handle = await startQuorumServer({
	reset: process.argv.includes("--reset"),
});
console.log(`Quorum on ${handle.url}`);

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
