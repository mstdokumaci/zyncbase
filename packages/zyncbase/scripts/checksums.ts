import { createHash } from "node:crypto";
import { readFileSync, writeFileSync } from "node:fs";
import { join, resolve } from "node:path";
import { assetFileName } from "../src/resolve";

const dir = resolve(process.argv[2] ?? ".");
const out = join(import.meta.dir, "..", "checksums.json");
const suffixes = [
	"macos-aarch64",
	"macos-x86_64",
	"linux-aarch64",
	"linux-x86_64",
];

const checksums: Record<string, string> = {};
for (const suffix of suffixes) {
	checksums[suffix] = createHash("sha256")
		.update(readFileSync(join(dir, assetFileName(suffix))))
		.digest("hex");
}

writeFileSync(out, `${JSON.stringify(checksums, null, "\t")}\n`);
console.log(`wrote ${out}`);
