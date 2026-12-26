// Type generator library and CLI runner (runs under Node and Bun).
// Usage: bunx -p @zyncbase/client zyncbase-generate --schema <path> --out <path> [--react <path>] [--solid <path>] [--check] [--watch]
//
// Emits `ZyncBaseSchema` (store), `ZyncBaseActions`, and `ZyncBasePresence`.
// Path, query, action, and presence types are derived from these aliases by
// `createClient<ZyncBaseSchema, ZyncBaseActions, ZyncBasePresence>(...)`.
// With `--react`, also emits a `"use client"` hook bindings module; with
// `--solid`, a Solid bindings module.

import { watch as fsWatch } from "node:fs";
import { mkdir, readFile, writeFile } from "node:fs/promises";
import { basename, dirname, relative, resolve } from "node:path";
import type { YjsAwarenessPreset } from "../src/yjs/awareness.js";
import {
	PROSEMIRROR_AWARENESS_PRESET,
	prosemirrorPresenceSchema,
} from "../src/yjs/prosemirror.js";
import {
	resolveYjsCollections,
	YJS_COLLECTION_ROLES,
	type YjsCollectionRole,
	type YjsStoreCollections,
	type YjsStoreField,
	type YjsTableSchema,
	yjsStoreSchema,
} from "../src/yjs/storage.js";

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
	minLength?: number;
	maxLength?: number;
	minimum?: number;
	maximum?: number;
	pattern?: string;
	format?: string;
	references?: string;
	onDelete?: string;
	indexed?: boolean;
	metadata?: Record<string, unknown>;
}

interface SchemaCollection {
	fields: Record<string, SchemaField>;
	required?: string[];
	unique?: string[][];
	namespaced?: boolean;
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
	metadata?: Record<string, unknown>;
}

interface Args {
	schema: string;
	out: string;
	react: string | null;
	solid: string | null;
	check: boolean;
	watch: boolean;
}

// Argument parsing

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
	let solid: string | null = null;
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
			case "--solid":
				solid = nextValue(argv, i) ?? null;
				if (solid === null) return null;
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
	if (
		solid !== null &&
		[schemaPath, outPath, ...(react === null ? [] : [resolve(react)])].includes(
			resolve(solid),
		)
	) {
		return null;
	}
	return { schema, out, react, solid, check, watch };
}

// Validation and compilation

type ScalarType = Exclude<SchemaField["type"], "object">;

type CompiledField =
	| { type: "object"; required: boolean; fields: Record<string, CompiledField> }
	| {
			type: ScalarType;
			required: boolean;
			enum?: EnumValue[];
			limits?: Record<string, ConstraintValue>;
	  };

interface CompiledSchema {
	version: string;
	store: Record<string, { fields: Record<string, CompiledField> }>;
	actions?: Record<
		string,
		{
			params: Record<string, CompiledField>;
			returns: Record<string, CompiledField> | null;
		}
	>;
	presence?: {
		user?: Record<string, CompiledField>;
		shared?: Record<string, CompiledField>;
	};
	hasActions: boolean;
	hasPresence: boolean;
	usesJsonValue: boolean;
	yjsCollections?: { documents: string; snapshots: string; updates: string };
	yjsAwarenessPreset?: YjsAwarenessPreset;
}

interface CompileState {
	usesJsonValue: boolean;
}

class SchemaError extends Error {}

function fail(message: string): never {
	throw new SchemaError(message);
}

function isRecord(value: unknown): value is Record<string, unknown> {
	return typeof value === "object" && value !== null && !Array.isArray(value);
}

function expectRecord(
	value: unknown,
	message: string,
): Record<string, unknown> {
	if (!isRecord(value)) fail(message);
	return value;
}

const TS_TYPE_MAP: Record<ScalarType, string> = {
	string: "string",
	integer: "number",
	number: "number",
	boolean: "boolean",
	array: "JsonValue[]",
	bytes: "Uint8Array",
};

/** `country_chunks` -> `CountryChunksRow`. No singularization: `countries` stays plural. */
function rowAlias(collectionName: string): string {
	const pascal = collectionName
		.split("_")
		.filter((part) => part.length > 0)
		.map((part) => part[0]?.toUpperCase() + part.slice(1))
		.join("");
	return `${pascal}Row`;
}

/** Two snake_case names can collapse onto one alias (`foo_bar` / `foobar`). */
function validateRowAliases(store: Record<string, unknown>): string | null {
	const byAlias = new Map<string, string>();
	for (const collectionName of Object.keys(store)) {
		const alias = rowAlias(collectionName);
		const existing = byAlias.get(alias);
		if (existing !== undefined) {
			return `Collections "${existing}" and "${collectionName}" both map to row alias "${alias}".`;
		}
		byAlias.set(alias, collectionName);
	}
	return null;
}

// schema-grammar.md: identifiers must match [A-Za-z][A-Za-z0-9_]*
const IDENTIFIER = /^[A-Za-z][A-Za-z0-9_]*$/;
/** Strict semantic version: matches the server's schema `version` rule. */
const SCHEMA_VERSION = /^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$/;

function validateIdentifier(name: string, kind: string): string | null {
	if (name.includes("__")) {
		return `Field name "${name}" in ${kind} contains "__", the reserved flattening separator.`;
	}
	if (!IDENTIFIER.test(name)) {
		return `Invalid ${kind} name "${name}": must match [A-Za-z][A-Za-z0-9_]*.`;
	}
	return null;
}

/** Walks a dot path over compiled fields, returning every node on the chain. */
function resolveFieldChain(
	fields: Record<string, CompiledField>,
	dotPath: string,
): CompiledField[] | undefined {
	const parts = dotPath.split(".");
	const chain: CompiledField[] = [];
	let current = fields;
	for (let i = 0; i < parts.length; i++) {
		const key = parts[i];
		if (!Object.hasOwn(current, key)) return undefined;
		const node = current[key];
		chain.push(node);
		if (i < parts.length - 1) {
			if (node.type !== "object") return undefined;
			current = node.fields;
		}
	}
	return chain;
}

function applyRequired(
	rawRequired: unknown,
	fields: Record<string, CompiledField>,
	label: string,
	noun: "field" | "param",
): void {
	if (rawRequired == null) return;
	if (!Array.isArray(rawRequired)) {
		fail(`${label} "required" must be an array of strings.`);
	}
	const requiredPaths: string[] = [];
	for (const item of rawRequired) {
		if (typeof item !== "string") {
			fail(`${label} "required" must be an array of strings.`);
		}
		requiredPaths.push(item);
	}
	for (const dotPath of requiredPaths) {
		const chain = resolveFieldChain(fields, dotPath);
		if (!chain) fail(`${label} requires unknown ${noun} "${dotPath}".`);
		const leaf = chain[chain.length - 1];
		if (leaf.type === "object") {
			fail(
				`${label} "required" cannot name object field "${dotPath}"; list its leaf fields.`,
			);
		}
		for (const node of chain) node.required = true;
	}
}

// biome-ignore lint/complexity/noExcessiveCognitiveComplexity: mirrors the schema grammar's compound unique rules.
function compileUniqueConstraints(
	collectionName: string,
	fields: Record<string, CompiledField>,
	rawUnique: unknown,
): void {
	if (rawUnique == null) return;
	if (!Array.isArray(rawUnique)) {
		fail(`Collection "${collectionName}" has invalid unique constraints.`);
	}
	const seenConstraints = new Set<string>();
	for (const constraint of rawUnique) {
		if (!Array.isArray(constraint) || constraint.length === 0) {
			fail(`Collection "${collectionName}" has an empty unique constraint.`);
		}
		const paths: string[] = [];
		for (const fieldPath of constraint) {
			if (typeof fieldPath !== "string" || fieldPath.length === 0) {
				fail(
					`Collection "${collectionName}" has an invalid unique field path.`,
				);
			}
			const chain = resolveFieldChain(fields, fieldPath);
			if (!chain || chain[chain.length - 1].type === "object") {
				fail(
					`Collection "${collectionName}" has a unique constraint on unknown field path "${fieldPath}".`,
				);
			}
			if (paths.includes(fieldPath)) {
				fail(
					`Collection "${collectionName}" repeats "${fieldPath}" in a unique constraint.`,
				);
			}
			paths.push(fieldPath);
		}
		const key = [...paths].sort().join("|");
		if (seenConstraints.has(key)) {
			fail(
				`Collection "${collectionName}" declares the same unique constraint twice.`,
			);
		}
		seenConstraints.add(key);
	}
}

function constraintApplicabilityError(
	context: string,
	fieldName: string,
	field: Record<string, unknown>,
): string | null {
	const used: string[] = field.enum === undefined ? [] : ["enum"];
	for (const key of CONSTRAINT_KEYS) {
		if (field[key] !== undefined) used.push(key);
	}
	if (used.length === 0) return null;

	let incompatible: string[];
	switch (field.type) {
		case "string":
			incompatible = used.filter(
				(key) => key === "minimum" || key === "maximum",
			);
			break;
		case "integer":
		case "number":
			incompatible = used.filter(
				(key) =>
					key === "pattern" ||
					key === "format" ||
					key === "minLength" ||
					key === "maxLength",
			);
			break;
		case "bytes":
			incompatible = used.filter(
				(key) => key !== "minLength" && key !== "maxLength",
			);
			break;
		default:
			incompatible = used;
	}
	if (incompatible.length === 0) return null;
	return `Field "${context}.${fieldName}" cannot use "${incompatible[0]}" on type "${String(field.type)}".`;
}

// biome-ignore lint/complexity/noExcessiveCognitiveComplexity: mirrors the schema grammar constraint rules.
function compileConstraints(
	context: string,
	fieldName: string,
	field: Record<string, unknown>,
): Record<string, ConstraintValue> | undefined {
	for (const key of ["minLength", "maxLength", "minimum", "maximum"] as const) {
		const value = field[key];
		if (
			value !== undefined &&
			(typeof value !== "number" || !Number.isFinite(value))
		) {
			fail(`Field "${context}.${fieldName}" has a non-numeric "${key}".`);
		}
	}
	for (const key of ["pattern", "format"] as const) {
		const value = field[key];
		if (value !== undefined && typeof value !== "string") {
			fail(`Field "${context}.${fieldName}" has a non-string "${key}".`);
		}
	}

	const applicabilityError = constraintApplicabilityError(
		context,
		fieldName,
		field,
	);
	if (applicabilityError) fail(applicabilityError);

	// shortcut: pattern and format are not compiled here because the server's
	// regex engine is not JS RegExp. The server remains authoritative for both.
	const minLength =
		typeof field.minLength === "number" ? field.minLength : undefined;
	const maxLength =
		typeof field.maxLength === "number" ? field.maxLength : undefined;
	const minimum = typeof field.minimum === "number" ? field.minimum : undefined;
	const maximum = typeof field.maximum === "number" ? field.maximum : undefined;
	for (const [key, value] of [
		["minLength", minLength],
		["maxLength", maxLength],
	] as const) {
		if (value !== undefined && (!Number.isInteger(value) || value < 0)) {
			fail(
				`Field "${context}.${fieldName}" has a negative or non-integer "${key}".`,
			);
		}
	}
	if (
		minLength !== undefined &&
		maxLength !== undefined &&
		minLength > maxLength
	) {
		fail(
			`Field "${context}.${fieldName}" has "minLength" greater than "maxLength".`,
		);
	}
	if (
		field.type === "integer" &&
		((minimum !== undefined && !Number.isInteger(minimum)) ||
			(maximum !== undefined && !Number.isInteger(maximum)))
	) {
		fail(
			`Field "${context}.${fieldName}" has a non-integer bound on type "integer".`,
		);
	}
	if (minimum !== undefined && maximum !== undefined && minimum > maximum) {
		fail(
			`Field "${context}.${fieldName}" has "minimum" greater than "maximum".`,
		);
	}

	let limits: Record<string, ConstraintValue> | undefined;
	for (const key of CONSTRAINT_KEYS) {
		const value = field[key];
		if (typeof value === "string" || typeof value === "number") {
			limits ??= {};
			limits[key] = value;
		}
	}
	return limits;
}

function enumMatchesType(type: ScalarType, values: EnumValue[]): boolean {
	switch (type) {
		case "string":
			return values.every((value) => typeof value === "string");
		case "integer":
			return values.every(
				(value) => typeof value === "number" && Number.isInteger(value),
			);
		case "number":
			return values.every(
				(value) => typeof value === "number" && Number.isFinite(value),
			);
		default:
			return true;
	}
}

function compileField(
	fieldName: string,
	rawField: unknown,
	context: string,
	forceRequired: boolean,
	state: CompileState,
): CompiledField {
	const nameError = validateIdentifier(fieldName, `field in "${context}"`);
	if (nameError) fail(nameError);
	const field = expectRecord(
		rawField,
		`Field "${context}.${fieldName}" must be an object.`,
	);

	const rawEnum = field.enum;
	if (rawEnum !== undefined) {
		if (
			!Array.isArray(rawEnum) ||
			rawEnum.length === 0 ||
			!rawEnum.every(
				(value) =>
					typeof value === "string" ||
					typeof value === "number" ||
					typeof value === "boolean",
			)
		) {
			fail(`Field "${context}.${fieldName}" has an invalid enum.`);
		}
	}
	const limits = compileConstraints(context, fieldName, field);
	const fieldType = field.type;
	const enumValues = rawEnum as EnumValue[] | undefined;

	if (fieldType === "object") {
		const nestedFields = expectRecord(
			field.fields,
			`Field "${context}.${fieldName}" must have an object "fields".`,
		);
		return {
			type: "object",
			required: forceRequired,
			fields: compileFields(
				nestedFields,
				`${context}.${fieldName}`,
				forceRequired,
				state,
			),
		};
	}
	if (typeof fieldType !== "string" || !(fieldType in TS_TYPE_MAP)) {
		fail(
			`Field "${context}.${fieldName}" has unsupported type "${String(fieldType)}".`,
		);
	}
	const scalarType = fieldType as ScalarType;
	if (enumValues !== undefined && !enumMatchesType(scalarType, enumValues)) {
		fail(`Field "${context}.${fieldName}" has an invalid enum.`);
	}
	if (scalarType === "array") state.usesJsonValue = true;
	return {
		type: scalarType,
		required: forceRequired,
		enum: enumValues,
		limits,
	};
}

function compileFields(
	rawFields: Record<string, unknown>,
	context: string,
	forceRequired: boolean,
	state: CompileState,
): Record<string, CompiledField> {
	const fields: Record<string, CompiledField> = {};
	for (const [fieldName, rawField] of Object.entries(rawFields)) {
		fields[fieldName] = compileField(
			fieldName,
			rawField,
			context,
			forceRequired,
			state,
		);
	}
	return fields;
}

function compileCollection(
	collectionName: string,
	rawCollection: unknown,
	state: CompileState,
): { fields: Record<string, CompiledField> } {
	const nameError = validateIdentifier(collectionName, "collection");
	if (nameError) fail(nameError);
	const collection = expectRecord(
		rawCollection,
		`Collection "${collectionName}" is missing "fields".`,
	);
	const fieldsRaw = expectRecord(
		collection.fields,
		`Collection "${collectionName}" is missing "fields".`,
	);
	const fields = compileFields(fieldsRaw, collectionName, false, state);
	if (collectionName === "users" && collection.required != null) {
		fail('"required" is not allowed on the users table.');
	}
	applyRequired(
		collection.required,
		fields,
		`Collection "${collectionName}"`,
		"field",
	);
	compileUniqueConstraints(collectionName, fields, collection.unique);
	return { fields };
}

function compileAction(
	name: string,
	rawAction: unknown,
	state: CompileState,
): {
	params: Record<string, CompiledField>;
	returns: Record<string, CompiledField> | null;
} {
	const nameError = validateIdentifier(name, "action");
	if (nameError) fail(nameError);
	const action = expectRecord(rawAction, `Action "${name}" must be an object.`);
	const rawParams =
		action.params === undefined
			? {}
			: expectRecord(
					action.params,
					`Action "${name}" "params" must be an object.`,
				);
	const params = compileFields(
		rawParams,
		`action ${name}.params`,
		false,
		state,
	);
	applyRequired(action.required, params, `Action "${name}"`, "param");
	const returns =
		action.returns == null
			? null
			: compileFields(
					expectRecord(
						action.returns,
						`Action "${name}" "returns" must be an object.`,
					),
					`action ${name}.returns`,
					true,
					state,
				);
	return { params, returns };
}

function parseVersion(data: Record<string, unknown>): string {
	if (typeof data.version !== "string" || data.version === "") {
		fail('Schema file is missing a non-empty "version".');
	}
	if (!SCHEMA_VERSION.test(data.version)) {
		fail(`Schema "version" must be X.Y.Z (got "${data.version}").`);
	}
	const components = data.version.split(".").map((part) => Number(part));
	if (components.some((component) => component > 0xffff_ffff)) {
		fail(
			`Schema "version" components must be <= ${0xffff_ffff} (got "${data.version}").`,
		);
	}
	return data.version;
}

function compileActions(
	rawActions: unknown,
	state: CompileState,
): CompiledSchema["actions"] {
	if (rawActions === undefined) return undefined;
	const actions: NonNullable<CompiledSchema["actions"]> = {};
	for (const [name, rawAction] of Object.entries(
		expectRecord(rawActions, '"actions" must be an object.'),
	)) {
		actions[name] = compileAction(name, rawAction, state);
	}
	return actions;
}

function compilePresence(
	rawPresence: unknown,
	state: CompileState,
): CompiledSchema["presence"] {
	if (rawPresence === undefined) return undefined;
	const presence: NonNullable<CompiledSchema["presence"]> = {};
	const record = expectRecord(rawPresence, '"presence" must be an object.');
	for (const scope of ["user", "shared"] as const) {
		const scopeFields = record[scope];
		if (scopeFields === undefined) continue;
		presence[scope] = compileFields(
			expectRecord(scopeFields, `Presence "${scope}" must be a field map.`),
			`presence.${scope}`,
			false,
			state,
		);
	}
	return presence;
}

/** Validates and compiles an untrusted schema into a typed field tree. */
function compileSchema(input: unknown): CompiledSchema {
	const data = expectRecord(input, "Schema file must be a JSON object.");
	const version = parseVersion(data);
	const rawStore = expectRecord(
		data.store,
		'Schema file "store" must be an object.',
	);
	const state: CompileState = { usesJsonValue: false };
	const store: CompiledSchema["store"] = {};
	for (const [collectionName, rawCollection] of Object.entries(rawStore)) {
		store[collectionName] = compileCollection(
			collectionName,
			rawCollection,
			state,
		);
	}
	const aliasError = validateRowAliases(store);
	if (aliasError) fail(aliasError);
	const actions = compileActions(data.actions, state);
	const presence = compilePresence(data.presence, state);

	// Yjs config compares raw field definitions against SDK fragments.
	const rawSchema = data as unknown as SchemaFile;
	const read = readYjsConfig(rawSchema);
	if ("error" in read) fail(read.error);
	const yjsError = validateYjsConfig(rawSchema, read);
	if (yjsError) fail(yjsError);
	const resolved = read.config.collections
		? resolveYjsCollections(read.config.collections)
		: undefined;

	return {
		version,
		store,
		actions,
		presence,
		hasActions: actions !== undefined && Object.keys(actions).length > 0,
		hasPresence: presence !== undefined,
		usesJsonValue: state.usesJsonValue,
		yjsCollections: resolved
			? {
					documents: resolved.documents,
					snapshots: resolved.snapshots,
					updates: resolved.updates,
				}
			: undefined,
		yjsAwarenessPreset: read.config.awarenessPreset,
	};
}

export function validateSchema(schemaData: unknown): string | null {
	try {
		compileSchema(schemaData);
		return null;
	} catch (err) {
		if (err instanceof SchemaError) return err.message;
		throw err;
	}
}

// Yjs schema config

interface YjsConfig {
	collections?: YjsStoreCollections;
	awarenessPreset?: YjsAwarenessPreset;
}

const YJS_CONFIG_KEYS = ["collections", "awarenessPreset"] as const;

/**
 * Presence fields each awareness preset maps, keyed by preset. A preset with
 * no presence fragment is `null`. The `Record` (not `Partial`) makes adding a
 * preset to the SDK a compile error here until the generator handles it.
 */
const AWARENESS_PRESET_SCHEMAS = {
	[PROSEMIRROR_AWARENESS_PRESET]: prosemirrorPresenceSchema,
} satisfies Record<YjsAwarenessPreset, Record<string, SchemaField> | null>;

function isYjsRole(value: string): value is YjsCollectionRole {
	return (YJS_COLLECTION_ROLES as readonly string[]).includes(value);
}

/** `metadata.zyncbase.yjs` from the schema root, validated. */
function readYjsConfig(
	schema: SchemaFile,
): { config: YjsConfig } | { error: string } {
	const metadata = schema.metadata;
	if (metadata === undefined) return { config: {} };
	if (!isRecord(metadata)) {
		return { error: '"metadata" must be an object.' };
	}
	const zyncbase = metadata.zyncbase;
	if (!isRecord(zyncbase)) return { config: {} };
	const raw = zyncbase.yjs;
	if (raw === undefined) return { config: {} };
	if (!isRecord(raw)) {
		return { error: "metadata.zyncbase.yjs must be an object." };
	}
	for (const key of Object.keys(raw)) {
		if (!(YJS_CONFIG_KEYS as readonly string[]).includes(key)) {
			return {
				error: `metadata.zyncbase.yjs has unknown key ${JSON.stringify(key)}; expected "collections" or "awarenessPreset".`,
			};
		}
	}
	const collections = readYjsCollections(raw.collections);
	if ("error" in collections) return collections;
	const awarenessPreset = readYjsAwarenessPreset(raw.awarenessPreset);
	if ("error" in awarenessPreset) return awarenessPreset;
	return {
		config: {
			collections: collections.collections,
			awarenessPreset: awarenessPreset.awarenessPreset,
		},
	};
}

/** `metadata.zyncbase.yjs.collections`, validated. */
function readYjsCollections(
	value: unknown,
): { collections?: YjsStoreCollections } | { error: string } {
	if (value === undefined) return {};
	if (!isRecord(value)) {
		return { error: "metadata.zyncbase.yjs.collections must be an object." };
	}
	for (const [role, name] of Object.entries(value)) {
		if (!isYjsRole(role)) {
			return {
				error: `metadata.zyncbase.yjs.collections has unknown role ${JSON.stringify(role)}; expected "documents", "snapshots", or "updates".`,
			};
		}
		if (typeof name !== "string" || name.length === 0) {
			return {
				error: `metadata.zyncbase.yjs.collections.${role} must be a non-empty string.`,
			};
		}
	}
	return { collections: value as YjsStoreCollections };
}

/** `metadata.zyncbase.yjs.awarenessPreset`, validated. */
function readYjsAwarenessPreset(
	value: unknown,
): { awarenessPreset?: YjsAwarenessPreset } | { error: string } {
	if (value === undefined) return {};
	const known = Object.keys(AWARENESS_PRESET_SCHEMAS);
	if (typeof value !== "string" || !known.includes(value)) {
		return {
			error: `metadata.zyncbase.yjs.awarenessPreset is ${JSON.stringify(value)}; expected ${known
				.map((preset) => JSON.stringify(preset))
				.join(" or ")}.`,
		};
	}
	return { awarenessPreset: value as YjsAwarenessPreset };
}

/** `actual` contains every key and value of `expected`; extra keys are app-owned. */
function containsJson(actual: unknown, expected: unknown): boolean {
	if (Array.isArray(expected)) {
		return (
			Array.isArray(actual) &&
			expected.every((value, index) => containsJson(actual[index], value))
		);
	}
	if (expected !== null && typeof expected === "object") {
		if (
			actual === null ||
			typeof actual !== "object" ||
			Array.isArray(actual)
		) {
			return false;
		}
		const record = actual as Record<string, unknown>;
		return Object.entries(expected).every(([key, value]) =>
			containsJson(record[key], value),
		);
	}
	return actual === expected;
}

/** The SDK field matches exactly; app-owned metadata is ignored. */
function sdkFieldMatches(
	actual: SchemaField,
	expected: YjsStoreField,
): boolean {
	const field: Record<string, unknown> = { ...actual };
	delete field.metadata;
	return containsJson(field, expected) && containsJson(expected, field);
}

/** Required fields must match the SDK; SDK-written tables cannot add any. */
function validateYjsRequired(
	prefix: string,
	role: YjsCollectionRole,
	actual: SchemaCollection,
	expected: YjsTableSchema,
): string | null {
	const required = actual.required ?? [];
	for (const field of expected.required) {
		if (!required.includes(field)) {
			return `${prefix} does not require "${field}".`;
		}
	}
	// Documents are created by the app; snapshot and update rows by the SDK,
	// which cannot supply app-required fields.
	if (role === "documents") return null;
	for (const field of required) {
		if (!expected.required.includes(field)) {
			return `${prefix} requires "${field}", which the SDK does not write.`;
		}
	}
	return null;
}

/** One resolved table must contain the SDK table; app-only entries are allowed. */
function validateYjsTable(
	role: YjsCollectionRole,
	collectionName: string,
	actual: SchemaCollection,
	expected: YjsTableSchema,
): string | null {
	const prefix = `Collection "${collectionName}" is the Yjs ${role} collection but`;
	for (const [fieldName, expectedField] of Object.entries(expected.fields)) {
		const actualField = actual.fields[fieldName];
		if (actualField === undefined) {
			return `${prefix} is missing field "${fieldName}".`;
		}
		if (!sdkFieldMatches(actualField, expectedField)) {
			return `${prefix} field "${fieldName}" is ${JSON.stringify(actualField)} instead of ${JSON.stringify(expectedField)}.`;
		}
	}
	const requiredError = validateYjsRequired(prefix, role, actual, expected);
	if (requiredError) return requiredError;
	for (const constraint of expected.unique) {
		const key = [...constraint].sort().join("|");
		const present = (actual.unique ?? []).some(
			(candidate) => [...candidate].sort().join("|") === key,
		);
		if (!present) {
			return `${prefix} is missing unique constraint [${constraint
				.map((field) => JSON.stringify(field))
				.join(", ")}].`;
		}
	}
	return null;
}

/**
 * `metadata.zyncbase.yjs` must describe tables that contain the SDK's Yjs
 * fragment and presence that contains the preset fragment. Every resolved
 * collection name is validated, including the SDK defaults for omitted roles.
 */
function validateYjsConfig(
	schema: SchemaFile,
	read: ReturnType<typeof readYjsConfig> = readYjsConfig(schema),
): string | null {
	if ("error" in read) return read.error;
	const { collections, awarenessPreset } = read.config;
	if (collections === undefined && awarenessPreset === undefined) return null;
	const collectionsError = validateYjsCollections(
		schema.store,
		collections ?? {},
	);
	if (collectionsError) return collectionsError;
	return awarenessPreset === undefined
		? null
		: validateYjsPresence(schema.presence, awarenessPreset);
}

/** Each resolved collection must exist and contain its SDK table. */
function validateYjsCollections(
	store: Record<string, SchemaCollection>,
	collections: YjsStoreCollections,
): string | null {
	const resolved = resolveYjsCollections(collections);
	let tables: Record<string, YjsTableSchema>;
	try {
		tables = yjsStoreSchema(collections);
	} catch (error) {
		return `metadata.zyncbase.yjs.collections is invalid: ${
			error instanceof Error ? error.message : String(error)
		}`;
	}
	for (const role of YJS_COLLECTION_ROLES) {
		const collectionName = resolved[role];
		const actual = Object.hasOwn(store, collectionName)
			? store[collectionName]
			: undefined;
		if (!actual) {
			return `metadata.zyncbase.yjs names "${collectionName}" as the Yjs ${role} collection, but the schema has no such collection.`;
		}
		if (actual.namespaced === false) {
			return `Collection "${collectionName}" is the Yjs ${role} collection and must be namespaced.`;
		}
		const error = validateYjsTable(
			role,
			collectionName,
			actual,
			tables[collectionName],
		);
		if (error) return error;
	}
	return null;
}

/** `presence.user` must contain the fields the preset maps. */
function validateYjsPresence(
	presence: SchemaPresence | undefined,
	preset: YjsAwarenessPreset,
): string | null {
	const expected = AWARENESS_PRESET_SCHEMAS[preset];
	if (expected === null) return null;
	const user = presence?.user;
	if (!user) {
		return `metadata.zyncbase.yjs.awarenessPreset is "${preset}" but the schema has no presence.user definition.`;
	}
	for (const [fieldName, expectedField] of Object.entries(expected)) {
		const actualField = user[fieldName];
		if (actualField === undefined) {
			return `Presence field "user.${fieldName}" is required by awarenessPreset "${preset}" but missing.`;
		}
		if (!containsJson(actualField, expectedField)) {
			return `Presence field "user.${fieldName}" is ${JSON.stringify(actualField)} instead of ${JSON.stringify(expectedField)}.`;
		}
	}
	return null;
}

// Type emitter

function emitFieldType(field: CompiledField, indent: string): string {
	if (field.type === "object") {
		if (Object.keys(field.fields).length === 0) {
			return "Record<string, unknown>";
		}
		return emitObject(field.fields, indent);
	}
	if (field.enum) {
		return field.enum.map((value) => JSON.stringify(value)).join(" | ");
	}
	return TS_TYPE_MAP[field.type];
}

/** Emits an object literal; members are optional unless marked required at compile time. */
function emitObject(
	fields: Record<string, CompiledField>,
	indent: string,
): string {
	const innerIndent = `${indent}\t`;
	const lines: string[] = ["{"];
	for (const [fieldName, field] of Object.entries(fields)) {
		const optMark = field.required ? "" : "?";
		lines.push(
			`${innerIndent}${fieldName}${optMark}: ${emitFieldType(field, innerIndent)};`,
		);
	}
	lines.push(`${indent}}`);
	return lines.join("\n");
}

function emitZyncBaseSchema(
	store: Record<string, { fields: Record<string, CompiledField> }>,
): string {
	// Type alias, not interface: declaration merging must not fork the schema.
	const lines: string[] = ["export type ZyncBaseSchema = {"];
	for (const [collectionName, collection] of Object.entries(store)) {
		lines.push(
			`\t${collectionName}: ${Object.keys(collection.fields).length === 0 ? "Record<never, never>" : emitObject(collection.fields, "\t")};`,
		);
	}
	lines.push("};");
	return lines.join("\n");
}

function emitActions(actions: NonNullable<CompiledSchema["actions"]>): string {
	const lines: string[] = ["export type ZyncBaseActions = {"];
	for (const [name, action] of Object.entries(actions)) {
		// `returns: null` marks an async action: `call` resolves on admission.
		const returns = action.returns
			? emitObject(action.returns, "\t\t")
			: "undefined";
		const params =
			Object.keys(action.params).length > 0
				? emitObject(action.params, "\t\t")
				: "Record<string, never>";
		lines.push(`\t${name}: {`);
		lines.push(`\t\tparams: ${params};`);
		lines.push(`\t\treturns: ${returns};`);
		lines.push("\t};");
	}
	lines.push("};");
	return lines.join("\n");
}

function emitPresence(
	presence: NonNullable<CompiledSchema["presence"]>,
): string {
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

function emitRowAliases(store: Record<string, unknown>): string {
	const lines: string[] = [
		"/** Stored row type for collection `C` (schema fields plus system columns). */",
		"export type AppRowOf<C extends keyof ZyncBaseSchema> = DocumentRowOf<",
		"\tZyncBaseSchema,",
		"\tC",
		">;",
	];
	for (const collectionName of Object.keys(store)) {
		lines.push(
			`export type ${rowAlias(collectionName)} = DocumentRowOf<ZyncBaseSchema, ${JSON.stringify(collectionName)}>;`,
		);
	}
	return lines.join("\n");
}

const CONSTRAINT_KEYS = [
	"minLength",
	"maxLength",
	"minimum",
	"maximum",
	"pattern",
	"format",
] as const;
type ConstraintValue = number | string;

/**
 * Walks a field map, keeping `pick` values for leaves and recursing into object
 * fields. Branches with nothing to keep are pruned.
 */
function collectTree(
	fields: Record<string, CompiledField>,
	pick: (field: CompiledField) => unknown,
): Record<string, unknown> {
	const out: Record<string, unknown> = {};
	for (const [fieldName, field] of Object.entries(fields)) {
		if (field.type === "object") {
			const nested = collectTree(field.fields, pick);
			if (Object.keys(nested).length > 0) out[fieldName] = nested;
			continue;
		}
		const value = pick(field);
		if (value !== undefined) out[fieldName] = value;
	}
	return out;
}

function hasEntries(value: Record<string, unknown>): boolean {
	return Object.keys(value).length > 0;
}

function collectSections(
	schema: CompiledSchema,
	pick: (field: CompiledField) => unknown,
): Record<string, unknown> | null {
	const store = collectStoreSections(schema.store, pick);
	const actions = collectActionSections(schema.actions, pick);
	const presence = collectPresenceSections(schema.presence, pick);
	const out: Record<string, unknown> = {};
	if (hasEntries(store)) out.store = store;
	if (hasEntries(actions)) out.actions = actions;
	if (hasEntries(presence)) out.presence = presence;
	return hasEntries(out) ? out : null;
}

function collectStoreSections(
	store: CompiledSchema["store"],
	pick: (field: CompiledField) => unknown,
): Record<string, unknown> {
	const out: Record<string, unknown> = {};
	for (const [name, collection] of Object.entries(store)) {
		const tree = collectTree(collection.fields, pick);
		if (hasEntries(tree)) out[name] = tree;
	}
	return out;
}

function collectActionSections(
	actions: CompiledSchema["actions"],
	pick: (field: CompiledField) => unknown,
): Record<string, unknown> {
	const out: Record<string, unknown> = {};
	for (const [name, action] of Object.entries(actions ?? {})) {
		const params = collectTree(action.params, pick);
		const returns = action.returns ? collectTree(action.returns, pick) : {};
		const entry: Record<string, unknown> = {};
		if (hasEntries(params)) entry.params = params;
		if (hasEntries(returns)) entry.returns = returns;
		if (hasEntries(entry)) out[name] = entry;
	}
	return out;
}

function collectPresenceSections(
	presence: CompiledSchema["presence"],
	pick: (field: CompiledField) => unknown,
): Record<string, unknown> {
	const out: Record<string, unknown> = {};
	for (const scope of ["user", "shared"] as const) {
		const fields = presence?.[scope];
		if (!fields) continue;
		const tree = collectTree(fields, pick);
		if (hasEntries(tree)) out[scope] = tree;
	}
	return out;
}

function collectEnums(schema: CompiledSchema): Record<string, unknown> | null {
	return collectSections(schema, (field) =>
		field.type === "object" ? undefined : field.enum,
	);
}

function collectLimits(schema: CompiledSchema): Record<string, unknown> | null {
	return collectSections(schema, (field) =>
		field.type === "object" ? undefined : field.limits,
	);
}

/** Visual width, counting one tab as two columns like Biome's formatter. */
function visualWidth(text: string): number {
	let width = 0;
	for (const char of text) width += char === "\t" ? 2 : 1;
	return width;
}

function formatKey(key: string): string {
	return IDENTIFIER.test(key) ? key : JSON.stringify(key);
}

function inlineConst(value: unknown): string {
	if (Array.isArray(value)) {
		return `[${value.map(inlineConst).join(", ")}]`;
	}
	if (value !== null && typeof value === "object") {
		const entries = Object.entries(value).map(
			([key, entry]) => `${formatKey(key)}: ${inlineConst(entry)}`,
		);
		return `{ ${entries.join(", ")} }`;
	}
	if (typeof value === "string") return JSON.stringify(value);
	return String(value);
}

/**
 * Formats a const literal like Biome: one line when it fits `LINE_WIDTH`,
 * otherwise one member per line with tab indentation and trailing commas.
 */
function formatConst(value: unknown, indent: string, column: number): string {
	const inline = inlineConst(value);
	if (column + inline.length <= LINE_WIDTH) return inline;
	if (Array.isArray(value)) return formatConstArray(value, indent);
	if (value !== null && typeof value === "object") {
		return formatConstObject(value as Record<string, unknown>, indent);
	}
	return inline;
}

function formatConstArray(value: readonly unknown[], indent: string): string {
	const inner = `${indent}\t`;
	const items = value.map(
		(item) => `${inner}${formatConst(item, inner, visualWidth(inner))},`,
	);
	return `[\n${items.join("\n")}\n${indent}]`;
}

function formatConstObject(
	value: Record<string, unknown>,
	indent: string,
): string {
	const inner = `${indent}\t`;
	const entries = Object.entries(value).map(([key, entry]) => {
		const prefix = `${inner}${formatKey(key)}: `;
		return `${prefix}${formatConst(entry, inner, visualWidth(prefix))},`;
	});
	return `{\n${entries.join("\n")}\n${indent}}`;
}

function emitConst(
	name: string,
	description: string,
	value: Record<string, unknown>,
): string {
	const header = `export const ${name} = `;
	const suffix = " as const;";
	const inline = inlineConst(value);
	const literal =
		visualWidth(header) + inline.length + suffix.length <= LINE_WIDTH
			? inline
			: formatConst(value, "", visualWidth(header));
	return [`/** ${description} */`, `${header}${literal}${suffix}`].join("\n");
}

/** Generate the full types output for a compiled schema. */
function emitTypes(model: CompiledSchema): string {
	const { store, actions, presence } = model;
	const parts: string[] = [
		"// Auto-generated by bunx -p @zyncbase/client zyncbase-generate. Do not edit manually.",
		"",
	];

	const imports = [
		"\ttype BatchOperation,",
		"\ttype ClientOptions,",
		"\tcreateClient,",
		"\ttype DocumentRowOf,",
		...(model.usesJsonValue ? ["\ttype JsonValue,"] : []),
		"\ttype ZyncBaseClient,",
	];
	parts.push("import {", ...imports, '} from "@zyncbase/client";', "");

	parts.push(
		"/** The schema `version` these types describe. Compare it with `client.schemaVersion`. */",
		`export const schemaVersion = ${JSON.stringify(model.version)};`,
		"",
	);
	parts.push(emitZyncBaseSchema(store), "");
	parts.push(emitRowAliases(store), "");

	if (model.hasActions && actions !== undefined) {
		parts.push(emitActions(actions), "");
	}
	if (presence) {
		parts.push(emitPresence(presence), "");
	}

	const enums = collectEnums(model);
	if (enums) {
		parts.push(
			emitConst("enums", "Valid enum values declared in `schema.json`.", enums),
			"",
		);
	}
	const limits = collectLimits(model);
	if (limits) {
		parts.push(
			emitConst(
				"limits",
				"Field validation constraints declared in `schema.json`.",
				limits,
			),
			"",
		);
	}
	if (model.yjsCollections) {
		parts.push(
			emitConst(
				"yjsCollections",
				"Yjs collection names declared by `metadata.zyncbase.yjs.collections` in `schema.json`.",
				model.yjsCollections,
			),
			"",
		);
	}
	if (model.yjsAwarenessPreset !== undefined) {
		parts.push(
			"/** Awareness preset declared by `metadata.zyncbase.yjs.awarenessPreset` in `schema.json`. */",
			`export const yjsAwarenessPreset = ${JSON.stringify(model.yjsAwarenessPreset)} as const;`,
			"",
		);
	}

	parts.push(
		emitAppClient([
			"ZyncBaseSchema",
			model.hasActions ? "ZyncBaseActions" : "never",
			presence ? "ZyncBasePresence" : "never",
		]),
		"",
		"/** A batch operation typed by this schema. */",
		"export type AppBatchOperation = BatchOperation<ZyncBaseSchema>;",
		"",
	);

	return parts.join("\n");
}

/** Generate the full types output for a schema. */
export function generateTypes(schema: SchemaFile): string {
	return emitTypes(compileSchema(schema));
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

interface BindingFlags {
	hasActions: boolean;
	hasPresence: boolean;
}

/** Shape flags derived from raw schema input for the public bindings helpers. */
function rawBindingFlags(schema: SchemaFile): BindingFlags {
	return {
		hasActions:
			schema.actions !== undefined && Object.keys(schema.actions).length > 0,
		hasPresence: Boolean(schema.presence),
	};
}

/** Factory type arguments shared by both bindings emitters. */
function bindingTypes({ hasActions, hasPresence }: BindingFlags): {
	typeNames: string[];
	typeArgs: string[];
} {
	const typeNames = [
		...(hasActions ? ["ZyncBaseActions"] : []),
		...(hasPresence ? ["ZyncBasePresence"] : []),
		"ZyncBaseSchema",
	];
	const typeArgs = [
		"ZyncBaseSchema",
		hasActions ? "ZyncBaseActions" : "never",
		hasPresence ? "ZyncBasePresence" : "never",
	];
	// Trailing `never` arguments are the defaults.
	while (typeArgs.length > 1 && typeArgs.at(-1) === "never") typeArgs.pop();
	return { typeNames, typeArgs };
}

function bindingsTypeImport(
	typeNames: string[],
	schemaTypesImport: string,
): string {
	const specifier = JSON.stringify(schemaTypesImport);
	const inlineImport = `import type { ${typeNames.join(", ")} } from ${specifier};`;
	return inlineImport.length <= LINE_WIDTH
		? inlineImport
		: [
				"import type {",
				typeNames.map((name) => `\t${name},`).join("\n"),
				`} from ${specifier};`,
			].join("\n");
}

function emitReactBindings(
	flags: BindingFlags,
	schemaTypesImport: string,
): string {
	const { typeNames, typeArgs } = bindingTypes(flags);
	const hooks = [
		"ZyncBaseProvider",
		"useClient",
		"useQuery",
		"useListen",
		...(flags.hasActions ? ["useAction"] : []),
		...(flags.hasPresence ? ["usePresence"] : []),
		"useSyncStatus",
	];

	return [
		'"use client";',
		"// Auto-generated by bunx -p @zyncbase/client zyncbase-generate. Do not edit manually.",
		"",
		'import { createZyncBaseReact } from "@zyncbase/client/react";',
		bindingsTypeImport(typeNames, schemaTypesImport),
		"",
		"export const {",
		hooks.map((hook) => `\t${hook},`).join("\n"),
		`} = createZyncBaseReact<${typeArgs.join(", ")}>();`,
		"",
	].join("\n");
}

/** Generate a `"use client"` React bindings module for a schema. */
export function generateReactBindings(
	schema: SchemaFile,
	schemaTypesImport: string,
): string {
	return emitReactBindings(rawBindingFlags(schema), schemaTypesImport);
}

function emitSolidBindings(
	flags: BindingFlags,
	schemaTypesImport: string,
): string {
	const { typeNames, typeArgs } = bindingTypes(flags);
	const bindings = [
		"ZyncBaseProvider",
		"useClient",
		"createQuery",
		"createListen",
		...(flags.hasActions ? ["createAction"] : []),
		...(flags.hasPresence ? ["createPresence"] : []),
		"createSyncStatus",
	];

	return [
		"// Auto-generated by bunx -p @zyncbase/client zyncbase-generate. Do not edit manually.",
		"",
		'import { createZyncBaseSolid } from "@zyncbase/client/solid";',
		bindingsTypeImport(typeNames, schemaTypesImport),
		"",
		"export const {",
		bindings.map((binding) => `\t${binding},`).join("\n"),
		`} = createZyncBaseSolid<${typeArgs.join(", ")}>();`,
		"",
	].join("\n");
}

/** Generate a Solid bindings module for a schema. */
export function generateSolidBindings(
	schema: SchemaFile,
	schemaTypesImport: string,
): string {
	return emitSolidBindings(rawBindingFlags(schema), schemaTypesImport);
}

export type {
	SchemaAction,
	SchemaCollection,
	SchemaField,
	SchemaFile,
	SchemaPresence,
};

// Main

async function loadAndGenerate(
	schemaPath: string,
): Promise<
	| { ok: true; model: CompiledSchema; content: string }
	| { ok: false; error: string }
> {
	let raw: unknown;
	try {
		raw = JSON.parse(await readFile(schemaPath, "utf8"));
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

	let model: CompiledSchema;
	try {
		model = compileSchema(raw);
	} catch (err) {
		if (err instanceof SchemaError) return { ok: false, error: err.message };
		throw err;
	}
	return { ok: true, model, content: emitTypes(model) };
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
					emitReactBindings(
						result.model,
						resolveSchemaTypesImport(args.out, args.react),
					),
				);
				process.stdout.write(`Regenerated ${args.react}\n`);
			}
			if (args.solid !== null) {
				await writeOutput(
					args.solid,
					emitSolidBindings(
						result.model,
						resolveSchemaTypesImport(args.out, args.solid),
					),
				);
				process.stdout.write(`Regenerated ${args.solid}\n`);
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

// biome-ignore lint/complexity/noExcessiveCognitiveComplexity: flat CLI output plumbing for types plus optional framework bindings.
export async function generate(argv: string[]): Promise<number> {
	const args = parseArgs(argv);
	if (!args) {
		process.stderr.write(
			"Usage: bunx -p @zyncbase/client zyncbase-generate --schema <path> --out <path> [--react <path>] [--solid <path>] [--check] [--watch]\n",
		);
		return 1;
	}

	const result = await loadAndGenerate(args.schema);
	if (!result.ok) {
		process.stderr.write(`Error: ${result.error}\n`);
		return 1;
	}
	const reactContent =
		args.react === null
			? null
			: emitReactBindings(
					result.model,
					resolveSchemaTypesImport(args.out, args.react),
				);
	const solidContent =
		args.solid === null
			? null
			: emitSolidBindings(
					result.model,
					resolveSchemaTypesImport(args.out, args.solid),
				);

	if (args.check) {
		const rerun = `bunx -p @zyncbase/client zyncbase-generate --schema ${args.schema} --out ${args.out}${args.react === null ? "" : ` --react ${args.react}`}${args.solid === null ? "" : ` --solid ${args.solid}`}`;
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
		if (args.solid !== null && solidContent !== null) {
			await checkFile(args.solid, solidContent);
		}
		return stale ? 1 : 0;
	}

	await writeOutput(args.out, result.content);
	process.stdout.write(`Generated ${args.out}\n`);
	if (args.react !== null && reactContent !== null) {
		await writeOutput(args.react, reactContent);
		process.stdout.write(`Generated ${args.react}\n`);
	}
	if (args.solid !== null && solidContent !== null) {
		await writeOutput(args.solid, solidContent);
		process.stdout.write(`Generated ${args.solid}\n`);
	}

	if (args.watch) watchSchema(args);
	return 0;
}
