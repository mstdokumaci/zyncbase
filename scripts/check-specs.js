import { existsSync, readFileSync, readdirSync } from "node:fs";
import path from "node:path";

const root = process.cwd();
const specs = path.join(root, "specs");
const markdown = [];

function walk(dir) {
	for (const entry of readdirSync(dir, { withFileTypes: true })) {
		const file = path.join(dir, entry.name);
		if (entry.isDirectory()) walk(file);
		else if (entry.isFile() && file.endsWith(".md")) markdown.push(file);
	}
}

function anchorsFor(source) {
	const anchors = new Set();
	const counts = new Map();
	let fenceMarker = null;
	let fenceLength = 0;
	for (const line of source.split(/\r?\n/)) {
		const fence = line.match(/^ {0,3}(`{3,}|~{3,})(.*)$/);
		if (fence) {
			if (fenceMarker === null) {
				if (fence[1][0] === "`" && fence[2].includes("`")) continue;
				fenceMarker = fence[1][0];
				fenceLength = fence[1].length;
			} else if (
				fence[1][0] === fenceMarker &&
				fence[1].length >= fenceLength &&
				/^\s*$/.test(fence[2])
			) {
				fenceMarker = null;
				fenceLength = 0;
			}
			continue;
		}
		if (fenceMarker !== null) continue;

		const heading = line.match(/^#{1,6}\s+(.+?)\s*#*\s*$/)?.[1];
		if (!heading) continue;
		const title = heading
			.replace(/\[([^\]]+)\]\([^)]*\)/g, "$1")
			.replace(/<[^>]*>/g, "")
			.replace(/`([^`]+)`/g, "$1")
			.replace(/[!*_~]/g, "")
			.toLowerCase()
			.replace(/[^\p{L}\p{N}\s-]/gu, "")
			.trim()
			.replace(/\s/g, "-");
		let count = counts.get(title) ?? 0;
		let anchor = count === 0 ? title : `${title}-${count}`;
		while (anchors.has(anchor)) {
			count += 1;
			anchor = `${title}-${count}`;
		}
		counts.set(title, count + 1);
		anchors.add(anchor);
	}
	return anchors;
}

function selfCheck() {
	const sample =
		"# Intro\n\n## Hooks\n\n## Hooks\n\n## hooks-1\n\n```md\n## Hidden\n```\n\n~~~\n## Also Hidden\n~~~\n\n```js`bad\n## After invalid opener";
	const anchors = anchorsFor(sample);
	for (const anchor of ["intro", "hooks", "hooks-1", "hooks-1-1", "after-invalid-opener"]) {
		if (!anchors.has(anchor)) throw new Error(`Markdown anchor self-check failed: ${anchor}`);
	}
	for (const anchor of ["hidden", "also-hidden"]) {
		if (anchors.has(anchor)) throw new Error(`Code fence heading was counted: ${anchor}`);
	}
}

selfCheck();
walk(specs);
const anchorCache = new Map();
const errors = [];

for (const file of markdown) {
	const relative = path.relative(root, file);
	const source = readFileSync(file, "utf8");
	const inApi = relative.startsWith("specs/api-design/");
	const inPrinciples = relative === "specs/architecture/core-principles.md";
	const inAdrs = relative === "specs/architecture/adrs.md";

	if (inPrinciples && (/\]\(/.test(source) || /\bADR-\d{3}\b/.test(source))) {
		errors.push(`${relative}: core principles must not link out or mention ADRs`);
	}
	if (inAdrs && /\]\([^)]*implementation\//i.test(source)) {
		errors.push(`${relative}: ADRs must not link to implementation specs`);
	}
	if (inAdrs) {
		const sections = source.split(/(?=^## ADR-\d{3}:)/m);
		for (const section of sections) {
			const id = section.match(/^## ADR-(\d{3}):/m)?.[1];
			if (!id) continue;
			for (const [, referenced] of section.matchAll(/\bADR-(\d{3})\b/g)) {
				if (Number(referenced) > Number(id)) {
					errors.push(`${relative}: ADR-${id} refers forward to ADR-${referenced}`);
				}
			}
		}
	}

	const links = /!?\[[^\]]*\]\((?:<([^>]+)>|([^\s)]+))(?:\s+[^)]*)?\)/g;
	for (const match of source.matchAll(links)) {
		const target = match[1] ?? match[2];
		if (/^(?:[a-z][a-z\d+.-]*:|\/\/)/i.test(target)) {
			if (inApi) errors.push(`${relative}: API docs must use internal links (${target})`);
			continue;
		}
		const [rawPath, rawFragment] = target.split("#", 2);
		const targetPath = rawPath ? path.resolve(path.dirname(file), decodeURIComponent(rawPath)) : file;
		if (!existsSync(targetPath)) {
			errors.push(`${relative}: missing link target ${target}`);
			continue;
		}
		if (inApi && !targetPath.startsWith(path.join(specs, "api-design") + path.sep) && targetPath !== path.join(specs, "api-design")) {
			errors.push(`${relative}: API docs may link only within api-design (${target})`);
		}
		if (rawFragment && targetPath.endsWith(".md")) {
			let anchors = anchorCache.get(targetPath);
			if (!anchors) {
				anchors = anchorsFor(readFileSync(targetPath, "utf8"));
				anchorCache.set(targetPath, anchors);
			}
			const fragment = decodeURIComponent(rawFragment);
			if (!anchors.has(fragment)) errors.push(`${relative}: missing anchor ${target}`);
		}
	}
}

if (errors.length) {
	console.error(errors.join("\n"));
	process.exitCode = 1;
} else {
	console.log(`Checked ${markdown.length} spec files and their internal links.`);
}
