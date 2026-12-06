import { readFileSync } from "node:fs";
import { isSemver } from "./version.ts";

const packages = [
	["sdk/typescript/client/package.json", "@zyncbase/client"],
	["sdk/typescript/backend/package.json", "@zyncbase/backend"],
	["sdk/typescript/testing/package.json", "@zyncbase/testing"],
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

for (const entry of loaded) {
	if (typeof entry.json.version !== "string" || !isSemver(entry.json.version)) {
		fail(`${entry.path} has invalid version ${String(entry.json.version)}`);
	}
}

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
	if (!isSemver(expected)) {
		fail(`tag ${tag} is not a valid SemVer version`);
	} else if (version !== expected) {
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

const testing = loaded.find((entry) => entry.name === "@zyncbase/testing");
for (const name of ["@zyncbase/backend", "@zyncbase/client", "zyncbase"]) {
	const range = testing?.json.peerDependencies?.[name];
	if (range !== `^${version}`) {
		fail(
			`@zyncbase/testing peer ${name} is ${range ?? "missing"}; expected ^${version}`,
		);
	}
}

if (process.exitCode !== 1) {
	console.log(
		`release-check: ${loaded.map((entry) => entry.name).join(", ")} at ${version}`,
	);
}
