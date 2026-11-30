import { expect, test } from "bun:test";
import {
	assetFileName,
	assetUrl,
	cacheRoot,
	glibcLoaderPaths,
	muslLoaderPath,
	resolveAsset,
} from "../lib/resolve.js";

test("maps supported platforms to release suffixes", () => {
	expect(resolveAsset("darwin", "arm64")).toBe("macos-aarch64");
	expect(resolveAsset("darwin", "x64")).toBe("macos-x86_64");
	expect(resolveAsset("linux", "arm64")).toBe("linux-aarch64");
	expect(resolveAsset("linux", "x64")).toBe("linux-x86_64");
	expect(resolveAsset("win32", "x64")).toBe(null);
	expect(resolveAsset("darwin", "ia32")).toBe(null);
});

test("builds asset names and urls", () => {
	expect(assetFileName("macos-aarch64")).toBe("zyncbase-macos-aarch64.zip");
	expect(assetFileName("linux-x86_64")).toBe("zyncbase-linux-x86_64.tar.gz");
	expect(assetUrl("https://example.test/v0.3.0/", "linux-x86_64")).toBe(
		"https://example.test/v0.3.0/zyncbase-linux-x86_64.tar.gz",
	);
});

test("resolves the cache directory", () => {
	expect(cacheRoot("darwin", { HOME: "/h" })).toBe(
		"/h/Library/Caches/zyncbase",
	);
	expect(cacheRoot("linux", { HOME: "/h", XDG_CACHE_HOME: "/x" })).toBe(
		"/x/zyncbase",
	);
	expect(cacheRoot("linux", { HOME: "/h", ZYNCBASE_CACHE_DIR: "/c" })).toBe(
		"/c/zyncbase",
	);
	expect(cacheRoot("darwin", {}, "/h2")).toBe("/h2/Library/Caches/zyncbase");
	expect(cacheRoot("linux", {}, "/h2")).toBe("/h2/.cache/zyncbase");
});

test("maps arch to the musl loader path", () => {
	expect(muslLoaderPath("x64")).toBe("/lib/ld-musl-x86_64.so.1");
	expect(muslLoaderPath("arm64")).toBe("/lib/ld-musl-aarch64.so.1");
	expect(muslLoaderPath("ia32")).toBe(null);
});

test("lists the glibc loader paths", () => {
	expect(glibcLoaderPaths("x64")).toContain("/lib64/ld-linux-x86-64.so.2");
	expect(glibcLoaderPaths("arm64")).toContain("/lib/ld-linux-aarch64.so.1");
	expect(glibcLoaderPaths("ia32")).toEqual([]);
});
