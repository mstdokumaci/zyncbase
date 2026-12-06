// Stands in for the ZyncBase binary: records the config and environment it
// got to FAKE_SERVER_RECORD, then binds and logs like the server so the
// launcher's readiness checks pass. FAKE_SERVER_FAIL makes it log that
// message as an error and exit before binding, like a rejected config.
import { readFileSync, writeFileSync } from "node:fs";
import { createServer } from "node:net";

if (process.env.FAKE_SERVER_FAIL) {
	process.stderr.write(
		`${JSON.stringify({ level: "error", msg: process.env.FAKE_SERVER_FAIL })}\n`,
	);
	process.exit(1);
}
const configPath = process.argv[process.argv.indexOf("--config") + 1];
const config = JSON.parse(readFileSync(configPath, "utf8"));
const host = config.server?.host ?? "0.0.0.0";
const server = createServer((socket) => socket.end());
server.listen(config.server?.port ?? 3000, host, () => {
	writeFileSync(
		process.env.FAKE_SERVER_RECORD,
		JSON.stringify({ config, env: process.env }),
	);
	process.stderr.write(`Listening on ${host}:${server.address().port}\n`);
});
process.on("SIGINT", () => process.exit(0));
