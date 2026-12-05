// A `--run` command: writes its pid and environment to argv[2]. With argv[3],
// it exits once that file exists; without it, it runs until it is stopped.
// SIGINT exits 130, as a process that handles Ctrl+C itself does.
import { existsSync, writeFileSync } from "node:fs";

const [, , out, waitFor] = process.argv;
process.on("SIGINT", () => process.exit(130));
writeFileSync(out, JSON.stringify({ pid: process.pid, env: process.env }));
setInterval(() => {
	if (waitFor && existsSync(waitFor)) process.exit(0);
}, 20);
