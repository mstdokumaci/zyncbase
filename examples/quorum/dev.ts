import { buildBrowser } from "./build";
import { startQuorumServer } from "./server";

await buildBrowser();
const handle = await startQuorumServer({
	overrides: { reset: process.argv.includes("--reset") },
});
console.log(`Quorum on ${handle.url}`);
handle.stopOnSignals();
