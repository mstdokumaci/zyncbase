import { readFileSync } from "node:fs";

const IF_BLOCK_RE =
	/^[ \t]*\{\{#if ([A-Z0-9_]+)\}\}\r?\n([\s\S]*?)^[ \t]*\{\{\/if\}\}\r?\n?/gm;
const VAR_RE = /\{\{([A-Z0-9_]+)\}\}/g;

/** Reads a static or template file from `packages/zyncbase/templates/`. */
export function readTemplate(relPath: string): string {
	return readFileSync(
		new URL(`../templates/${relPath}`, import.meta.url),
		"utf8",
	);
}

/**
 * Renders `{{#if FLAG}}...{{/if}}` blocks and `{{KEY}}` placeholders with no
 * HTML escaping. Fails loudly on unknown keys or leftover `{{` / `}}`.
 */
export function renderTemplateString(
	source: string,
	name: string,
	vars: Record<string, string> = {},
	flags: Record<string, boolean> = {},
): string {
	const withBlocks = source.replace(IF_BLOCK_RE, (_, key: string, body) => {
		if (!Object.hasOwn(flags, key)) {
			throw new Error(`unknown template flag "{{#if ${key}}}" in ${name}`);
		}
		return flags[key] ? body : "";
	});
	const rendered = withBlocks.replace(VAR_RE, (_, key: string) => {
		if (!Object.hasOwn(vars, key)) {
			throw new Error(`unknown template variable "{{${key}}}" in ${name}`);
		}
		return vars[key] as string;
	});
	if (/\{\{|\}\}/.test(rendered)) {
		throw new Error(`unrendered template syntax remaining in ${name}`);
	}
	return rendered;
}

/** Loads a template file from `packages/zyncbase/templates/` and renders it. */
export function renderTemplate(
	relPath: string,
	vars: Record<string, string> = {},
	flags: Record<string, boolean> = {},
): string {
	return renderTemplateString(readTemplate(relPath), relPath, vars, flags);
}
