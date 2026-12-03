import { buildBrowser } from "./build";
import { startQuorumServer } from "./server";

await buildBrowser();
const handle = await startQuorumServer({
	reset: process.argv.includes("--reset"),
});
console.log(`Quorum on http://localhost:${handle.port}`);

const shutdown = () => {
	void handle.stop().then(() => process.exit(0));
};
process.on("SIGINT", shutdown);
process.on("SIGTERM", shutdown);
