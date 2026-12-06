import { spawnSync } from "node:child_process";
import { readFileSync, writeFileSync } from "node:fs";
import { isSemver } from "./version.ts";

const version = process.argv[2];
if (!version || !isSemver(version)) {
	console.error("Usage: bun run release:bump <semver>");
	process.exit(1);
}

const files = [
	"sdk/typescript/client/package.json",
	"sdk/typescript/backend/package.json",
	"sdk/typescript/testing/package.json",
	"packages/zyncbase/package.json",
];

function update(path, mutate) {
	const json = JSON.parse(readFileSync(path, "utf8"));
	mutate(json);
	writeFileSync(path, `${JSON.stringify(json, null, "\t")}\n`);
	console.log(`${path}: ${version}`);
}

for (const path of files) {
	update(path, (json) => {
		json.version = version;
		if (path === "sdk/typescript/backend/package.json") {
			json.peerDependencies = json.peerDependencies ?? {};
			json.peerDependencies["@zyncbase/client"] = `^${version}`;
		}
		if (path === "sdk/typescript/testing/package.json") {
			json.peerDependencies = json.peerDependencies ?? {};
			for (const name of [
				"@zyncbase/backend",
				"@zyncbase/client",
				"zyncbase",
			]) {
				json.peerDependencies[name] = `^${version}`;
			}
		}
	});
}

console.log(`Bumped all packages to ${version}.`);

const install = spawnSync("bun", ["install", "--lockfile-only"], {
	stdio: "inherit",
});
process.exit(install.status ?? 1);
