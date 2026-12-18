#!/usr/bin/env node
// CLI type generator (runs under Node and Bun).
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

// ─── Validation ───────────────────────────────────────────────────────────────

const TS_TYPE_MAP: Record<Exclude<SchemaField["type"], "object">, string> = {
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
function validateRowAliases(
	store: Record<string, SchemaCollection>,
): string | null {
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

	const aliasError = validateRowAliases(schemaData.store);
	if (aliasError) return aliasError;

	const actionError = validateActions(schemaData.actions);
	if (actionError) return actionError;

	const presenceError = validatePresence(schemaData.presence);
	if (presenceError) return presenceError;

	return validateYjsConfig(schemaData);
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

		const constraintError = validateConstraints(context, fieldName, field);
		if (constraintError) return constraintError;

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

function constraintApplicabilityError(
	context: string,
	fieldName: string,
	field: SchemaField,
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
	return `Field "${context}.${fieldName}" cannot use "${incompatible[0]}" on type "${field.type}".`;
}

// biome-ignore lint/complexity/noExcessiveCognitiveComplexity: mirrors the schema grammar constraint rules.
function validateConstraints(
	context: string,
	fieldName: string,
	field: SchemaField,
): string | null {
	for (const key of ["minLength", "maxLength", "minimum", "maximum"] as const) {
		const value = field[key];
		if (
			value !== undefined &&
			(typeof value !== "number" || !Number.isFinite(value))
		) {
			return `Field "${context}.${fieldName}" has a non-numeric "${key}".`;
		}
	}
	for (const key of ["pattern", "format"] as const) {
		const value = field[key];
		if (value !== undefined && typeof value !== "string") {
			return `Field "${context}.${fieldName}" has a non-string "${key}".`;
		}
	}

	const applicabilityError = constraintApplicabilityError(
		context,
		fieldName,
		field,
	);
	if (applicabilityError) return applicabilityError;

	// shortcut: pattern and format are not compiled here because the server's
	// regex engine is not JS RegExp. The server remains authoritative for both.
	for (const key of ["minLength", "maxLength"] as const) {
		const value = field[key];
		if (value !== undefined && (!Number.isInteger(value) || value < 0)) {
			return `Field "${context}.${fieldName}" has a negative or non-integer "${key}".`;
		}
	}
	if (
		field.minLength !== undefined &&
		field.maxLength !== undefined &&
		field.minLength > field.maxLength
	) {
		return `Field "${context}.${fieldName}" has "minLength" greater than "maxLength".`;
	}
	if (
		field.type === "integer" &&
		((field.minimum !== undefined && !Number.isInteger(field.minimum)) ||
			(field.maximum !== undefined && !Number.isInteger(field.maximum)))
	) {
		return `Field "${context}.${fieldName}" has a non-integer bound on type "integer".`;
	}
	if (
		field.minimum !== undefined &&
		field.maximum !== undefined &&
		field.minimum > field.maximum
	) {
		return `Field "${context}.${fieldName}" has "minimum" greater than "maximum".`;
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
		const field: SchemaField | undefined = current?.[path[i]];
		if (!field) return false;
		if (i === path.length - 1) return field.type !== "object";
		if (field.type !== "object" || !field.fields) return false;
		current = field.fields;
	}
	return false;
}

// ─── Yjs schema config ───────────────────────────────────────────────────────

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

function isRecord(value: unknown): value is Record<string, unknown> {
	return typeof value === "object" && value !== null && !Array.isArray(value);
}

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
function validateYjsConfig(schema: SchemaFile): string | null {
	const read = readYjsConfig(schema);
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
			`\t${collectionName}: ${Object.keys(collection.fields).length === 0 ? "Record<never, never>" : emitObject(collection.fields, "\t", required)};`,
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

function emitRowAliases(store: Record<string, SchemaCollection>): string {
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
type ConstraintKey = (typeof CONSTRAINT_KEYS)[number];
type ConstraintValue = number | string;

/** Constraint object for one field, or null when it declares none. */
function fieldConstraints(
	field: SchemaField,
): Partial<Record<ConstraintKey, ConstraintValue>> | null {
	let out: Partial<Record<ConstraintKey, ConstraintValue>> | null = null;
	for (const key of CONSTRAINT_KEYS) {
		const value = field[key];
		if (value === undefined) continue;
		out ??= {};
		out[key] = value;
	}
	return out;
}

/**
 * Walks a field map, keeping `pick` values for leaves and recursing into object
 * fields. Branches with nothing to keep are pruned.
 */
function collectTree(
	fields: Record<string, SchemaField>,
	pick: (field: SchemaField) => unknown,
): Record<string, unknown> {
	const out: Record<string, unknown> = {};
	for (const [fieldName, field] of Object.entries(fields)) {
		if (field.type === "object" && field.fields) {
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
	schema: SchemaFile,
	pick: (field: SchemaField) => unknown,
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
	store: Record<string, SchemaCollection>,
	pick: (field: SchemaField) => unknown,
): Record<string, unknown> {
	const out: Record<string, unknown> = {};
	for (const [name, collection] of Object.entries(store)) {
		const tree = collectTree(collection.fields, pick);
		if (hasEntries(tree)) out[name] = tree;
	}
	return out;
}

function collectActionSections(
	actions: Record<string, SchemaAction> | undefined,
	pick: (field: SchemaField) => unknown,
): Record<string, unknown> {
	const out: Record<string, unknown> = {};
	for (const [name, action] of Object.entries(actions ?? {})) {
		const params = action.params ? collectTree(action.params, pick) : {};
		const returns = action.returns ? collectTree(action.returns, pick) : {};
		const entry: Record<string, unknown> = {};
		if (hasEntries(params)) entry.params = params;
		if (hasEntries(returns)) entry.returns = returns;
		if (hasEntries(entry)) out[name] = entry;
	}
	return out;
}

function collectPresenceSections(
	presence: SchemaPresence | undefined,
	pick: (field: SchemaField) => unknown,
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

function collectEnums(schema: SchemaFile): Record<string, unknown> | null {
	return collectSections(schema, (field) =>
		field.enum && field.enum.length > 0 ? field.enum : undefined,
	);
}

function collectLimits(schema: SchemaFile): Record<string, unknown> | null {
	return collectSections(
		schema,
		(field) => fieldConstraints(field) ?? undefined,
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
		"\ttype DocumentRowOf,",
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
	parts.push(emitRowAliases(store), "");

	if (hasActions) {
		parts.push(emitActions(actions), "");
	}
	if (presence) {
		parts.push(emitPresence(presence), "");
	}

	const enums = collectEnums(schema);
	if (enums) {
		parts.push(
			emitConst("enums", "Valid enum values declared in `schema.json`.", enums),
			"",
		);
	}
	const limits = collectLimits(schema);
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
	const yjs = readYjsConfig(schema);
	if ("error" in yjs) throw new Error(yjs.error);
	if (yjs.config.collections !== undefined) {
		const resolved = resolveYjsCollections(yjs.config.collections);
		parts.push(
			emitConst(
				"yjsCollections",
				"Yjs collection names declared by `metadata.zyncbase.yjs.collections` in `schema.json`.",
				{
					documents: resolved.documents,
					snapshots: resolved.snapshots,
					updates: resolved.updates,
				},
			),
			"",
		);
	}
	if (yjs.config.awarenessPreset !== undefined) {
		parts.push(
			"/** Awareness preset declared by `metadata.zyncbase.yjs.awarenessPreset` in `schema.json`. */",
			`export const yjsAwarenessPreset = ${JSON.stringify(yjs.config.awarenessPreset)} as const;`,
			"",
		);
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

/** Schema shape flags and factory type arguments shared by both bindings emitters. */
function bindingsShape(schema: SchemaFile): {
	hasActions: boolean;
	hasPresence: boolean;
	typeNames: string[];
	typeArgs: string[];
} {
	const hasActions =
		schema.actions !== undefined && Object.keys(schema.actions).length > 0;
	const hasPresence = Boolean(schema.presence);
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
	return { hasActions, hasPresence, typeNames, typeArgs };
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

/** Generate a `"use client"` React bindings module for a schema. */
export function generateReactBindings(
	schema: SchemaFile,
	schemaTypesImport: string,
): string {
	const { hasActions, hasPresence, typeNames, typeArgs } =
		bindingsShape(schema);
	const hooks = [
		"ZyncBaseProvider",
		"useClient",
		"useQuery",
		"useListen",
		...(hasActions ? ["useAction"] : []),
		...(hasPresence ? ["usePresence"] : []),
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

/** Generate a Solid bindings module for a schema. */
export function generateSolidBindings(
	schema: SchemaFile,
	schemaTypesImport: string,
): string {
	const { hasActions, hasPresence, typeNames, typeArgs } =
		bindingsShape(schema);
	const bindings = [
		"ZyncBaseProvider",
		"useClient",
		"createQuery",
		"createListen",
		...(hasActions ? ["createAction"] : []),
		...(hasPresence ? ["createPresence"] : []),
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
			if (args.solid !== null) {
				await writeOutput(
					args.solid,
					generateSolidBindings(
						result.schema,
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
export async function generate(argv: string[]): Promise<void> {
	const args = parseArgs(argv);
	if (!args) {
		process.stderr.write(
			"Usage: bunx -p @zyncbase/client zyncbase-generate --schema <path> --out <path> [--react <path>] [--solid <path>] [--check] [--watch]\n",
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
	const solidContent =
		args.solid === null
			? null
			: generateSolidBindings(
					result.schema,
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
		if (stale) process.exit(1);
		return;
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
}

// Run when invoked directly
if (import.meta.main) {
	await generate(process.argv.slice(2));
}
