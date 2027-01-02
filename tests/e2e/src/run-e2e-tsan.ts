import { existsSync } from "node:fs";
import path from "node:path";

const symbolizer = "/usr/lib/llvm-18/bin/llvm-symbolizer";
const tsanOptions = [
	process.env.TSAN_OPTIONS,
	"halt_on_error=1:exitcode=66:second_deadlock_stack=1:history_size=7",
	existsSync(symbolizer) ? `external_symbolizer_path=${symbolizer}` : undefined,
]
	.filter(Boolean)
	.join(":");

const root = path.resolve(import.meta.dir, "../../..");
const prefix = path.join(root, ".zig-cache/tsan-e2e");
const bin = path.join(prefix, "bin", "zyncbase");

function run(command: string[], env: Record<string, string> = {}) {
	const result = Bun.spawnSync(command, {
		cwd: root,
		stdio: ["ignore", "inherit", "inherit"],
		env: { ...process.env, ...env },
	});
	if (result.exitCode !== 0) process.exit(result.exitCode ?? 1);
}

run(["bun", "run", "build:sdk"]);
run([
	"zig",
	"build",
	"-Doptimize=ReleaseSafe",
	"-Dsanitize=thread",
	"--prefix",
	prefix,
	"--summary",
	"all",
	"--error-style",
	"minimal",
]);
run(["bun", "test", path.join(root, "tests/e2e/src/e2e.test.ts")], {
	TSAN_OPTIONS: tsanOptions,
	ZYNCBASE_TEST_SANITIZER: "1",
	ZYNCBASE_TEST_SERVER_BIN: bin,
	ZYNCBASE_SERVER_BIN: bin,
});
