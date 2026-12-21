import { describe, expect, test } from "bun:test";
import { readTemplate, renderTemplateString } from "../src/template";

describe("template helper", () => {
	test("substitutes variables without HTML-escaping or $-replacement interpretation", () => {
		const rendered = renderTemplateString(
			"ENV ZYNCBASE_WORKER={{WORKER}}\nSPECIAL={{SPECIAL}}\n",
			"test.tmpl",
			{
				WORKER: '"src/{{v1}}/my worker.ts"',
				SPECIAL: "$& $$ $1 <tag>",
			},
		);
		expect(rendered).toBe(
			'ENV ZYNCBASE_WORKER="src/{{v1}}/my worker.ts"\nSPECIAL=$& $$ $1 <tag>\n',
		);
	});

	test("renders {{#if FLAG}} blocks without leaving blank lines when false", () => {
		const source = [
			"line1",
			"{{#if EXTRA}}",
			"extra-line",
			"{{/if}}",
			"line2",
			"",
		].join("\n");
		expect(renderTemplateString(source, "if.tmpl", {}, { EXTRA: false })).toBe(
			"line1\nline2\n",
		);
		expect(renderTemplateString(source, "if.tmpl", {}, { EXTRA: true })).toBe(
			"line1\nextra-line\nline2\n",
		);
	});

	test("fails loudly on unknown variable, unknown flag, or leftover braces", () => {
		expect(() => renderTemplateString("{{MISSING}}", "var.tmpl", {})).toThrow(
			/unknown template variable "\{\{MISSING\}\}" in var\.tmpl/,
		);
		expect(() =>
			renderTemplateString("{{#if MISSING}}\nbody\n{{/if}}\n", "flag.tmpl"),
		).toThrow(/unknown template flag "\{\{#if MISSING\}\}" in flag\.tmpl/);
		expect(() => renderTemplateString("{{unclosed", "bad.tmpl", {})).toThrow(
			/unrendered template syntax remaining in bad\.tmpl/,
		);
		expect(() => renderTemplateString("stray}}", "bad2.tmpl", {})).toThrow(
			/unrendered template syntax remaining in bad2\.tmpl/,
		);
	});

	test("reads real template files from packages/zyncbase/templates/", () => {
		expect(readTemplate("deploy/start.ts")).toContain("waitForHealth");
		expect(readTemplate("deploy/nginx.conf")).toContain("limit_req_zone");
		expect(readTemplate("deploy/dockerignore")).toContain("node_modules");
		expect(readTemplate("init/gitignore")).toContain("!.env.example");
		expect(readTemplate("init/env.example")).toContain("ZYNCBASE_JWT_SECRET");
	});
});
