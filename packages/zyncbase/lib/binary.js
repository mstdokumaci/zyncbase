import { execFileSync } from "node:child_process";
import { createHash } from "node:crypto";
import {
	chmodSync,
	existsSync,
	mkdirSync,
	mkdtempSync,
	readFileSync,
	renameSync,
	rmSync,
	writeFileSync,
} from "node:fs";
import { dirname, join } from "node:path";
import {
	assetFileName,
	assetUrl,
	cacheRoot,
	glibcLoaderPaths,
	muslLoaderPath,
	RELEASES_URL,
	resolveAsset,
} from "./resolve.js";

function readJson(url) {
	return JSON.parse(readFileSync(url, "utf8"));
}

async function download(url) {
	const res = await fetch(url, { signal: AbortSignal.timeout(120_000) });
	if (!res.ok) {
		throw new Error(`download failed: HTTP ${res.status} for ${url}`);
	}
	return Buffer.from(await res.arrayBuffer());
}

function extract(archivePath, dir) {
	if (archivePath.endsWith(".zip")) {
		execFileSync("unzip", ["-q", "-o", archivePath, "-d", dir]);
	} else {
		execFileSync("tar", ["-xzf", archivePath, "-C", dir]);
	}
}

async function install(suffix, version, base) {
	const binary = join(
		cacheRoot(process.platform, process.env),
		`v${version}`,
		suffix,
		"zyncbase",
	);
	if (existsSync(binary)) return binary;
	const expected = readJson(new URL("../checksums.json", import.meta.url))[
		suffix
	];
	if (!expected) {
		throw new Error(`zyncbase@${version} has no checksum for ${suffix}`);
	}
	const url = assetUrl(base, suffix);
	console.error(`zyncbase: installing v${version} (${suffix})...`);
	const archive = await download(url);
	const actual = createHash("sha256").update(archive).digest("hex");
	if (actual !== expected) {
		throw new Error(
			`checksum mismatch for ${url}: expected ${expected}, got ${actual}`,
		);
	}
	mkdirSync(dirname(binary), { recursive: true });
	const work = mkdtempSync(join(dirname(binary), ".install-"));
	try {
		const archivePath = join(work, assetFileName(suffix));
		writeFileSync(archivePath, archive);
		extract(archivePath, work);
		const extracted = join(work, `zyncbase-${suffix}`);
		chmodSync(extracted, 0o755);
		renameSync(extracted, binary);
	} finally {
		rmSync(work, { recursive: true, force: true });
	}
	return binary;
}

/**
 * The release binary for this package's version: from the cache, or
 * downloaded and checked against `checksums.json` on first use.
 */
export async function releaseBinary() {
	const version = readJson(new URL("../package.json", import.meta.url)).version;
	const suffix = resolveAsset(process.platform, process.arch);
	if (!suffix) {
		throw new Error(
			`no binary for ${process.platform}/${process.arch} (macOS and Linux only)`,
		);
	}
	// Releases are glibc builds. Reject only musl-only hosts: a glibc host may
	// also carry musl for cross-compiling, and the release still runs there.
	if (process.platform === "linux") {
		const musl = muslLoaderPath(process.arch);
		const glibc = glibcLoaderPaths(process.arch);
		if (musl && existsSync(musl) && !glibc.some((path) => existsSync(path))) {
			throw new Error(
				"musl/Alpine is not supported (releases are glibc builds); build from source instead",
			);
		}
	}
	const base =
		process.env.ZYNCBASE_RELEASE_BASE_URL || `${RELEASES_URL}/v${version}`;
	try {
		return await install(suffix, version, base);
	} catch (error) {
		throw new Error(
			`install failed: ${error.message}; download it manually from ${RELEASES_URL}/v${version}`,
		);
	}
}
