import { createHash } from "node:crypto";
import { readFileSync, writeFileSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const dir = resolve(process.argv[2] ?? ".");
const out = join(
	dirname(fileURLToPath(import.meta.url)),
	"..",
	"checksums.json",
);
const suffixes = [
	"macos-aarch64",
	"macos-x86_64",
	"linux-aarch64",
	"linux-x86_64",
];

const checksums = {};
for (const suffix of suffixes) {
	const name = suffix.startsWith("macos")
		? `zyncbase-${suffix}.zip`
		: `zyncbase-${suffix}.tar.gz`;
	checksums[suffix] = createHash("sha256")
		.update(readFileSync(join(dir, name)))
		.digest("hex");
}

writeFileSync(out, `${JSON.stringify(checksums, null, "\t")}\n`);
console.log(`wrote ${out}`);
