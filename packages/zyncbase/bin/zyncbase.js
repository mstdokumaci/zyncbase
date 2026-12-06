#!/usr/bin/env node
import { spawn } from "node:child_process";
import { releaseBinary } from "../lib/binary.js";

function run(binary) {
	// Own process group: terminal signals reach only this process, which
	// forwards exactly one. The server force-exits on a second signal.
	const child = spawn(binary, process.argv.slice(2), {
		stdio: "inherit",
		detached: process.platform !== "win32",
	});
	for (const [from, to] of [
		["SIGINT", "SIGINT"],
		["SIGTERM", "SIGTERM"],
		["SIGHUP", "SIGTERM"],
	]) {
		process.on(from, () => child.kill(to));
	}
	child.on("error", (err) => {
		console.error(`zyncbase: failed to start ${binary}: ${err.message}`);
		process.exit(1);
	});
	child.on("exit", (code) => process.exit(code ?? 1));
}

async function resolveBinary() {
	if (process.env.ZYNCBASE_BINARY) return process.env.ZYNCBASE_BINARY;
	try {
		return await releaseBinary();
	} catch (error) {
		console.error(`zyncbase: ${error.message}`);
		process.exit(1);
	}
}

const command = process.argv[2];
if (command === "dev") {
	const { runDevCli } = await import("../lib/dev.js");
	try {
		// `zyncbase dev` finds the binary the way `startZyncBase` does.
		await runDevCli(process.argv.slice(3));
	} catch (error) {
		console.error(
			`zyncbase dev: ${error instanceof Error ? error.message : String(error)}`,
		);
		process.exitCode = 1;
	}
} else {
	run(await resolveBinary());
}
