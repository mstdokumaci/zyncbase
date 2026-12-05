// A `--run` command: writes its environment to argv[2]. With argv[3], it exits
// once that file exists; without it, it runs until it is stopped.
import { existsSync, writeFileSync } from "node:fs";

const [, , out, waitFor] = process.argv;
writeFileSync(out, JSON.stringify(process.env));
setInterval(() => {
	if (waitFor && existsSync(waitFor)) process.exit(0);
}, 20);
