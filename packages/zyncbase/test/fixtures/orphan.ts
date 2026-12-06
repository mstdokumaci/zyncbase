// A `--run` command that exits and leaves a child running: starts
// record-env.ts with argv[2], then exits once the child has written it.
import { spawn } from "node:child_process";
import { existsSync } from "node:fs";
import { fileURLToPath } from "node:url";

const [, , out] = process.argv;
const recorder = fileURLToPath(new URL("./record-env.ts", import.meta.url));
spawn(process.execPath, [recorder, out], { stdio: "ignore" });
setInterval(() => {
	if (existsSync(out)) process.exit(0);
}, 20);
