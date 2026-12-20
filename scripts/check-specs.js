import { existsSync, readFileSync, readdirSync } from "node:fs";
import path from "node:path";
import { API, ScriptKind } from "typescript/async";
import {
	isGetAccessorDeclaration,
	isIdentifier,
	isNumericLiteral,
	isObjectLiteralExpression,
	isSetAccessorDeclaration,
	isStringLiteral,
} from "typescript/ast";

const root = process.cwd();
const specsDir = path.join(root, "specs");
const docsDir = path.join(root, "docs");
const DOCS_ORIGIN = "https://docs.zyncbase.dev";
const PUBLIC_READMES = [
	"README.md",
	"packages/zyncbase/README.md",
	"sdk/typescript/client/README.md",
	"sdk/typescript/backend/README.md",
	"sdk/typescript/testing/README.md",
];
const FRONTMATTER_RE = /^---\r?\n([\s\S]*?)\r?\n---(?:\r?\n|$)/;
const HARDCODED_DOCS_URL_RE =
	/^https?:\/\/(?:docs\.zyncbase\.dev(?:\/|$)|github\.com\/mstdokumaci\/zyncbase\/(?:blob|tree)\/[^/]+\/(?:docs|specs)(?:\/|$))/i;

function walkMarkdown(dir, out = []) {
	if (!existsSync(dir)) return out;
	for (const entry of readdirSync(dir, { withFileTypes: true })) {
		const file = path.join(dir, entry.name);
		if (entry.isDirectory()) walkMarkdown(file, out);
		else if (entry.isFile() && file.endsWith(".md")) out.push(file);
	}
	return out;
}

function stripFrontmatter(source) {
	return source.replace(FRONTMATTER_RE, "");
}

function parseFrontmatter(source) {
	const match = source.match(FRONTMATTER_RE);
	if (!match) return null;
	let parsed;
	try {
		parsed = Bun.YAML.parse(match[1]);
	} catch {
		return null;
	}
	if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) {
		return null;
	}
	return parsed;
}

function headingSlug(heading) {
	return heading
		.replace(/\[([^\]]+)\]\([^)]*\)/g, "$1")
		.replace(/<[^>]*>/g, "")
		.replace(/`([^`]+)`/g, "$1")
		.replace(/[!*_~]/g, "")
		.toLowerCase()
		.replace(/[^\p{L}\p{N}\s-]/gu, "")
		.trim()
		.replace(/\s/g, "-");
}

function anchorsFor(source) {
	const anchors = new Set();
	const counts = new Map();
	let fenceMarker = null;
	let fenceLength = 0;
	for (const line of stripFrontmatter(source).split(/\r?\n/)) {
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
		const title = headingSlug(heading);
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

function fenceScan(source, visit) {
	const lines = stripFrontmatter(source).split(/\r?\n/);
	const offset = source.split(/\r?\n/).length - lines.length;
	let fenceMarker = null;
	let fenceLength = 0;
	lines.forEach((line, index) => {
		const fence = line.match(/^ {0,3}(`{3,}|~{3,})(.*)$/);
		if (fence) {
			if (fenceMarker === null) {
				if (fence[1][0] !== "`" || !fence[2].includes("`")) {
					fenceMarker = fence[1][0];
					fenceLength = fence[1].length;
					return;
				}
			} else if (
				fence[1][0] === fenceMarker &&
				fence[1].length >= fenceLength &&
				/^\s*$/.test(fence[2])
			) {
				fenceMarker = null;
				fenceLength = 0;
				return;
			}
		}
		visit(line, fenceMarker !== null, offset + index + 1);
	});
}

function stripFencedCode(source) {
	const kept = [];
	fenceScan(source, (line, inFence) => {
		if (!inFence) kept.push(line);
	});
	return kept.join("\n");
}

function checkMarkdownIndent(file, errors) {
	const relative = path.relative(root, file);
	fenceScan(readFileSync(file, "utf8"), (line, inFence, lineNumber) => {
		if (inFence && /^[ \t]*\t/.test(line)) {
			errors.push(
				`${relative}:${lineNumber}: tab-indented code in a fenced block; use 2 spaces`,
			);
		}
	});
}

// Duplicate keys in one object literal silently overwrite earlier values in
// JS/TS, so a doc snippet showing them teaches code that does not do what the
// prose says. Parse each typescript/ts fence and flag repeats per literal.
async function findDuplicateKeys(api, code) {
	const variants = [code];
	if (code.trimStart().startsWith("{")) {
		variants.push(`const __doc_example = (${code});`);
	}
	const found = new Map();
	for (const variant of variants) {
		const retained = await api.createSourceFile("/example.ts", variant, {
			scriptKind: ScriptKind.TS,
		});
		try {
			const sourceFile = retained.sourceFile;
			const visit = (node) => {
				if (isObjectLiteralExpression(node)) {
					// Track member kinds per name: one getter plus one setter is a
					// valid pair, but any other repeat (data/data, get/get,
					// set/set, or data mixed with an accessor) overwrites.
					const seen = new Map();
					for (const property of node.properties) {
						const name = property.name;
						if (
							!name ||
							!(
								isIdentifier(name) ||
								isStringLiteral(name) ||
								isNumericLiteral(name)
							)
						) {
							continue;
						}
						const kind = isGetAccessorDeclaration(property)
							? "get"
							: isSetAccessorDeclaration(property)
								? "set"
								: "data";
						const kinds = seen.get(name.text);
						if (
							kinds &&
							(kind === "data" || kinds.has("data") || kinds.has(kind))
						) {
							const line =
								sourceFile.getLineAndCharacterOfPosition(
									property.getStart(sourceFile),
								).line + 1;
							found.set(`${name.text}@${line}`, {
								key: name.text,
								line,
							});
						} else if (kinds) {
							kinds.add(kind);
						} else {
							seen.set(name.text, new Set([kind]));
						}
					}
				}
				node.forEachChild(visit);
			};
			visit(sourceFile);
		} finally {
			await retained.dispose();
		}
	}
	return [...found.values()];
}

async function checkDuplicateKeys(api, file, errors) {
	const relative = path.relative(root, file);
	const lines = readFileSync(file, "utf8").split(/\r?\n/);
	let block = null;
	for (let index = 0; index < lines.length; index++) {
		const line = lines[index];
		if (block === null) {
			if (/^```(?:typescript|ts)\s*$/.test(line)) {
				block = { start: index + 2, text: [] };
			}
			continue;
		}
		if (/^```+\s*$/.test(line)) {
			for (const hit of await findDuplicateKeys(api, block.text.join("\n"))) {
				errors.push(
					`${relative}:${block.start + hit.line - 1}: duplicate key "${hit.key}" in one object literal in a typescript block; the later value silently overwrites the earlier one`,
				);
			}
			block = null;
			continue;
		}
		block.text.push(line);
	}
}

function isInside(parentDir, targetPath) {
	return (
		targetPath === parentDir || targetPath.startsWith(parentDir + path.sep)
	);
}

function validateAdrRules(relative, source, errors) {
	if (
		relative === "specs/architecture/core-principles.md" &&
		(/\]\(/.test(source) || /\bADR-\d{3}\b/.test(source))
	) {
		errors.push(`${relative}: core principles must not link out or mention ADRs`);
	}
	if (
		relative === "specs/architecture/adrs.md" &&
		/\]\([^)]*implementation\//i.test(source)
	) {
		errors.push(`${relative}: ADRs must not link to implementation specs`);
	}
	if (relative !== "specs/architecture/adrs.md") return;
	for (const section of source.split(/(?=^## ADR-\d{3}:)/m)) {
		const id = section.match(/^## ADR-(\d{3}):/m)?.[1];
		if (!id) continue;
		for (const [, referenced] of section.matchAll(/\bADR-(\d{3})\b/g)) {
			if (Number(referenced) > Number(id)) {
				errors.push(
					`${relative}: ADR-${id} refers forward to ADR-${referenced}`,
				);
			}
		}
	}
}

function validateNav(docFiles, errors) {
	const navPath = path.join(docsDir, "nav.json");
	if (!existsSync(navPath)) {
		errors.push("docs/nav.json: missing navigation manifest");
		return;
	}
	let parsed;
	try {
		parsed = JSON.parse(readFileSync(navPath, "utf8"));
	} catch (error) {
		errors.push(`docs/nav.json: invalid JSON (${error.message})`);
		return;
	}
	if (!parsed || !Array.isArray(parsed.sections)) {
		errors.push("docs/nav.json: expected root { sections: [...] }");
		return;
	}
	const seen = new Set();
	const navItems = new Set();
	for (const section of parsed.sections) {
		if (!section || typeof section.title !== "string" || !Array.isArray(section.items)) {
			errors.push("docs/nav.json: every section requires title and items array");
			continue;
		}
		for (const item of section.items) {
			if (typeof item !== "string" || !item.endsWith(".md")) {
				errors.push(`docs/nav.json: invalid item ${String(item)}`);
				continue;
			}
			const resolved = path.resolve(docsDir, item);
			if (!isInside(docsDir, resolved) || !existsSync(resolved)) {
				errors.push(`docs/nav.json: missing target ${item}`);
				continue;
			}
			if (seen.has(resolved)) {
				errors.push(`docs/nav.json: duplicate entry ${item}`);
				continue;
			}
			seen.add(resolved);
			navItems.add(item);
		}
	}
	for (const file of docFiles) {
		if (!seen.has(file)) {
			errors.push(`docs/nav.json: orphaned doc ${path.relative(docsDir, file)}`);
		}
	}
	return navItems;
}

function getAnchors(targetPath, anchorCache) {
	let anchors = anchorCache.get(targetPath);
	if (!anchors) {
		anchors = anchorsFor(readFileSync(targetPath, "utf8"));
		anchorCache.set(targetPath, anchors);
	}
	return anchors;
}

function validatePublicDocsTarget(relative, rawUrl, navItems, anchorCache, errors) {
	let parsed;
	try {
		parsed = new URL(rawUrl);
	} catch {
		return;
	}
	if (parsed.origin !== DOCS_ORIGIN) return;

	if (parsed.pathname === "/llms.txt") return;

	if (parsed.pathname.endsWith(".md")) {
		const docRel = parsed.pathname.slice(1);
		if (!navItems.has(docRel)) {
			errors.push(`${relative}: unknown docs.zyncbase.dev mirror ${rawUrl}`);
		}
		return;
	}

	if (!parsed.pathname.endsWith("/")) {
		errors.push(`${relative}: docs.zyncbase.dev URL must end with "/" (${rawUrl})`);
		return;
	}

	const docRel =
		parsed.pathname === "/" ? "index.md" : `${parsed.pathname.slice(1, -1)}.md`;
	if (!navItems.has(docRel)) {
		errors.push(`${relative}: unknown docs.zyncbase.dev page ${rawUrl}`);
		return;
	}

	if (parsed.hash) {
		let fragment;
		try {
			fragment = decodeURIComponent(parsed.hash.slice(1));
		} catch {
			errors.push(`${relative}: malformed fragment in ${rawUrl}`);
			return;
		}
		const targetPath = path.join(docsDir, docRel);
		if (!getAnchors(targetPath, anchorCache).has(fragment)) {
			errors.push(`${relative}: missing anchor in ${rawUrl}`);
		}
	}
}

function checkPublicDocsUrls(navItems, anchorCache, errors) {
	const mdLinks = /!?\[[^\]]*\]\((?:<([^>]+)>|([^\s)]+))(?:\s+[^)]*)?\)/g;
	const htmlHrefs = /<a\b[^>]*\bhref=(?:"([^"]*)"|'([^']*)')/gi;

	for (const relative of PUBLIC_READMES) {
		const file = path.join(root, relative);
		if (!existsSync(file)) {
			errors.push(`Missing public README: ${relative}`);
			continue;
		}
		const linkSource = stripFencedCode(readFileSync(file, "utf8"));
		const targets = [];
		for (const match of linkSource.matchAll(mdLinks)) {
			targets.push(match[1] ?? match[2]);
		}
		for (const match of linkSource.matchAll(htmlHrefs)) {
			targets.push(match[1] ?? match[2]);
		}

		for (const target of targets) {
			if (/^(?:[a-z][a-z\d+.-]*:|\/\/)/i.test(target)) {
				validatePublicDocsTarget(relative, target, navItems, anchorCache, errors);
				continue;
			}
			const rawPath = target.split("#", 1)[0];
			if (!rawPath) continue;
			const targetPath = path.resolve(path.dirname(file), rawPath);
			if (isInside(docsDir, targetPath)) {
				errors.push(
					`${relative}: public READMEs must link to ${DOCS_ORIGIN}/ instead of relative ${target}`,
				);
			}
		}
	}
}

function validateBoundary(relative, target, targetPath, errors) {
	const inDocs = relative.startsWith("docs/");
	if (inDocs) {
		if (!isInside(docsDir, targetPath)) {
			errors.push(`${relative}: docs may link only within docs/ (${target})`);
		}
		return;
	}
	const inImpl = relative.startsWith("specs/implementation/");
	if (inImpl && isInside(docsDir, targetPath)) {
		const docsRel = path.relative(docsDir, targetPath);
		const allowed =
			docsRel === "index.md" ||
			docsRel.startsWith("reference/") ||
			docsRel.startsWith("operations/");
		if (!allowed) {
			errors.push(
				`${relative}: implementation specs may link only to docs/index.md, docs/reference/*, or docs/operations/* (${target})`,
			);
		}
	}
}

function checkFile(file, anchorCache, errors) {
	const relative = path.relative(root, file);
	const source = readFileSync(file, "utf8");
	const inDocs = relative.startsWith("docs/");

	if (inDocs) {
		const fm = parseFrontmatter(source);
		const validTitle =
			typeof fm?.title === "string" && fm.title.trim().length > 0;
		const validDesc =
			typeof fm?.description === "string" && fm.description.trim().length > 0;
		if (!validTitle || !validDesc) {
			errors.push(
				`${relative}: docs pages require YAML frontmatter with non-empty string title and description`,
			);
		}
	} else {
		validateAdrRules(relative, source, errors);
	}

	const linkSource = stripFencedCode(source);
	const links = /!?\[[^\]]*\]\((?:<([^>]+)>|([^\s)]+))(?:\s+[^)]*)?\)/g;
	for (const match of linkSource.matchAll(links)) {
		const target = match[1] ?? match[2];
		if (/^(?:[a-z][a-z\d+.-]*:|\/\/)/i.test(target)) {
			if (inDocs && HARDCODED_DOCS_URL_RE.test(target)) {
				errors.push(
					`${relative}: docs must use relative .md links instead of ${target}`,
				);
			}
			continue;
		}
		const [rawPath, rawFragment] = target.split("#", 2);
		const targetPath = rawPath
			? path.resolve(path.dirname(file), decodeURIComponent(rawPath))
			: file;
		if (!existsSync(targetPath)) {
			errors.push(`${relative}: missing link target ${target}`);
			continue;
		}
		validateBoundary(relative, target, targetPath, errors);
		if (rawFragment && targetPath.endsWith(".md")) {
			let anchors = anchorCache.get(targetPath);
			if (!anchors) {
				anchors = anchorsFor(readFileSync(targetPath, "utf8"));
				anchorCache.set(targetPath, anchors);
			}
			const fragment = decodeURIComponent(rawFragment);
			if (!anchors.has(fragment)) {
				errors.push(`${relative}: missing anchor ${target}`);
			}
		}
	}
}

async function selfCheck(api) {
	const sample =
		'---\ntitle: "Sample #1"\ndescription: Test frontmatter stripping.\n---\n\n# Intro\n\n## Hooks\n\n## Hooks\n\n## hooks-1\n\n```md\n## Hidden\n[hidden](./hidden.md)\n```\n\n~~~\n## Also Hidden\n~~~\n\n```js`bad [ok](./a.md)\n## After invalid opener';
	const fm = parseFrontmatter(sample);
	if (
		fm?.title !== "Sample #1" ||
		fm?.description !== "Test frontmatter stripping."
	) {
		throw new Error("Frontmatter self-check failed");
	}
	for (const bad of [
		"---\ntitle: 123\ndescription: ok\n---\n",
		'---\ntitle: ""\ndescription: ok\n---\n',
		"---\ntitle: # comment\ndescription: ok\n---\n",
	]) {
		const parsed = parseFrontmatter(bad);
		if (typeof parsed?.title === "string" && parsed.title.trim().length > 0) {
			throw new Error(`Invalid frontmatter accepted: ${bad}`);
		}
	}
	const stripped = stripFencedCode(sample);
	if (stripped.includes("[hidden](./hidden.md)") || !stripped.includes("[ok](./a.md)")) {
		throw new Error("Fence stripping self-check failed");
	}
	const fencedLineNumbers = [];
	fenceScan(sample, (line, inFence, lineNumber) => {
		if (inFence) fencedLineNumbers.push(lineNumber);
	});
	if (fencedLineNumbers.join(",") !== "15,16,20") {
		throw new Error("Fence line-number self-check failed");
	}
	const anchors = anchorsFor(sample);
	for (const anchor of [
		"intro",
		"hooks",
		"hooks-1",
		"hooks-1-1",
		"after-invalid-opener",
	]) {
		if (!anchors.has(anchor)) {
			throw new Error(`Markdown anchor self-check failed: ${anchor}`);
		}
	}
	for (const anchor of ["hidden", "also-hidden", "title-sample"]) {
		if (anchors.has(anchor)) {
			throw new Error(`Non-heading was counted as anchor: ${anchor}`);
		}
	}
	const dupKeys = async (code) =>
		(await findDuplicateKeys(api, code)).map(({ key }) => key);
	if (
		(await dupKeys("{ where: { status: { eq: 'a' }, status: { ne: 'b' } } }"))
			.join(",") !== "status"
	) {
		throw new Error("Duplicate-key self-check failed: fragment not flagged");
	}
	if (
		(await dupKeys("const a = { status: 1 };\nconst b = { status: 2 };"))
			.length !== 0
	) {
		throw new Error("Duplicate-key self-check failed: sibling objects flagged");
	}
	if (
		(await dupKeys("{ where: { status: { eq: 'a' } } }")).length !== 0 ||
		(
			await dupKeys(
				"query({ where: { a: { eq: 1 } } });\nquery({ where: { a: { eq: 2 } } });",
			)
		).length !== 0
	) {
		throw new Error("Duplicate-key self-check failed: nested/separate objects flagged");
	}
}

const errors = [];
const api = new API();
const specFiles = walkMarkdown(specsDir);
const docFiles = walkMarkdown(docsDir);
const anchorCache = new Map();
let navItems;
try {
	await selfCheck(api);

	if (existsSync(path.join(specsDir, "api-design"))) {
		errors.push("specs/api-design must be retired; developer docs live in docs/");
	}
	if (existsSync(path.join(root, "OPERATIONS.md"))) {
		errors.push("OPERATIONS.md must be retired; operations docs live in docs/operations/");
	}

	navItems = validateNav(docFiles, errors);
	for (const file of [...specFiles, ...docFiles]) {
		checkFile(file, anchorCache, errors);
	}
	for (const file of [
		...specFiles,
		...docFiles,
		...PUBLIC_READMES.map((relative) => path.join(root, relative)),
	]) {
		checkMarkdownIndent(file, errors);
	}
	for (const file of docFiles) {
		await checkDuplicateKeys(api, file, errors);
	}
	if (navItems) {
		checkPublicDocsUrls(navItems, anchorCache, errors);
	}
} finally {
	await api.close();
}

if (errors.length) {
	console.error(errors.join("\n"));
	process.exitCode = 1;
} else {
	console.log(
		`Checked ${specFiles.length} spec files, ${docFiles.length} doc files, ${PUBLIC_READMES.length} public READMEs, docs/nav.json, and all docs links.`,
	);
}
