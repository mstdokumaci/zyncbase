import { buildBrowser } from "./build";
import { startVersoServer } from "./server";

await buildBrowser();
const handle = await startVersoServer({
	overrides: { reset: process.argv.includes("--reset") },
});
console.log(`Verso on ${handle.url}`);
handle.stopOnSignals();
