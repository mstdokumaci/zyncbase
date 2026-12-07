// Stands in for the ZyncBase binary: records the config and environment it
// got to FAKE_SERVER_RECORD, then binds and logs like the server so the
// launcher's readiness checks pass. FAKE_SERVER_FAIL makes it log that
// message as an error and exit before binding, like a rejected config;
// FAKE_SERVER_HOLD_STDERR also leaves a descendant holding its stderr open.
import { spawn } from "node:child_process";
import { appendFileSync, readFileSync, writeFileSync } from "node:fs";
import { createServer } from "node:net";

function serve() {
	const configPath = process.argv[process.argv.indexOf("--config") + 1];
	const config = JSON.parse(readFileSync(configPath, "utf8"));
	const host = config.server?.host ?? "0.0.0.0";
	const server = createServer((socket) => socket.end());
	server.listen(config.server?.port ?? 3000, host, () => {
		writeFileSync(
			process.env.FAKE_SERVER_RECORD,
			JSON.stringify({ config, env: process.env }),
		);
		if (process.env.FAKE_SERVER_STARTS) {
			appendFileSync(process.env.FAKE_SERVER_STARTS, "start\n");
		}
		process.stderr.write(`Listening on ${host}:${server.address().port}\n`);
	});
}

const failure = process.env.FAKE_SERVER_FAIL;
if (failure) {
	if (process.env.FAKE_SERVER_HOLD_STDERR) {
		spawn("sleep", [process.env.FAKE_SERVER_HOLD_STDERR], {
			stdio: ["ignore", "ignore", "inherit"],
		}).unref();
	}
	// A pipe write can be asynchronous; exit only once the line is out.
	process.stderr.write(
		`${JSON.stringify({ level: "error", msg: failure })}\n`,
		() => process.exit(1),
	);
} else {
	serve();
}
process.on("SIGINT", () => process.exit(0));
