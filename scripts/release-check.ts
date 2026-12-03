import { readFileSync } from "node:fs";

const packages = [
	["sdk/typescript/client/package.json", "@zyncbase/client"],
	["sdk/typescript/backend/package.json", "@zyncbase/backend"],
	["packages/zyncbase/package.json", "zyncbase"],
];

function fail(message) {
	console.error(`release-check: ${message}`);
	process.exitCode = 1;
}

const loaded = packages.map(([path, name]) => {
	const json = JSON.parse(readFileSync(path, "utf8"));
	return { path, name, json };
});

const versions = new Set(loaded.map((entry) => entry.json.version));
if (versions.size !== 1) {
	fail(
		`package versions differ: ${loaded
			.map((entry) => `${entry.name}@${entry.json.version}`)
			.join(", ")}`,
	);
}

const version = loaded[0]?.json.version;
if (typeof version !== "string" || version.length === 0) {
	fail("could not read a package version");
}

const tagIndex = process.argv.indexOf("--tag");
const tag = tagIndex >= 0 ? process.argv[tagIndex + 1] : undefined;
if (tag !== undefined) {
	const expected = tag.startsWith("v") ? tag.slice(1) : tag;
	if (version !== expected) {
		fail(`tag ${tag} does not match package version ${version}`);
	}
}

const backend = loaded.find((entry) => entry.name === "@zyncbase/backend");
const peer = backend?.json.peerDependencies?.["@zyncbase/client"];
if (peer !== `^${version}`) {
	fail(
		`@zyncbase/backend peer @zyncbase/client is ${peer ?? "missing"}; expected ^${version}`,
	);
}

if (process.exitCode !== 1) {
	console.log(
		`release-check: ${loaded.map((entry) => entry.name).join(", ")} at ${version}`,
	);
}
