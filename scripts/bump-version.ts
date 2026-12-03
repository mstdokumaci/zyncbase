import { readFileSync, writeFileSync } from "node:fs";

const version = process.argv[2];
if (!version || !/^\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?$/.test(version)) {
	console.error("Usage: bun run release:bump <major.minor.patch>");
	process.exit(1);
}

const files = [
	"sdk/typescript/client/package.json",
	"sdk/typescript/backend/package.json",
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
	});
}

console.log(`Bumped all packages to ${version}.`);
