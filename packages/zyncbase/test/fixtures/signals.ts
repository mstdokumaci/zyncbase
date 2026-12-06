// Starts three runtimes against an external server (argv[2] is the config),
// each with stopOnSignals, stops the first, then prints "ready" and waits for
// a signal. Prints "stopped <i>" as each runtime stops. With argv[3] "fail",
// the last runtime's stop fails.
import { startZyncBase } from "../../src/dev";

const [, , config, mode] = process.argv;
const runtimes = await Promise.all(
	[0, 1, 2].map(() =>
		startZyncBase({ config, databaseUrl: "ws://127.0.0.1:1/ws", env: false }),
	),
);
runtimes.forEach((runtime, i) => {
	// Asynchronous like a real database stop, so an early exit would cut it off.
	runtime.onStop(async () => {
		await Bun.sleep(50);
		console.log(`stopped ${i}`);
		if (mode === "fail" && i === 2) throw new Error("boom");
	});
	runtime.stopOnSignals();
});
await runtimes[0].stop();
console.log("ready");
setInterval(() => {}, 1_000);
