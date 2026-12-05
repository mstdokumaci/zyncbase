// Stands in for the ZyncBase binary: records how it was started, then binds
// and logs like the server so the launcher's readiness checks pass.
import { readFileSync, writeFileSync } from "node:fs";
import { createServer } from "node:net";
import { join } from "node:path";

const configPath = process.argv[process.argv.indexOf("--config") + 1];
const config = JSON.parse(readFileSync(configPath, "utf8"));
const host = config.server?.host ?? "0.0.0.0";
const server = createServer((socket) => socket.end());
server.listen(config.server?.port ?? 3000, host, () => {
	writeFileSync(
		join(process.cwd(), "fake-server.json"),
		JSON.stringify({ cwd: process.cwd(), config, env: process.env }),
	);
	process.stderr.write(`Listening on ${host}:${server.address().port}\n`);
});
process.on("SIGINT", () => process.exit(0));
