#!/usr/bin/env node
// CLI type generator (runs under Node and Bun).
// Usage: bunx -p @zyncbase/client zyncbase-generate --schema <path> --out <path> [--react <path>] [--check] [--watch]
//
// Emits `ZyncBaseSchema` (store), `ZyncBaseActions`, and `ZyncBasePresence`.
// Path, query, action, and presence types are derived from these aliases by
// `createClient<ZyncBaseSchema, ZyncBaseActions, ZyncBasePresence>(...)`.
// With `--react`, also emits a `"use client"` hook bindings module.

import { watch as fsWatch } from "node:fs";
import { mkdir, readFile, writeFile } from "node:fs/promises";
import { basename, dirname, relative, resolve } from "node:path";

type EnumValue = string | number | boolean;

interface SchemaField {
	type:
		| "string"
		| "integer"
		| "number"
		| "boolean"
		| "array"
		| "bytes"
		| "object";
	fields?: Record<string, SchemaField>;
	enum?: EnumValue[];
}

interface SchemaCollection {
	fields: Record<string, SchemaField>;
	required?: string[];
	unique?: string[][];
}

interface SchemaAction {
	params?: Record<string, SchemaField>;
	required?: string[];
	returns?: Record<string, SchemaField> | null;
}

interface SchemaPresence {
	user?: Record<string, SchemaField>;
	shared?: Record<string, SchemaField>;
}

interface SchemaFile {
	version: string;
	store: Record<string, SchemaCollection>;
	actions?: Record<string, SchemaAction>;
	presence?: SchemaPresence;
}

interface Args {
	schema: string;
	out: string;
	react: string | null;
	check: boolean;
	watch: boolean;
}

// ─── Argument parsing ─────────────────────────────────────────────────────────

/** Next argument, unless it is another option token. */
function nextValue(argv: string[], index: number): string | undefined {
	const value = argv[index + 1];
	return value === undefined || value.startsWith("--") ? undefined : value;
}

// biome-ignore lint/complexity/noExcessiveCognitiveComplexity: flat CLI option parsing.
function parseArgs(argv: string[]): Args | null {
	let schema: string | null = null;
	let out: string | null = null;
	let react: string | null = null;
	let check = false;
	let watch = false;

	for (let i = 0; i < argv.length; i++) {
		switch (argv[i]) {
			case "--schema":
				schema = nextValue(argv, i) ?? null;
				if (schema === null) return null;
				i++;
				break;
			case "--out":
				out = nextValue(argv, i) ?? null;
				if (out === null) return null;
				i++;
				break;
			case "--react":
				react = nextValue(argv, i) ?? null;
				if (react === null) return null;
				i++;
				break;
			case "--check":
				check = true;
				break;
			case "--watch":
				watch = true;
				break;
		}
	}

	if (!schema || !out) return null;
	const schemaPath = resolve(schema);
	const outPath = resolve(out);
	if (outPath === schemaPath) return null;
	if (react !== null && [schemaPath, outPath].includes(resolve(react))) {
		return null;
	}
	return { schema, out, react, check, watch };
}

// ─── Validation ───────────────────────────────────────────────────────────────

const TS_TYPE_MAP: Record<Exclude<SchemaField["type"], "object">, string> = {
	string: "string",
	integer: "number",
	number: "number",
	boolean: "boolean",
	array: "JsonValue[]",
	bytes: "Uint8Array",
};

// schema-grammar.md: identifiers must match [A-Za-z][A-Za-z0-9_]*
const IDENTIFIER = /^[A-Za-z][A-Za-z0-9_]*$/;
/** Strict semantic version: matches the server's schema `version` rule. */
const SCHEMA_VERSION = /^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$/;

export function validateSchema(schemaData: SchemaFile): string | null {
	if (typeof schemaData.version !== "string" || schemaData.version === "") {
		return 'Schema file is missing a non-empty "version".';
	}
	if (!SCHEMA_VERSION.test(schemaData.version)) {
		return `Schema "version" must be X.Y.Z (got "${schemaData.version}").`;
	}
	const components = schemaData.version.split(".").map((part) => Number(part));
	if (components.some((component) => component > 0xffff_ffff)) {
		return `Schema "version" components must be <= ${0xffff_ffff} (got "${schemaData.version}").`;
	}
	if (!schemaData.store || typeof schemaData.store !== "object") {
		return 'Schema file is missing the "store" collection map.';
	}

	for (const [collectionName, collection] of Object.entries(schemaData.store)) {
		const error = validateCollection(collectionName, collection);
		if (error) return error;
	}

	const actionError = validateActions(schemaData.actions);
	if (actionError) return actionError;

	return validatePresence(schemaData.presence);
}

function validateCollection(
	collectionName: string,
	collection: SchemaCollection,
): string | null {
	const nameError = validateIdentifier(collectionName, "collection");
	if (nameError) return nameError;
	if (!collection?.fields || typeof collection.fields !== "object") {
		return `Collection "${collectionName}" is missing "fields".`;
	}

	const fieldError = validateFields(collection.fields, collectionName);
	if (fieldError) return fieldError;

	for (const required of collection.required ?? []) {
		if (!(required in collection.fields)) {
			return `Collection "${collectionName}" requires unknown field "${required}".`;
		}
	}

	return validateUniqueConstraints(collectionName, collection);
}

// biome-ignore lint/complexity/noExcessiveCognitiveComplexity: mirrors the schema grammar's compound unique rules.
function validateUniqueConstraints(
	collectionName: string,
	collection: SchemaCollection,
): string | null {
	const seenConstraints = new Set<string>();
	for (const constraint of collection.unique ?? []) {
		if (!Array.isArray(constraint) || constraint.length === 0) {
			return `Collection "${collectionName}" has an empty unique constraint.`;
		}
		const fields: string[] = [];
		for (const fieldPath of constraint) {
			if (typeof fieldPath !== "string" || fieldPath.length === 0) {
				return `Collection "${collectionName}" has an invalid unique field path.`;
			}
			if (!resolveFieldPath(collection.fields, fieldPath.split("."))) {
				return `Collection "${collectionName}" has a unique constraint on unknown field path "${fieldPath}".`;
			}
			if (fields.includes(fieldPath)) {
				return `Collection "${collectionName}" repeats "${fieldPath}" in a unique constraint.`;
			}
			fields.push(fieldPath);
		}
		const key = [...fields].sort().join("|");
		if (seenConstraints.has(key)) {
			return `Collection "${collectionName}" declares the same unique constraint twice.`;
		}
		seenConstraints.add(key);
	}
	return null;
}

// biome-ignore lint/complexity/noExcessiveCognitiveComplexity: mirrors the schema grammar field rules.
function validateFields(
	fields: Record<string, SchemaField>,
	context: string,
): string | null {
	for (const [fieldName, field] of Object.entries(fields)) {
		const nameError = validateIdentifier(fieldName, `field in "${context}"`);
		if (nameError) return nameError;

		if (field.enum !== undefined) {
			if (
				!Array.isArray(field.enum) ||
				!field.enum.every(
					(value) =>
						typeof value === "string" ||
						typeof value === "number" ||
						typeof value === "boolean",
				)
			) {
				return `Field "${context}.${fieldName}" has an invalid enum.`;
			}
		}

		if (field.type === "object") {
			if (field.fields) {
				const error = validateFields(field.fields, `${context}.${fieldName}`);
				if (error) return error;
			}
		} else if (!(field.type in TS_TYPE_MAP)) {
			return `Field "${context}.${fieldName}" has unsupported type "${field.type}".`;
		}
	}
	return null;
}

// biome-ignore lint/complexity/noExcessiveCognitiveComplexity: mirrors the schema grammar action rules.
function validateActions(
	actions: Record<string, SchemaAction> | undefined,
): string | null {
	if (!actions || typeof actions !== "object") return null;

	for (const [name, action] of Object.entries(actions)) {
		const nameError = validateIdentifier(name, "action");
		if (nameError) return nameError;

		const params = action.params ?? {};
		const paramsError = validateFields(params, `action ${name}.params`);
		if (paramsError) return paramsError;

		for (const required of action.required ?? []) {
			if (!(required in params)) {
				return `Action "${name}" requires unknown param "${required}".`;
			}
		}

		if (action.returns) {
			const returnsError = validateFields(
				action.returns,
				`action ${name}.returns`,
			);
			if (returnsError) return returnsError;
		}
	}

	return null;
}

function validatePresence(presence: SchemaPresence | undefined): string | null {
	if (!presence || typeof presence !== "object") return null;

	for (const scope of ["user", "shared"] as const) {
		const fields = presence[scope];
		if (!fields) continue;
		if (typeof fields !== "object") {
			return `Presence "${scope}" must be a field map.`;
		}
		const error = validateFields(fields, `presence.${scope}`);
		if (error) return error;
	}

	return null;
}

function validateIdentifier(name: string, kind: string): string | null {
	if (name.includes("__")) {
		return `Field name "${name}" in ${kind} contains "__", the reserved flattening separator.`;
	}
	if (!IDENTIFIER.test(name)) {
		return `Invalid ${kind} name "${name}": must match [A-Za-z][A-Za-z0-9_]*.`;
	}
	return null;
}

/** Walks a constraint path through nested object fields; must end on a leaf. */
function resolveFieldPath(
	fields: Record<string, SchemaField>,
	path: string[],
): boolean {
	let current: Record<string, SchemaField> | undefined = fields;
	for (let i = 0; i < path.length; i++) {
		const field = current?.[path[i]];
		if (!field) return false;
		if (i === path.length - 1) return field.type !== "object";
		if (field.type !== "object" || !field.fields) return false;
		current = field.fields;
	}
	return false;
}

// ─── Type emitter ─────────────────────────────────────────────────────────────

function emitFieldType(field: SchemaField, indent: string): string {
	if (field.enum && field.enum.length > 0) {
		return field.enum.map((value) => JSON.stringify(value)).join(" | ");
	}
	if (field.type === "object") {
		if (!field.fields || Object.keys(field.fields).length === 0) {
			return "Record<string, unknown>";
		}
		return emitObject(field.fields, indent);
	}
	return TS_TYPE_MAP[field.type] ?? "unknown";
}

/** Emits an object literal; members are optional unless listed in `required`. */
function emitObject(
	fields: Record<string, SchemaField>,
	indent: string,
	required: Set<string> = new Set(),
): string {
	const innerIndent = `${indent}\t`;
	const lines: string[] = ["{"];
	for (const [fieldName, field] of Object.entries(fields)) {
		const optMark = required.has(fieldName) ? "" : "?";
		lines.push(
			`${innerIndent}${fieldName}${optMark}: ${emitFieldType(field, innerIndent)};`,
		);
	}
	lines.push(`${indent}}`);
	return lines.join("\n");
}

function emitZyncBaseSchema(store: Record<string, SchemaCollection>): string {
	// Type alias, not interface: declaration merging must not fork the schema.
	const lines: string[] = ["export type ZyncBaseSchema = {"];
	for (const [collectionName, collection] of Object.entries(store)) {
		const required = new Set(collection.required ?? []);
		lines.push(
			`\t${collectionName}: ${emitObject(collection.fields, "\t", required)};`,
		);
	}
	lines.push("};");
	return lines.join("\n");
}

function emitActions(actions: Record<string, SchemaAction>): string {
	const lines: string[] = ["export type ZyncBaseActions = {"];
	for (const [name, action] of Object.entries(actions)) {
		// `returns: null` marks an async action: `call` resolves on admission.
		const returns = action.returns
			? emitObject(action.returns, "\t\t", new Set(Object.keys(action.returns)))
			: "undefined";
		const params =
			action.params && Object.keys(action.params).length > 0
				? emitObject(action.params, "\t\t", new Set(action.required ?? []))
				: "Record<string, never>";
		lines.push(`\t${name}: {`);
		lines.push(`\t\tparams: ${params};`);
		lines.push(`\t\treturns: ${returns};`);
		lines.push("\t};");
	}
	lines.push("};");
	return lines.join("\n");
}

function emitPresence(presence: SchemaPresence): string {
	const lines: string[] = ["export type ZyncBasePresence = {"];
	if (presence.user) {
		lines.push(`\tuser: ${emitObject(presence.user, "\t")};`);
	}
	if (presence.shared) {
		lines.push(`\tshared: ${emitObject(presence.shared, "\t")};`);
	}
	lines.push("};");
	return lines.join("\n");
}

function fieldsUseJsonValue(
	fields: Record<string, SchemaField> | undefined,
): boolean {
	if (!fields) return false;
	for (const field of Object.values(fields)) {
		if (field.type === "array") return true;
		if (field.type === "object" && fieldsUseJsonValue(field.fields)) {
			return true;
		}
	}
	return false;
}

function usesJsonValue(
	store: Record<string, SchemaCollection>,
	actions: Record<string, SchemaAction> | undefined,
	presence: SchemaPresence | undefined,
): boolean {
	if (
		Object.values(store).some((collection) =>
			fieldsUseJsonValue(collection.fields),
		)
	) {
		return true;
	}
	if (actions) {
		for (const action of Object.values(actions)) {
			if (
				fieldsUseJsonValue(action.params) ||
				fieldsUseJsonValue(action.returns ?? undefined)
			) {
				return true;
			}
		}
	}
	return (
		fieldsUseJsonValue(presence?.user) || fieldsUseJsonValue(presence?.shared)
	);
}

/**
 * Generate the full types output for a schema.
 */
export function generateTypes(schema: SchemaFile): string {
	const { store, actions, presence } = schema;
	const parts: string[] = [
		"// Auto-generated by bunx -p @zyncbase/client zyncbase-generate. Do not edit manually.",
		"",
	];

	const hasActions = actions !== undefined && Object.keys(actions).length > 0;
	const imports = [
		"\ttype BatchOperation,",
		"\ttype ClientOptions,",
		"\tcreateClient,",
		...(usesJsonValue(store, actions, presence) ? ["\ttype JsonValue,"] : []),
		"\ttype ZyncBaseClient,",
	];
	parts.push("import {", ...imports, '} from "@zyncbase/client";', "");

	parts.push(
		"/** The schema `version` these types describe. Compare it with `client.schemaVersion`. */",
		`export const schemaVersion = ${JSON.stringify(schema.version)};`,
		"",
	);
	parts.push(emitZyncBaseSchema(store), "");

	if (hasActions) {
		parts.push(emitActions(actions), "");
	}
	if (presence) {
		parts.push(emitPresence(presence), "");
	}

	parts.push(
		emitAppClient([
			"ZyncBaseSchema",
			hasActions ? "ZyncBaseActions" : "never",
			presence ? "ZyncBasePresence" : "never",
		]),
		"",
		"/** A batch operation typed by this schema. */",
		"export type AppBatchOperation = BatchOperation<ZyncBaseSchema>;",
		"",
	);

	return parts.join("\n");
}

/** Matches the formatter's line width so generated files pass `biome check`. */
const LINE_WIDTH = 80;

function emitAppClient(typeArgs: string[]): string {
	// Trailing `never` arguments are the defaults.
	while (typeArgs.length > 1 && typeArgs.at(-1) === "never") typeArgs.pop();
	const inline = `export type AppClient = ZyncBaseClient<${typeArgs.join(", ")}>;`;
	const alias =
		inline.length <= LINE_WIDTH
			? inline
			: [
					"export type AppClient = ZyncBaseClient<",
					typeArgs.map((arg) => `\t${arg}`).join(",\n"),
					">;",
				].join("\n");
	return [
		"/** A client typed by this schema. */",
		alias,
		"",
		"/** `createClient` typed by this schema. */",
		"export function createAppClient(options: ClientOptions): AppClient {",
		"\treturn createClient(options);",
		"}",
	].join("\n");
}

/** Runtime specifier for a generated module extension. */
const MODULE_EXTENSIONS: Record<string, string> = {
	"d.ts": "",
	mts: ".mjs",
	cts: ".cjs",
	tsx: "",
	ts: "",
};

/**
 * Relative import from the React bindings file to the generated schema types.
 * Strips TypeScript extensions; `.mts`/`.cts` map to the `.mjs`/`.cjs`
 * specifiers TypeScript resolves back to them.
 */
export function resolveSchemaTypesImport(
	outPath: string,
	reactPath: string,
): string {
	const target = relative(dirname(resolve(reactPath)), resolve(outPath))
		.replace(/\\/g, "/")
		.replace(
			/\.(d\.ts|mts|cts|tsx|ts)$/,
			(_match, extension: string) => MODULE_EXTENSIONS[extension] ?? "",
		);
	return target.startsWith("./") || target.startsWith("../")
		? target
		: `./${target}`;
}

/** Generate a `"use client"` React bindings module for a schema. */
export function generateReactBindings(
	schema: SchemaFile,
	schemaTypesImport: string,
): string {
	const hasActions =
		schema.actions !== undefined && Object.keys(schema.actions).length > 0;
	const hasPresence = Boolean(schema.presence);
	const typeNames = [
		...(hasActions ? ["ZyncBaseActions"] : []),
		...(hasPresence ? ["ZyncBasePresence"] : []),
		"ZyncBaseSchema",
	];
	const hooks = [
		"ZyncBaseProvider",
		"useClient",
		"useQuery",
		"useListen",
		...(hasActions ? ["useAction"] : []),
		...(hasPresence ? ["usePresence"] : []),
		"useSyncStatus",
	];
	const typeArgs = [
		"ZyncBaseSchema",
		hasActions ? "ZyncBaseActions" : "never",
		hasPresence ? "ZyncBasePresence" : "never",
	];
	// Trailing `never` arguments are the defaults.
	while (typeArgs.length > 1 && typeArgs.at(-1) === "never") typeArgs.pop();

	const specifier = JSON.stringify(schemaTypesImport);
	const inlineImport = `import type { ${typeNames.join(", ")} } from ${specifier};`;
	const typeImport =
		inlineImport.length <= LINE_WIDTH
			? inlineImport
			: [
					"import type {",
					typeNames.map((name) => `\t${name},`).join("\n"),
					`} from ${specifier};`,
				].join("\n");

	return [
		'"use client";',
		"// Auto-generated by bunx -p @zyncbase/client zyncbase-generate. Do not edit manually.",
		"",
		'import { createZyncBaseReact } from "@zyncbase/client/react";',
		typeImport,
		"",
		"export const {",
		hooks.map((hook) => `\t${hook},`).join("\n"),
		`} = createZyncBaseReact<${typeArgs.join(", ")}>();`,
		"",
	].join("\n");
}

export type {
	SchemaAction,
	SchemaCollection,
	SchemaField,
	SchemaFile,
	SchemaPresence,
};

// ─── Main ─────────────────────────────────────────────────────────────────────

async function loadAndGenerate(
	schemaPath: string,
): Promise<
	| { ok: true; schema: SchemaFile; content: string }
	| { ok: false; error: string }
> {
	let schemaData: SchemaFile;
	try {
		schemaData = JSON.parse(await readFile(schemaPath, "utf8")) as SchemaFile;
	} catch (err) {
		const missing =
			typeof err === "object" &&
			err !== null &&
			(err as NodeJS.ErrnoException).code === "ENOENT";
		return {
			ok: false,
			error: missing
				? `Schema file not found: ${schemaPath}`
				: `Invalid JSON in schema file: ${schemaPath}`,
		};
	}

	const validationError = validateSchema(schemaData);
	if (validationError) return { ok: false, error: validationError };

	return {
		ok: true,
		schema: schemaData,
		content: generateTypes(schemaData),
	};
}

async function writeOutput(outPath: string, content: string): Promise<void> {
	await mkdir(dirname(outPath), { recursive: true });
	await writeFile(outPath, content);
}

/** Runs submitted tasks one at a time, in submission order. */
export function serialQueue(run: () => Promise<void>): () => void {
	let tail: Promise<void> = Promise.resolve();
	return () => {
		tail = tail.then(run, run);
	};
}

function watchSchema(args: Args): void {
	const target = basename(args.schema);
	let timer: ReturnType<typeof setTimeout> | null = null;

	// Each run re-reads the schema and writes both outputs; serializing them
	// keeps the types and bindings from ever coming from different schemas.
	const regenerate = serialQueue(async () => {
		try {
			const result = await loadAndGenerate(args.schema);
			if (!result.ok) {
				process.stderr.write(`Error: ${result.error}\n`);
				return;
			}
			await writeOutput(args.out, result.content);
			process.stdout.write(`Regenerated ${args.out}\n`);
			if (args.react !== null) {
				await writeOutput(
					args.react,
					generateReactBindings(
						result.schema,
						resolveSchemaTypesImport(args.out, args.react),
					),
				);
				process.stdout.write(`Regenerated ${args.react}\n`);
			}
		} catch (err) {
			process.stderr.write(
				`Error: ${err instanceof Error ? err.message : String(err)}\n`,
			);
		}
	});

	// Watch the directory: editors that save via rename replace the inode.
	fsWatch(dirname(args.schema), (_event, filename) => {
		if (filename !== null && filename !== target) return;
		if (timer) clearTimeout(timer);
		timer = setTimeout(regenerate, 50);
	});

	process.stdout.write(`Watching ${args.schema} for changes...\n`);
}

export async function generate(argv: string[]): Promise<void> {
	const args = parseArgs(argv);
	if (!args) {
		process.stderr.write(
			"Usage: bunx -p @zyncbase/client zyncbase-generate --schema <path> --out <path> [--react <path>] [--check] [--watch]\n",
		);
		process.exit(1);
	}

	const result = await loadAndGenerate(args.schema);
	if (!result.ok) {
		process.stderr.write(`Error: ${result.error}\n`);
		process.exit(1);
	}
	const reactContent =
		args.react === null
			? null
			: generateReactBindings(
					result.schema,
					resolveSchemaTypesImport(args.out, args.react),
				);

	if (args.check) {
		const rerun = `bunx -p @zyncbase/client zyncbase-generate --schema ${args.schema} --out ${args.out}${args.react === null ? "" : ` --react ${args.react}`}`;
		let stale = false;
		const checkFile = async (file: string, content: string): Promise<void> => {
			let currentText: string | null = null;
			try {
				currentText = await readFile(file, "utf8");
			} catch {
				currentText = null;
			}
			if (currentText === content) {
				process.stdout.write(`${file} is up to date.\n`);
				return;
			}
			stale = true;
			process.stderr.write(`Error: ${file} is out of date. Run: ${rerun}\n`);
		};
		await checkFile(args.out, result.content);
		if (args.react !== null && reactContent !== null) {
			await checkFile(args.react, reactContent);
		}
		if (stale) process.exit(1);
		return;
	}

	await writeOutput(args.out, result.content);
	process.stdout.write(`Generated ${args.out}\n`);
	if (args.react !== null && reactContent !== null) {
		await writeOutput(args.react, reactContent);
		process.stdout.write(`Generated ${args.react}\n`);
	}

	if (args.watch) watchSchema(args);
}

// Run when invoked directly
if (import.meta.main) {
	await generate(process.argv.slice(2));
}
