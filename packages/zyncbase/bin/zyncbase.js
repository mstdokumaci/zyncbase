#!/usr/bin/env node
import { execFileSync, spawn } from "node:child_process";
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
import { dirname, join, resolve } from "node:path";
import {
	assetFileName,
	assetUrl,
	cacheRoot,
	glibcLoaderPaths,
	muslLoaderPath,
	RELEASES_URL,
	resolveAsset,
} from "../lib/resolve.js";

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
	const version = readJson(new URL("../package.json", import.meta.url)).version;
	const suffix = resolveAsset(process.platform, process.arch);

	if (!suffix) {
		console.error(
			`zyncbase: no binary for ${process.platform}/${process.arch} (macOS and Linux only)`,
		);
		process.exit(1);
	}

	let binary = process.env.ZYNCBASE_BINARY;
	if (!binary) {
		// Releases are glibc builds. Reject only musl-only hosts: a glibc host may
		// also carry musl for cross-compiling, and the release still runs there.
		if (process.platform === "linux") {
			const musl = muslLoaderPath(process.arch);
			const glibc = glibcLoaderPaths(process.arch);
			if (musl && existsSync(musl) && !glibc.some((path) => existsSync(path))) {
				console.error(
					"zyncbase: musl/Alpine is not supported (releases are glibc builds); build from source instead",
				);
				process.exit(1);
			}
		}
		const base =
			process.env.ZYNCBASE_RELEASE_BASE_URL || `${RELEASES_URL}/v${version}`;
		try {
			binary = await install(suffix, version, base);
		} catch (err) {
			console.error(`zyncbase: install failed: ${err.message}`);
			console.error(
				`zyncbase: download it manually from ${RELEASES_URL}/v${version}`,
			);
			process.exit(1);
		}
	}
	return binary;
}

function resolveDevBinary() {
	const configured =
		process.env.ZYNCBASE_SERVER_BIN || process.env.ZYNCBASE_BINARY;
	if (configured) return configured;
	const repoBinary = resolve("zig-out/bin/zyncbase");
	if (existsSync(repoBinary)) return repoBinary;
	return undefined;
}

const command = process.argv[2];
if (command === "dev") {
	const args = process.argv.slice(3);
	const { runDevCli } = await import("../lib/dev.js");
	try {
		if (args[0] === "--help" || args[0] === "-h") {
			await runDevCli(args);
		} else {
			const binary = resolveDevBinary() ?? (await resolveBinary());
			await runDevCli(args, { serverBin: binary });
		}
	} catch (error) {
		console.error(
			`zyncbase dev: ${error instanceof Error ? error.message : String(error)}`,
		);
		process.exitCode = 1;
	}
} else {
	const binary = await resolveBinary();
	run(binary);
}
