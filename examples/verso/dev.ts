import { buildBrowser } from "./build";
import { startVersoServer } from "./server";

await buildBrowser();
const handle = await startVersoServer({
	reset: process.argv.includes("--reset"),
});
console.log(`Verso on http://localhost:${handle.port}`);

const shutdown = () => {
	void handle.stop().then(() => process.exit(0));
};
process.on("SIGINT", shutdown);
process.on("SIGTERM", shutdown);
