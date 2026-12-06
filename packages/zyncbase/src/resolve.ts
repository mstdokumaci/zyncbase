import { homedir } from "node:os";
import { join } from "node:path";

export const RELEASES_URL =
	"https://github.com/mstdokumaci/zyncbase/releases/download";

const muslLoaders: Partial<Record<string, string>> = {
	x64: "/lib/ld-musl-x86_64.so.1",
	arm64: "/lib/ld-musl-aarch64.so.1",
};

const glibcLoaders: Partial<Record<string, string[]>> = {
	x64: ["/lib64/ld-linux-x86-64.so.2", "/lib/ld-linux-x86-64.so.2"],
	arm64: ["/lib/ld-linux-aarch64.so.1", "/lib64/ld-linux-aarch64.so.1"],
};

export function muslLoaderPath(arch: string): string | null {
	return muslLoaders[arch] ?? null;
}

export function glibcLoaderPaths(arch: string): string[] {
	return glibcLoaders[arch] ?? [];
}

export function resolveAsset(platform: string, arch: string): string | null {
	if (platform === "darwin" && arch === "arm64") return "macos-aarch64";
	if (platform === "darwin" && arch === "x64") return "macos-x86_64";
	if (platform === "linux" && arch === "arm64") return "linux-aarch64";
	if (platform === "linux" && arch === "x64") return "linux-x86_64";
	return null;
}

export function assetFileName(suffix: string): string {
	return suffix.startsWith("macos")
		? `zyncbase-${suffix}.zip`
		: `zyncbase-${suffix}.tar.gz`;
}

export function assetUrl(base: string, suffix: string): string {
	return `${base.replace(/\/$/, "")}/${assetFileName(suffix)}`;
}

export function cacheRoot(
	platform: string,
	env: NodeJS.ProcessEnv,
	home = homedir(),
): string {
	if (env.ZYNCBASE_CACHE_DIR) return join(env.ZYNCBASE_CACHE_DIR, "zyncbase");
	const base = env.HOME || home;
	if (platform === "darwin") return join(base, "Library", "Caches", "zyncbase");
	return join(env.XDG_CACHE_HOME || join(base, ".cache"), "zyncbase");
}
