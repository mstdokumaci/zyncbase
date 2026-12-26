import { describe, expect, setDefaultTimeout, spyOn, test } from "bun:test";
import { spawnSync } from "node:child_process";
import * as fs from "node:fs";
import * as os from "node:os";
import * as path from "node:path";
import { pathToFileURL } from "node:url";

import { prosemirrorPresenceSchema } from "../src/yjs/prosemirror";
import { yjsStoreSchema } from "../src/yjs/storage";
import {
	generate,
	generateReactBindings,
	generateSolidBindings,
	generateTypes,
	resolveSchemaTypesImport,
	type SchemaFile,
	serialQueue,
	validateSchema,
} from "./generate";

// tsc spawns are slow: give the compile test plenty of time
setDefaultTimeout(120_000);

const sampleSchema: SchemaFile = {
	version: "1.0.0",
	store: {
		users: {
			unique: [["profile.handle"]],
			fields: {
				name: { type: "string", minLength: 1, maxLength: 24 },
				score: { type: "integer", minimum: 0, maximum: 100 },
				role: { type: "string", enum: ["admin", "player"] },
				tags: { type: "array" },
				profile: {
					type: "object",
					fields: {
						handle: { type: "string", maxLength: 32 },
						address: {
							type: "object",
							fields: { city: { type: "string", minLength: 1 } },
						},
					},
				},
			},
		},
		chunks: {
			required: ["color_indexes", "label"],
			unique: [["label"]],
			fields: {
				color_indexes: { type: "bytes" },
				label: { type: "string" },
				meta: {
					type: "object",
					fields: { created: { type: "integer" } },
				},
			},
		},
		notes: {
			fields: { text: { type: "string" } },
		},
		stats: {
			fields: {
				total: { type: "integer" },
				detail: {
					type: "object",
					fields: { total: { type: "string" } },
				},
			},
		},
	},
	actions: {
		player_join: {
			params: {
				name: { type: "string" },
				country_id: { type: "integer" },
				session_id: { type: "string" },
			},
			required: ["name", "country_id", "session_id"],
			returns: {
				user_id: { type: "string" },
				slot: { type: "integer" },
				x: { type: "integer" },
				y: { type: "integer" },
			},
		},
		player_move: {
			params: {
				direction: {
					type: "string",
					enum: ["idle", "up", "down", "left", "right"],
				},
				seq: { type: "integer" },
			},
			required: ["direction", "seq"],
			returns: null,
		},
	},
	presence: {
		user: {
			status: { type: "string", enum: ["active", "idle"] },
			name: { type: "string" },
		},
		shared: { slide: { type: "integer" } },
	},
};

function generateSample(): string {
	return generateTypes(sampleSchema);
}

describe("generateTypes", () => {
	test("emits fieldless collections as empty records", () => {
		const output = generateTypes({
			version: "1.0.0",
			store: { users: { fields: {} } },
		});

		expect(output).toContain("\tusers: Record<never, never>;");
	});

	test("exports the schema version", () => {
		expect(generateSample()).toContain('export const schemaVersion = "1.0.0";');
	});

	test("emits required, optional, nested, bytes, array, and enum fields", () => {
		const output = generateSample();

		expect(output).toContain("export type ZyncBaseSchema = {");
		expect(output).toContain("\ttype JsonValue,\n");
		expect(output).toContain("color_indexes: Uint8Array;");
		expect(output).toContain("tags?: JsonValue[];");
		expect(output).toContain('role?: "admin" | "player";');
		expect(output).toContain("label: string;");
		expect(output).toContain("name?: string;");
		expect(output).toContain("handle?: string;");
		expect(output).toContain("city?: string;");
		expect(output).not.toContain("ValidPaths");
	});

	test("emits nested required leaf paths as non-optional with their parent object", () => {
		const output = generateTypes({
			version: "1.0.0",
			store: {
				profiles: {
					required: ["address.city"],
					fields: {
						address: {
							type: "object",
							fields: {
								city: { type: "string" },
								zip: { type: "string" },
							},
						},
					},
				},
			},
		});
		expect(output).toContain(
			"\t\taddress: {\n\t\t\tcity: string;\n\t\t\tzip?: string;\n\t\t};",
		);
	});

	test("emits nested action params required paths and all return fields required", () => {
		const output = generateTypes({
			version: "1.0.0",
			store: {},
			actions: {
				locate: {
					params: {
						address: {
							type: "object",
							fields: {
								city: { type: "string" },
								zip: { type: "string" },
							},
						},
					},
					required: ["address.city"],
					returns: {
						position: {
							type: "object",
							fields: {
								lat: { type: "number" },
								lng: { type: "number" },
							},
						},
					},
				},
			},
		});
		expect(output).toContain(
			"\t\t\taddress: {\n\t\t\t\tcity: string;\n\t\t\t\tzip?: string;\n\t\t\t};",
		);
		expect(output).toContain(
			"\t\t\tposition: {\n\t\t\t\tlat: number;\n\t\t\t\tlng: number;\n\t\t\t};",
		);
	});

	test("throws on invalid schema instead of emitting unknown types", () => {
		expect(() =>
			generateTypes({
				version: "1.0.0",
				store: { a: { fields: { x: { type: "uuid" } } } },
			} as unknown as SchemaFile),
		).toThrow('unsupported type "uuid"');
	});

	test("emits typed actions with enums and void returns", () => {
		const output = generateSample();

		expect(output).toContain("export type ZyncBaseActions = {");
		expect(output).toContain("name: string;");
		expect(output).toContain(
			'direction: "idle" | "up" | "down" | "left" | "right";',
		);
		expect(output).toContain("returns: undefined;");
		expect(output).toContain("user_id: string;");
	});

	test("emits typed presence scopes", () => {
		const output = generateSample();

		expect(output).toContain("export type ZyncBasePresence = {");
		expect(output).toContain('status?: "active" | "idle";');
		expect(output).toContain("slide?: number;");
	});

	test("emits AppRowOf and one alias per collection", () => {
		const output = generateSample();

		expect(output).toContain(
			"export type AppRowOf<C extends keyof ZyncBaseSchema> = DocumentRowOf<",
		);
		expect(output).toContain(
			'export type UsersRow = DocumentRowOf<ZyncBaseSchema, "users">;',
		);
		// A collection named `app` must not collide with the generic helper.
		const app = generateTypes({
			version: "1.0.0",
			store: { app: { fields: { x: { type: "string" } } } },
		});
		expect(app).toContain(
			"export type AppRowOf<C extends keyof ZyncBaseSchema> = DocumentRowOf<",
		);
		expect(app).toContain(
			'export type AppRow = DocumentRowOf<ZyncBaseSchema, "app">;',
		);
		expect(output).toContain(
			'export type ChunksRow = DocumentRowOf<ZyncBaseSchema, "chunks">;',
		);
		// No lossy singularization.
		const plural = generateTypes({
			version: "1.0.0",
			store: {
				countries: { fields: { name: { type: "string" } } },
				country_chunks: { fields: { id: { type: "string" } } },
			},
		});
		expect(plural).toContain(
			'export type CountriesRow = DocumentRowOf<ZyncBaseSchema, "countries">;',
		);
		expect(plural).toContain(
			'export type CountryChunksRow = DocumentRowOf<ZyncBaseSchema, "country_chunks">;',
		);
	});

	test("emits enums from store, actions, and presence", () => {
		const output = generateSample();

		expect(output).toContain(
			"/** Valid enum values declared in `schema.json`. */",
		);
		expect(output).toContain("export const enums = {");
		expect(output).toContain(
			'store: { users: { role: ["admin", "player"] } },',
		);
		expect(output).toContain(
			'params: { direction: ["idle", "up", "down", "left", "right"] },',
		);
		expect(output).toContain(
			'presence: { user: { status: ["active", "idle"] } },',
		);
	});

	test("omits enums when no field declares one", () => {
		const output = generateTypes({
			version: "1.0.0",
			store: { notes: { fields: { text: { type: "string" } } } },
		});

		expect(output).not.toContain("export const enums");
	});

	test("emits limits from every schema section", () => {
		const output = generateSample();

		expect(output).toContain(
			"/** Field validation constraints declared in `schema.json`. */",
		);
		expect(output).toContain("export const limits = {");
		expect(output).toContain("name: { minLength: 1, maxLength: 24 },");
		expect(output).toContain("score: { minimum: 0, maximum: 100 },");
		expect(output).toContain("address: { city: { minLength: 1 } },");
		// Fields without constraints are pruned.
		expect(output).not.toContain("tags:");
	});

	test("omits limits when no field declares one", () => {
		const output = generateTypes({
			version: "1.0.0",
			store: { notes: { fields: { text: { type: "string" } } } },
		});

		expect(output).not.toContain("export const limits");
	});

	test("keeps narrow constant literals inline and widens with indentation", () => {
		const output = generateTypes({
			version: "1.0.0",
			store: {
				a: {
					fields: { w: { type: "integer", minimum: 0, maximum: 10 } },
				},
			},
		});
		expect(output).toContain(
			"export const limits = { store: { a: { w: { minimum: 0, maximum: 10 } } } } as const;",
		);

		const wide = generateTypes({
			version: "1.0.0",
			store: {
				very_long_collection_name: {
					fields: {
						very_long_field_name: { type: "string", minLength: 1 },
					},
				},
			},
		});
		expect(wide).toContain(
			[
				"export const limits = {",
				"\tstore: {",
				"\t\tvery_long_collection_name: { very_long_field_name: { minLength: 1 } },",
				"\t},",
				"} as const;",
			].join("\n"),
		);
	});

	test("emits a typed client alias and factory", () => {
		expect(generateSample()).toContain(
			"export type AppClient = ZyncBaseClient<\n\tZyncBaseSchema,\n\tZyncBaseActions,\n\tZyncBasePresence\n>;",
		);
		expect(generateSample()).toContain(
			"export function createAppClient(options: ClientOptions): AppClient {",
		);
		// Missing actions keep their position; trailing defaults are dropped.
		const storeOnly = generateTypes({ ...sampleSchema, actions: undefined });
		expect(storeOnly).toContain(
			"export type AppClient = ZyncBaseClient<ZyncBaseSchema, never, ZyncBasePresence>;",
		);
		const bare = generateTypes({
			version: "1.0.0",
			store: { notes: { fields: { text: { type: "string" } } } },
		});
		expect(bare).toContain(
			"export type AppClient = ZyncBaseClient<ZyncBaseSchema>;",
		);
	});
});

describe("generateReactBindings", () => {
	const header = `"use client";
// Auto-generated by bunx -p @zyncbase/client zyncbase-generate. Do not edit manually.

import { createZyncBaseReact } from "@zyncbase/client/react";`;

	test("emits every typed hook for actions and presence", () => {
		expect(
			generateReactBindings(sampleSchema, "./schema-types"),
		).toBe(`${header}
import type {
	ZyncBaseActions,
	ZyncBasePresence,
	ZyncBaseSchema,
} from "./schema-types";

export const {
	ZyncBaseProvider,
	useClient,
	useQuery,
	useListen,
	useAction,
	usePresence,
	useSyncStatus,
} = createZyncBaseReact<ZyncBaseSchema, ZyncBaseActions, ZyncBasePresence>();
`);
	});

	test("keeps never in the middle when only presence is typed", () => {
		const output = generateReactBindings(
			{ ...sampleSchema, actions: undefined },
			"./schema-types",
		);

		expect(output).toContain(
			'import type { ZyncBasePresence, ZyncBaseSchema } from "./schema-types";',
		);
		expect(output).toContain(
			"} = createZyncBaseReact<ZyncBaseSchema, never, ZyncBasePresence>();",
		);
		expect(output).toContain("\tusePresence,\n");
		expect(output).not.toContain("\tuseAction,\n");
	});

	test("drops trailing never for actions only", () => {
		const output = generateReactBindings(
			{ ...sampleSchema, presence: undefined },
			"./schema-types",
		);

		expect(output).toContain(
			'import type { ZyncBaseActions, ZyncBaseSchema } from "./schema-types";',
		);
		expect(output).toContain(
			"} = createZyncBaseReact<ZyncBaseSchema, ZyncBaseActions>();",
		);
		expect(output).toContain("\tuseAction,\n");
		expect(output).not.toContain("\tusePresence,\n");
	});

	test("emits only the schema hook for a bare schema", () => {
		const output = generateReactBindings(
			{
				version: "1.0.0",
				store: { notes: { fields: { text: { type: "string" } } } },
			},
			"./schema-types",
		);

		expect(output).toContain(
			'import type { ZyncBaseSchema } from "./schema-types";',
		);
		expect(output).toContain("} = createZyncBaseReact<ZyncBaseSchema>();");
		expect(output).not.toContain("useAction");
		expect(output).not.toContain("usePresence");
	});

	test("matches the presence truthiness of generateTypes", () => {
		const empty = generateReactBindings(
			{ ...sampleSchema, presence: {} },
			"./schema-types",
		);
		expect(empty).toContain("ZyncBasePresence");
		expect(empty).toContain("usePresence");

		const nullPresence = generateReactBindings(
			{ ...sampleSchema, presence: null } as unknown as SchemaFile,
			"./schema-types",
		);
		expect(nullPresence).not.toContain("ZyncBasePresence");
		expect(nullPresence).not.toContain("usePresence");
	});
});

describe("generateSolidBindings", () => {
	const header = `// Auto-generated by bunx -p @zyncbase/client zyncbase-generate. Do not edit manually.

import { createZyncBaseSolid } from "@zyncbase/client/solid";`;

	test("emits every typed binding for actions and presence", () => {
		expect(generateSolidBindings(sampleSchema, "./schema-types")).toBe(
			`${header}
import type {
	ZyncBaseActions,
	ZyncBasePresence,
	ZyncBaseSchema,
} from "./schema-types";

export const {
	ZyncBaseProvider,
	useClient,
	createQuery,
	createListen,
	createAction,
	createPresence,
	createSyncStatus,
} = createZyncBaseSolid<ZyncBaseSchema, ZyncBaseActions, ZyncBasePresence>();
`,
		);
	});

	test("keeps never in the middle when only presence is typed", () => {
		const output = generateSolidBindings(
			{ ...sampleSchema, actions: undefined },
			"./schema-types",
		);

		expect(output).toContain(
			'import type { ZyncBasePresence, ZyncBaseSchema } from "./schema-types";',
		);
		expect(output).toContain(
			"} = createZyncBaseSolid<ZyncBaseSchema, never, ZyncBasePresence>();",
		);
		expect(output).toContain("\tcreatePresence,\n");
		expect(output).not.toContain("\tcreateAction,\n");
	});

	test("emits only the core bindings for a bare schema", () => {
		const output = generateSolidBindings(
			{
				version: "1.0.0",
				store: { notes: { fields: { text: { type: "string" } } } },
			},
			"./schema-types",
		);

		expect(output).toContain("} = createZyncBaseSolid<ZyncBaseSchema>();");
		expect(output).not.toContain("createAction");
		expect(output).not.toContain("createPresence");
		expect(output).not.toContain('"use client"');
	});
});

describe("resolveSchemaTypesImport", () => {
	test("resolves siblings, parents, and declaration files", () => {
		expect(
			resolveSchemaTypesImport(
				"/app/src/schema-types.ts",
				"/app/src/bindings.ts",
			),
		).toBe("./schema-types");
		expect(
			resolveSchemaTypesImport(
				"/app/src/types/schema-types.ts",
				"/app/src/components/bindings.ts",
			),
		).toBe("../types/schema-types");
		expect(
			resolveSchemaTypesImport(
				"/app/src/schema-types.d.ts",
				"/app/src/bindings.tsx",
			),
		).toBe("./schema-types");
	});

	test("maps module extensions to their runtime specifiers", () => {
		expect(
			resolveSchemaTypesImport("/app/schema-types.mts", "/app/bindings.ts"),
		).toBe("./schema-types.mjs");
		expect(
			resolveSchemaTypesImport("/app/schema-types.cts", "/app/bindings.ts"),
		).toBe("./schema-types.cjs");
		expect(
			resolveSchemaTypesImport("/app/schema-types.ts", "/app/bindings.ts"),
		).toBe("./schema-types");
	});
});

describe("validateSchema", () => {
	test("accepts the sample schema", () => {
		expect(validateSchema(sampleSchema)).toBeNull();
	});

	test("rejects a required field that does not exist", () => {
		const schema: SchemaFile = {
			version: "1.0.0",
			store: { profiles: { required: ["missing"], fields: {} } },
		};
		expect(validateSchema(schema)).toContain(
			'requires unknown field "missing"',
		);
	});

	test("rejects a unique constraint on an unknown nested path", () => {
		const schema: SchemaFile = {
			version: "1.0.0",
			store: {
				users: {
					unique: [["profile.missing"]],
					fields: {
						profile: {
							type: "object",
							fields: { handle: { type: "string" } },
						},
					},
				},
			},
		};
		expect(validateSchema(schema)).toContain("unique constraint on unknown");
	});

	test("accepts compound and nested unique constraints", () => {
		const schema: SchemaFile = {
			version: "1.0.0",
			store: {
				users: {
					unique: [["tenant", "handle"], ["profile.email"]],
					fields: {
						tenant: { type: "string" },
						handle: { type: "string" },
						profile: {
							type: "object",
							fields: { email: { type: "string" } },
						},
					},
				},
			},
		};
		expect(validateSchema(schema)).toBeNull();
	});

	test("rejects unsupported field types", () => {
		const schema = {
			version: "1.0.0",
			store: {
				users: {
					fields: { whatever: { type: "uuid" } },
				},
			},
		} as unknown as SchemaFile;
		expect(validateSchema(schema)).toContain('unsupported type "uuid"');
	});

	test("rejects reserved flattening separators and bad identifiers", () => {
		const reserved: SchemaFile = {
			version: "1.0.0",
			store: { users: { fields: { a__b: { type: "string" } } } },
		};
		expect(validateSchema(reserved)).toContain('contains "__"');

		const bad: SchemaFile = {
			version: "1.0.0",
			store: { "1users": { fields: {} } },
		};
		expect(validateSchema(bad)).toContain("Invalid collection name");
	});

	test("rejects invalid action and presence declarations", () => {
		const badParam: SchemaFile = {
			version: "1.0.0",
			store: {},
			actions: {
				move: {
					params: { seq: { type: "integer" } },
					required: ["missing"],
				},
			},
		};
		expect(validateSchema(badParam)).toContain(
			'requires unknown param "missing"',
		);

		const badEnum = {
			version: "1.0.0",
			store: {},
			presence: {
				user: { status: { type: "string", enum: [{ nope: true }] } },
			},
		} as unknown as SchemaFile;
		expect(validateSchema(badEnum)).toContain("invalid enum");
	});

	test("rejects collections that collapse onto one row alias", () => {
		const schema: SchemaFile = {
			version: "1.0.0",
			store: {
				foo_bar: { fields: { x: { type: "string" } } },
				fooBar: { fields: { x: { type: "string" } } },
			},
		};
		expect(validateSchema(schema)).toContain(
			'both map to row alias "FooBarRow"',
		);
	});

	test("rejects non-numeric and non-string constraints", () => {
		const badMinimum = {
			version: "1.0.0",
			store: { a: { fields: { n: { type: "integer", minimum: "0" } } } },
		} as unknown as SchemaFile;
		expect(validateSchema(badMinimum)).toContain('has a non-numeric "minimum"');

		const badPattern = {
			version: "1.0.0",
			store: { a: { fields: { s: { type: "string", pattern: 5 } } } },
		} as unknown as SchemaFile;
		expect(validateSchema(badPattern)).toContain('has a non-string "pattern"');
	});

	test("rejects inverted and type-incompatible constraints", () => {
		const withField = (field: Record<string, unknown>): SchemaFile =>
			({
				version: "1.0.0",
				store: { a: { fields: { f: field } } },
			}) as unknown as SchemaFile;

		expect(
			validateSchema(withField({ type: "string", minLength: 3, maxLength: 1 })),
		).toContain('"minLength" greater than "maxLength"');
		expect(
			validateSchema(withField({ type: "integer", minimum: 5, maximum: 1 })),
		).toContain('"minimum" greater than "maximum"');
		expect(
			validateSchema(withField({ type: "string", minLength: -1 })),
		).toContain('negative or non-integer "minLength"');
		expect(
			validateSchema(withField({ type: "string", maxLength: 1.5 })),
		).toContain('negative or non-integer "maxLength"');
		expect(
			validateSchema(withField({ type: "integer", minimum: 0.5 })),
		).toContain('non-integer bound on type "integer"');
		expect(validateSchema(withField({ type: "string", minimum: 0 }))).toContain(
			'cannot use "minimum" on type "string"',
		);
		expect(
			validateSchema(withField({ type: "integer", pattern: "^a$" })),
		).toContain('cannot use "pattern" on type "integer"');
		expect(
			validateSchema(withField({ type: "boolean", enum: [true] })),
		).toContain('cannot use "enum" on type "boolean"');
	});

	test("rejects a missing version", () => {
		const schema = { store: {} } as SchemaFile;
		expect(validateSchema(schema)).toContain('non-empty "version"');
	});

	test("rejects versions that are not strict X.Y.Z", () => {
		for (const version of [
			"1.0",
			"v1.0.0",
			"1.0.0-beta",
			"01.0.0",
			"1.0.0.0",
		]) {
			expect(validateSchema({ version, store: {} })).toContain("must be X.Y.Z");
		}
		expect(validateSchema({ version: "10.0.3", store: {} })).toBeNull();
	});

	test("accepts version components up to the server's u32 maximum", () => {
		expect(
			validateSchema({
				version: "4294967295.4294967295.4294967295",
				store: {},
			}),
		).toBeNull();
	});

	test("rejects version components above the server's u32 maximum", () => {
		for (const version of [
			"4294967296.0.0",
			"0.4294967296.0",
			"0.0.4294967296",
		]) {
			expect(validateSchema({ version, store: {} })).toContain("must be <=");
		}
	});

	test("accepts nested required leaf paths and rejects object/non-string paths", () => {
		const base = (): SchemaFile => ({
			version: "1.0.0",
			store: {
				profiles: {
					fields: {
						address: {
							type: "object",
							fields: { city: { type: "string" }, zip: { type: "string" } },
						},
					},
				},
			},
		});
		const leaf = base();
		leaf.store.profiles.required = ["address.city"];
		expect(validateSchema(leaf)).toBeNull();

		const object = base();
		object.store.profiles.required = ["address"];
		expect(validateSchema(object)).toContain("cannot name object field");

		const missing = base();
		missing.store.profiles.required = ["address.missing"];
		expect(validateSchema(missing)).toContain(
			'requires unknown field "address.missing"',
		);

		for (const required of ["city", 5, {}, null]) {
			const bad = {
				version: "1.0.0",
				store: { profiles: { fields: { city: { type: "string" } }, required } },
			} as unknown as SchemaFile;
			if (required === null) {
				expect(validateSchema(bad)).toBeNull();
			} else {
				expect(validateSchema(bad)).toContain("must be an array of strings");
			}
		}
	});

	test("validates nested action required paths", () => {
		const action = (required: unknown): SchemaFile =>
			({
				version: "1.0.0",
				store: {},
				actions: {
					locate: {
						params: {
							address: {
								type: "object",
								fields: { city: { type: "string" } },
							},
						},
						required,
					},
				},
			}) as unknown as SchemaFile;
		expect(validateSchema(action(["address.city"]))).toBeNull();
		expect(validateSchema(action(["address"]))).toContain(
			"cannot name object field",
		);
		expect(validateSchema(action(["missing"]))).toContain(
			'requires unknown param "missing"',
		);
		expect(validateSchema(action("city"))).toContain(
			"must be an array of strings",
		);
		expect(validateSchema(action([5]))).toContain(
			"must be an array of strings",
		);
	});

	test("rejects required on users but treats null as omitted", () => {
		const users = (required: unknown): SchemaFile =>
			({
				version: "1.0.0",
				store: { users: { fields: {}, required } },
			}) as unknown as SchemaFile;
		expect(validateSchema(users(["name"]))).toContain("users table");
		expect(validateSchema(users([]))).toContain("users table");
		expect(validateSchema(users(null))).toBeNull();
	});

	test("enforces non-empty type-matching enum values", () => {
		const withField = (field: Record<string, unknown>): SchemaFile =>
			({
				version: "1.0.0",
				store: { a: { fields: { f: field } } },
			}) as unknown as SchemaFile;
		for (const field of [
			{ type: "integer", enum: ["a", 1.5] },
			{ type: "integer", enum: [1.5] },
			{ type: "string", enum: ["a", 1] },
			{ type: "number", enum: [true] },
			{ type: "string", enum: [] },
			{ type: "integer", enum: [] },
			{ type: "number", enum: [] },
		]) {
			expect(validateSchema(withField(field))).toContain("invalid enum");
		}
		expect(
			validateSchema(withField({ type: "integer", enum: [1, 2] })),
		).toBeNull();
		expect(
			generateTypes(withField({ type: "number", enum: [1, 1.5] })),
		).toContain("1 | 1.5");
	});

	test("returns error strings instead of throwing on malformed input", () => {
		const badInputs: unknown[] = [
			null,
			undefined,
			[],
			"x",
			5,
			{ version: "1.0.0", store: [] },
			{ version: "1.0.0", store: { a: { fields: [] } } },
			{ version: "1.0.0", store: { a: { fields: { x: null } } } },
			{ version: "1.0.0", store: { a: { fields: { x: { type: "object" } } } } },
			{
				version: "1.0.0",
				store: { a: { fields: { x: { type: "object", fields: [] } } } },
			},
			{ version: "1.0.0", store: {}, actions: [] },
			{ version: "1.0.0", store: {}, actions: { a: null } },
			{ version: "1.0.0", store: {}, actions: { a: { params: null } } },
			{ version: "1.0.0", store: {}, actions: { a: { returns: 5 } } },
			{ version: "1.0.0", store: {}, presence: [] },
			{ version: "1.0.0", store: {}, presence: { user: null } },
			{ version: "1.0.0", store: {}, presence: { user: { x: null } } },
			{
				version: "1.0.0",
				store: { a: { fields: { x: { type: "string" } }, required: 5 } },
			},
			{
				version: "1.0.0",
				store: { a: { fields: { x: { type: "string" } }, unique: 5 } },
			},
			{
				version: "1.0.0",
				store: { a: { fields: { x: { type: "string" } }, unique: [5] } },
			},
			{
				version: "1.0.0",
				store: { a: { fields: {}, required: ["toString"] } },
			},
			{
				version: "1.0.0",
				store: {
					a: {
						fields: { x: { type: "string" } },
						unique: [["constructor"]],
					},
				},
			},
		];
		for (const input of badInputs) {
			expect(() => validateSchema(input)).not.toThrow();
			expect(typeof validateSchema(input)).toBe("string");
		}
		expect(
			validateSchema({
				version: "1.0.0",
				store: { a: { fields: {}, unique: null } },
			}),
		).toBeNull();
	});
});

const yjsSchema = (): SchemaFile => {
	const store = yjsStoreSchema({
		documents: "pages",
		snapshots: "page_snapshots",
		updates: "page_changes",
	});
	store.pages.required = [...store.pages.required, "title"];
	store.pages.fields.title = { type: "string" };
	return {
		version: "1.0.0",
		metadata: {
			zyncbase: {
				yjs: {
					collections: {
						documents: "pages",
						snapshots: "page_snapshots",
						updates: "page_changes",
					},
				},
			},
		},
		store,
	};
};

interface YjsTestConfig {
	collections?: Record<string, string>;
	awarenessPreset?: string;
}

function setYjsConfig(schema: SchemaFile, config: YjsTestConfig): void {
	schema.metadata = { zyncbase: { yjs: config } };
}

describe("Yjs schema config", () => {
	test("emits resolved yjsCollections", () => {
		const output = generateTypes(yjsSchema());
		expect(output).toContain("export const yjsCollections =");
		expect(output).toContain('documents: "pages"');
		expect(output).toContain('snapshots: "page_snapshots"');
		expect(output).toContain('updates: "page_changes"');
	});

	test("emits nothing without the config", () => {
		expect(generateTypes(sampleSchema)).not.toContain("yjsCollections");
	});

	test("accepts app-only fields and required entries", () => {
		expect(validateSchema(yjsSchema())).toBeNull();
	});

	test("accepts app-owned field metadata", () => {
		const schema = yjsSchema();
		schema.store.page_changes.fields.data = {
			type: "bytes",
			metadata: { ui: { hidden: true } },
		};
		expect(validateSchema(schema)).toBeNull();
	});

	test("fills omitted roles with the SDK defaults", () => {
		const schema = yjsSchema();
		schema.store.yjs_snapshots = schema.store.page_snapshots;
		schema.store.yjs_updates = schema.store.page_changes;
		delete schema.store.page_snapshots;
		delete schema.store.page_changes;
		setYjsConfig(schema, { collections: { documents: "pages" } });
		expect(validateSchema(schema)).toBeNull();
		const output = generateTypes(schema);
		expect(output).toContain('snapshots: "yjs_snapshots"');
		expect(output).toContain('updates: "yjs_updates"');
	});

	test("rejects a missing resolved table", () => {
		const schema = yjsSchema();
		setYjsConfig(schema, { collections: { documents: "pages" } });
		expect(validateSchema(schema)).toContain('"yjs_snapshots"');
	});

	test("rejects a role named after a prototype property", () => {
		const schema = yjsSchema();
		setYjsConfig(schema, { collections: { documents: "constructor" } });
		expect(validateSchema(schema)).toContain("no such collection");
	});

	test("rejects a global Yjs collection", () => {
		const schema = yjsSchema();
		schema.store.page_changes.namespaced = false;
		expect(validateSchema(schema)).toContain("must be namespaced");
	});

	test("rejects duplicate resolved names", () => {
		const schema = yjsSchema();
		setYjsConfig(schema, {
			collections: { documents: "pages", snapshots: "pages" },
		});
		expect(validateSchema(schema)).toContain("distinct");
	});

	test("rejects an unknown collection role", () => {
		const schema = yjsSchema();
		setYjsConfig(schema, { collections: { document: "pages" } });
		expect(validateSchema(schema)).toContain("unknown role");
	});

	test("rejects an unknown config key", () => {
		const schema = yjsSchema();
		schema.metadata = { zyncbase: { yjs: { collection: {} } } };
		expect(validateSchema(schema)).toContain("unknown key");
	});

	test("rejects a non-object config", () => {
		const schema = yjsSchema();
		schema.metadata = { zyncbase: { yjs: "documents" } };
		expect(validateSchema(schema)).toContain("must be an object");
	});

	test("rejects non-object root metadata", () => {
		const schema = yjsSchema();
		schema.metadata = "documents" as unknown as Record<string, unknown>;
		expect(validateSchema(schema)).toContain('"metadata" must be an object');
	});

	test("an empty config emits nothing", () => {
		const schema = yjsSchema();
		setYjsConfig(schema, {});
		expect(validateSchema(schema)).toBeNull();
		expect(generateTypes(schema)).not.toContain("yjsCollections");
	});

	test("an empty collections object resolves to the SDK names", () => {
		const schema = yjsSchema();
		schema.store = yjsStoreSchema();
		setYjsConfig(schema, { collections: {} });
		expect(validateSchema(schema)).toBeNull();
		expect(generateTypes(schema)).toContain('documents: "yjs_documents"');
	});

	test("rejects a missing SDK field", () => {
		const schema = yjsSchema();
		delete schema.store.page_changes.fields.committed;
		expect(validateSchema(schema)).toContain('is missing field "committed"');
	});

	test("rejects a changed SDK field", () => {
		const schema = yjsSchema();
		schema.store.page_changes.fields.data = { type: "string" };
		expect(validateSchema(schema)).toContain('field "data" is');
	});

	test("rejects a narrowed SDK field", () => {
		const schema = yjsSchema();
		schema.store.page_changes.fields.part.maximum = 1;
		expect(validateSchema(schema)).toContain('field "part" is');
	});

	test("rejects an enumerated SDK field", () => {
		const schema = yjsSchema();
		schema.store.page_changes.fields.update_id.maxLength = 10;
		expect(validateSchema(schema)).toContain('field "update_id" is');
	});

	test("rejects required app fields the SDK does not write", () => {
		const schema = yjsSchema();
		schema.store.page_changes.fields.tenant = { type: "string" };
		schema.store.page_changes.required = [
			...schema.store.page_changes.required,
			"tenant",
		];
		expect(validateSchema(schema)).toContain('requires "tenant"');
	});

	test("rejects required app fields on snapshots too", () => {
		const schema = yjsSchema();
		schema.store.page_snapshots.fields.tenant = { type: "string" };
		schema.store.page_snapshots.required = [
			...schema.store.page_snapshots.required,
			"tenant",
		];
		expect(validateSchema(schema)).toContain('requires "tenant"');
	});

	test("allows optional app fields and their constraints", () => {
		const schema = yjsSchema();
		schema.store.page_changes.fields.tenant = {
			type: "string",
			maxLength: 10,
		};
		expect(validateSchema(schema)).toBeNull();
	});

	test("rejects a missing required SDK field", () => {
		const schema = yjsSchema();
		schema.store.page_changes.required = ["document_id", "update_id", "part"];
		expect(validateSchema(schema)).toContain('does not require "parts"');
	});

	test("rejects a missing unique constraint", () => {
		const schema = yjsSchema();
		schema.store.page_changes.unique = [];
		expect(validateSchema(schema)).toContain("is missing unique constraint");
	});

	test("rejects a reference to the wrong collection", () => {
		const schema = yjsSchema();
		schema.store.page_changes.fields.document_id = {
			type: "string",
			references: "yjs_documents",
			onDelete: "cascade",
			indexed: true,
		};
		expect(validateSchema(schema)).toContain('field "document_id" is');
	});
});

const awarenessSchema = (): SchemaFile => ({
	version: "1.0.0",
	metadata: { zyncbase: { yjs: { awarenessPreset: "prosemirror" } } },
	store: yjsStoreSchema(),
	presence: {
		user: {
			...structuredClone(prosemirrorPresenceSchema),
			user: {
				type: "object",
				fields: { name: { type: "string" }, color: { type: "string" } },
			},
		},
	},
});

describe("Yjs awareness preset config", () => {
	test("emits yjsAwarenessPreset", () => {
		expect(generateTypes(awarenessSchema())).toContain(
			'export const yjsAwarenessPreset = "prosemirror" as const;',
		);
	});

	test("emits nothing without the config", () => {
		expect(generateTypes(sampleSchema)).not.toContain("yjsAwarenessPreset");
	});

	test("emits only the preset when collections are omitted", () => {
		expect(generateTypes(awarenessSchema())).not.toContain("yjsCollections");
	});

	test("accepts app-only presence fields", () => {
		expect(validateSchema(awarenessSchema())).toBeNull();
	});

	test("validates the default collections when only the preset is configured", () => {
		const schema = awarenessSchema();
		schema.store = {};
		expect(validateSchema(schema)).toContain('"yjs_documents"');
	});

	test("rejects an unknown preset", () => {
		const schema = awarenessSchema();
		setYjsConfig(schema, { awarenessPreset: "tiptap" });
		expect(validateSchema(schema)).toContain('expected "prosemirror"');
	});

	test("rejects a config without presence.user", () => {
		const schema = awarenessSchema();
		delete schema.presence;
		expect(validateSchema(schema)).toContain("no presence.user definition");
	});

	test("rejects a missing preset field", () => {
		const schema = awarenessSchema();
		delete schema.presence?.user?.cursor;
		expect(validateSchema(schema)).toContain('"user.cursor"');
	});

	test("rejects a changed preset field", () => {
		const schema = awarenessSchema();
		const cursor = schema.presence?.user?.cursor;
		if (cursor?.fields?.anchor?.fields) {
			cursor.fields.anchor.fields.assoc = { type: "string" };
		}
		expect(validateSchema(schema)).toContain('"user.cursor"');
	});
});

describe("generated schema compiles against the typed API", () => {
	test("generated types drive store, query, action, and presence typing", () => {
		const typesContent = generateSample();

		const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "zyncbase-cli-"));
		const typesFile = path.join(tmpDir, "zync-types.ts");
		const reactFile = path.join(tmpDir, "bindings.ts");
		const consumerFile = path.join(tmpDir, "consumer.ts");
		const sdkTypes = path
			.resolve(import.meta.dir, "../src/index.ts")
			.replace(/\\/g, "/");
		const sdkReactTypes = path
			.resolve(import.meta.dir, "../src/react/index.ts")
			.replace(/\\/g, "/");

		const consumer = `import type { Actions, DocumentRowOf, Presence, Store } from "@zyncbase/client";
import {
	type AppBatchOperation,
	type AppClient,
	createAppClient,
	enums,
	limits,
	schemaVersion,
	type AppRowOf,
	type UsersRow,
	type ZyncBaseActions,
	type ZyncBasePresence,
	type ZyncBaseSchema,
} from "./zync-types";
import {
	useAction,
	useClient,
	useListen,
	usePresence,
	useQuery,
	useSyncStatus,
	ZyncBaseProvider,
} from "./bindings";

const client: AppClient = createAppClient({ url: "ws://localhost:3000" });
const row = (await client.store.query("chunks"))[0];
const owner: string = row.owner_id;
const createdAt: number = row.created_at;
await client.actions.call("player_move", { direction: "up", seq: 1 });
void owner;
void createdAt;

const version: "1.0.0" = schemaVersion;

const usersRow = (await client.store.query("users"))[0];
const appRow: AppRowOf<"users"> = usersRow;
const usersAlias: UsersRow = usersRow;
const role: "admin" | "player" | undefined = usersRow.role;
const maxName: 24 = limits.store.users.name.maxLength;
const minScore: 0 = limits.store.users.score.minimum;
const handleLimit: 32 = limits.store.users.profile.handle.maxLength;
const cityLimit: 1 = limits.store.users.profile.address.city.minLength;
const roles: readonly ["admin", "player"] = enums.store.users.role;
const directions: readonly string[] = enums.actions.player_move.params.direction;
const statuses: readonly ["active", "idle"] = enums.presence.user.status;
// @ts-expect-error unknown collection
type MissingRow = AppRowOf<"nope">;
void appRow;
void usersAlias;
void role;
void maxName;
void minScore;
void handleLimit;
void cityLimit;
void roles;
void directions;
void statuses;
declare const store: Store<ZyncBaseSchema>;
declare const actions: Actions<ZyncBaseActions>;
declare const presence: Presence<ZyncBasePresence>;

const name: string | undefined = await store.get("users.u1.name");
const bytes: Uint8Array | undefined = await store.get([
	"chunks",
	"c1",
	"color_indexes",
]);
const city: string | undefined = await store.get([
	"users",
	"u1",
	"profile.address.city",
]);
const id: string = (await store.query("chunks"))[0].id;
await store.set("users.u1.name", null);
await store.set(["users", "u1", "score"], 4);
await store.set(["users", "u1", "profile.address.city"], "Paris");
await store.set(["users", "u1", "profile"], null);
// @ts-expect-error path arrays are at most 3 segments
await store.get(["users", "u1", "profile", "address"]);
// @ts-expect-error wrong value type
await store.set("users.u1.name", 42);
// @ts-expect-error unknown collection
await store.get("nope.u1");
// @ts-expect-error unknown field in tuple form
await store.get(["users", "u1", "nope"]);
// @ts-expect-error missing required field
await store.create("chunks", { label: "a" });

const batchOps: AppBatchOperation[] = [
	{ op: "set", path: ["users", "u1"], value: { name: "a" } },
	{ op: "set", path: "users.u1.name", value: "b" },
	{ op: "set", path: ["users", "u1", "profile.address.city"], value: "Paris" },
	{ op: "set", path: "users.u1.tags", value: ["x", "y"] },
	{ op: "set", path: "users.u1.name", value: "c", if: { or: [{ name: "x" }] } },
	{ op: "increment", path: "users.u1.score", by: 1 },
	{ op: "increment", path: ["chunks", "c1", "meta.created"], by: 1 },
	{ op: "remove", path: "users.u1" },
];
await store.batch(batchOps);
const readonlyOps: readonly AppBatchOperation[] = batchOps;
await store.batch(readonlyOps);
await store.batch([]);
await store.batch([{ op: "remove", path: ["users", "u1"] }]);
// @ts-expect-error remove is document-only
await store.batch([{ op: "remove", path: "users.u1.name" }]);
// @ts-expect-error unknown field on an all-optional collection
await store.batch([{ op: "set", path: "users.u1.nope", value: 1 }]);
// @ts-expect-error wrong field value
await store.batch([{ op: "set", path: "users.u1.score", value: "x" }]);
// @ts-expect-error increment on a non-numeric field
await store.batch([{ op: "increment", path: "users.u1.name", by: 1 }]);
// @ts-expect-error increment on an enum
await store.batch([{ op: "increment", path: "users.u1.role", by: 1 }]);
// @ts-expect-error increment needs a field path
await store.batch([{ op: "increment", path: ["users", "u1"], by: 1 }]);
// @ts-expect-error if must belong to the same collection
await store.batch([{ op: "set", path: "users.u1.name", value: "x", if: { label: "a" } }]);

// @ts-expect-error remove requires collection.id
await store.remove("users.u1.name");
await store.remove(["users", "u1"]);
// @ts-expect-error increment requires a numeric leaf field
await store.increment("users.u1", 1);
await store.increment("users.u1.score", 1);

// A document-level set is a partial upsert on an existing row.
await store.set("chunks.c1", { label: "x" });

// A widened annotation checks shapes and values, but not dot-string depth.
const annotatedOps: AppBatchOperation[] = [
	{ op: "set", path: "users.u1.name", value: "d" },
];
await store.batch(annotatedOps);
// @ts-expect-error value must match the field at the resolved path
const badAnnotated: AppBatchOperation[] = [{ op: "set", path: "users.u1.score", value: "x" }];
void badAnnotated;

await store.increment("stats.s1.total", 1);
// @ts-expect-error the id cannot absorb a dotted segment
await store.increment("stats.s1.detail.total", 1);
// @ts-expect-error same check for batch increments
await store.batch([{ op: "increment", path: "stats.s1.detail.total", by: 1 }]);

// Nested partial documents merge leaf by leaf.
interface HandSchema {
	things: { nested: { a: number; b: string } };
}
declare const handStore: Store<HandSchema>;
await handStore.set("things.t1", { nested: { a: 1 } });
await handStore.batch([
	{ op: "set", path: ["things", "t1"], value: { nested: { a: 1 } } },
]);

// Loose stores keep arbitrary nested dot paths.
declare const looseStore: Store;
await looseStore.batch([
	{ op: "set", path: "users.u1.profile.city", value: "x" },
]);

await store.query("chunks", {
	where: { label: { contains: "a" }, "meta.created": { gte: 1 } },
	orderBy: [{ label: "asc" }],
	limit: 10,
});
await store.query("chunks", {
	where: { id: { eq: "c1" }, created_at: { gte: 0 }, updated_at: { lt: 1 } },
	orderBy: [{ created_at: "desc" }],
});
// @ts-expect-error doc ids do not support text operators
await store.query("chunks", { where: { id: { contains: "c1" } } });
// @ts-expect-error unknown where field
await store.query("chunks", { where: { nope: 1 } });
// @ts-expect-error comparison on a bytes field
await store.query("chunks", { where: { color_indexes: { gte: 1 } } });
// @ts-expect-error orderBy clause must name exactly one field
await store.query("chunks", { orderBy: [{ label: "asc", meta: "desc" }] });

const joined = await actions.call("player_join", {
	name: "a",
	country_id: 1,
	session_id: "s",
});
const userId: string = joined.user_id;
await actions.call("player_move", { direction: "up", seq: 1 });
// @ts-expect-error invalid enum value
await actions.call("player_move", { direction: "sideways", seq: 1 });
// @ts-expect-error unknown action
await actions.call("nope");

await presence.set({ status: "active" });
// @ts-expect-error invalid presence enum value
await presence.set({ status: "busy" });

const provider = ZyncBaseProvider({ client });
const queried = useQuery("chunks", { where: { label: { contains: "a" } } });
const listened = useListen(["users", "u1", "name"]);
const listenedName: string | undefined = listened.value;
type Equal<A, B> = (<T>() => T extends A ? 1 : 2) extends <T>() => T extends B ? 1 : 2 ? true : false;
const listenedExact: Equal<typeof listened.value, string | undefined> = true;
const listenedRow = useListen(["users", "u1"]);
const listenedRowExact: Equal<typeof listenedRow.value, DocumentRowOf<ZyncBaseSchema, "users"> | null | undefined> = true;
const move = useAction("player_move");
const presenceState = usePresence();
const declarativePresence = usePresence({ status: "active" });
// @ts-expect-error invalid presence enum value
usePresence({ status: "busy" });
const syncStatus = useSyncStatus();
const boundClient = useClient();
ZyncBaseProvider({ client, onError: (error) => void error.code });
void provider;
void queried;
void listened;
void listenedName;
void listenedExact;
void listenedRow;
void listenedRowExact;
void move;
void presenceState;
void declarativePresence;
void syncStatus;
void boundClient;
// @ts-expect-error unknown collection
useQuery("nope", {});
// @ts-expect-error unknown action
useAction("nope");
// @ts-expect-error provider requires a client
ZyncBaseProvider({});

void version;
void name;
void bytes;
void city;
void id;
void userId;
`;

		try {
			fs.writeFileSync(typesFile, typesContent);
			fs.writeFileSync(
				reactFile,
				generateReactBindings(sampleSchema, "./zync-types"),
			);
			fs.writeFileSync(consumerFile, consumer);
			const tsconfigFile = path.join(tmpDir, "tsconfig.json");
			fs.writeFileSync(
				tsconfigFile,
				JSON.stringify({
					compilerOptions: {
						noEmit: true,
						strict: true,
						target: "ESNext",
						module: "ESNext",
						moduleResolution: "bundler",
						skipLibCheck: true,
						allowImportingTsExtensions: true,
						paths: {
							"@zyncbase/client": [sdkTypes],
							"@zyncbase/client/react": [sdkReactTypes],
						},
					},
					include: ["consumer.ts"],
				}),
			);

			const tscPath = new URL("../node_modules/.bin/tsc", import.meta.url)
				.pathname;
			const result = Bun.spawnSync([tscPath, "-p", tsconfigFile]);

			if (result.exitCode !== 0) console.log(result.stdout.toString());
			expect(result.stderr.toString()).toBe("");
			expect(result.exitCode).toBe(0);
		} finally {
			fs.rmSync(tmpDir, { recursive: true, force: true });
		}
	});
});

describe("generate", () => {
	function runCli(args: string[]) {
		const cli = path.resolve(import.meta.dir, "bin.ts");
		const result = Bun.spawnSync([process.execPath, cli, ...args]);
		return {
			code: result.exitCode,
			stdout: result.stdout.toString(),
			stderr: result.stderr.toString(),
		};
	}

	test("creates missing output directories", async () => {
		const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "zyncbase-generate-"));
		try {
			const schemaFile = path.join(tmpDir, "schema.json");
			fs.writeFileSync(schemaFile, JSON.stringify(sampleSchema));
			const outFile = path.join(tmpDir, "nested", "deep", "schema-types.ts");

			expect(await generate(["--schema", schemaFile, "--out", outFile])).toBe(
				0,
			);

			expect(fs.existsSync(outFile)).toBe(true);
			expect(fs.readFileSync(outFile, "utf8")).toContain("ZyncBaseSchema");
		} finally {
			fs.rmSync(tmpDir, { recursive: true, force: true });
		}
	});

	test("writes and checks the react output alongside the types", () => {
		const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "zyncbase-generate-"));
		try {
			const schemaFile = path.join(tmpDir, "schema.json");
			const outFile = path.join(tmpDir, "schema-types.ts");
			const reactFile = path.join(tmpDir, "hooks", "bindings.ts");
			fs.writeFileSync(schemaFile, JSON.stringify(sampleSchema));
			const baseArgs = [
				"--schema",
				schemaFile,
				"--out",
				outFile,
				"--react",
				reactFile,
			];

			expect(runCli(baseArgs).code).toBe(0);
			expect(fs.existsSync(reactFile)).toBe(true);
			expect(fs.readFileSync(reactFile, "utf8")).toContain("usePresence");
			expect(runCli([...baseArgs, "--check"]).code).toBe(0);

			fs.writeFileSync(outFile, "stale");
			fs.writeFileSync(reactFile, "stale");
			const stale = runCli([...baseArgs, "--check"]);
			expect(stale.code).toBe(1);
			expect(stale.stderr).toContain(outFile);
			expect(stale.stderr).toContain(reactFile);
		} finally {
			fs.rmSync(tmpDir, { recursive: true, force: true });
		}
	});

	function withTempSchema(
		run: (schemaFile: string, original: string) => void,
	): void {
		const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "zyncbase-generate-"));
		try {
			const schemaFile = path.join(tmpDir, "schema.json");
			const original = JSON.stringify(sampleSchema);
			fs.writeFileSync(schemaFile, original);
			run(schemaFile, original);
		} finally {
			fs.rmSync(tmpDir, { recursive: true, force: true });
		}
	}

	test("writes and checks the solid output alongside the types", () => {
		const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "zyncbase-generate-"));
		try {
			const schemaFile = path.join(tmpDir, "schema.json");
			const outFile = path.join(tmpDir, "schema-types.ts");
			const solidFile = path.join(tmpDir, "bindings.ts");
			fs.writeFileSync(schemaFile, JSON.stringify(sampleSchema));
			const baseArgs = [
				"--schema",
				schemaFile,
				"--out",
				outFile,
				"--solid",
				solidFile,
			];

			expect(runCli(baseArgs).code).toBe(0);
			expect(fs.existsSync(solidFile)).toBe(true);
			expect(fs.readFileSync(solidFile, "utf8")).toContain("createPresence");
			expect(runCli([...baseArgs, "--check"]).code).toBe(0);

			fs.writeFileSync(solidFile, "stale");
			const stale = runCli([...baseArgs, "--check"]);
			expect(stale.code).toBe(1);
			expect(stale.stderr).toContain(solidFile);
			expect(stale.stderr).toContain(`--solid ${solidFile}`);
		} finally {
			fs.rmSync(tmpDir, { recursive: true, force: true });
		}
	});

	test("rejects a missing --react value", () => {
		expect(
			runCli(["--schema", "s.json", "--out", "o.ts", "--react"]).code,
		).toBe(1);
	});

	test("rejects a missing --solid value", () => {
		expect(
			runCli(["--schema", "s.json", "--out", "o.ts", "--solid"]).code,
		).toBe(1);
		expect(
			runCli(["--schema", "s.json", "--out", "o.ts", "--solid", "--watch"])
				.code,
		).toBe(1);
	});

	test("rejects the same path for --out/--react and --solid", () => {
		withTempSchema((schemaFile, original) => {
			const same = path.join(path.dirname(schemaFile), "same.ts");
			const outFile = path.join(path.dirname(schemaFile), "o.ts");

			expect(
				runCli(["--schema", schemaFile, "--out", same, "--solid", same]).code,
			).toBe(1);
			expect(
				runCli([
					"--schema",
					schemaFile,
					"--out",
					outFile,
					"--react",
					same,
					"--solid",
					same,
				]).code,
			).toBe(1);
			expect(fs.existsSync(same)).toBe(false);
			expect(fs.readFileSync(schemaFile, "utf8")).toBe(original);
		});
	});

	test("rejects the same path for --out and --react", () => {
		withTempSchema((schemaFile, original) => {
			const same = path.join(path.dirname(schemaFile), "same.ts");

			expect(
				runCli(["--schema", schemaFile, "--out", same, "--react", same]).code,
			).toBe(1);
			expect(fs.existsSync(same)).toBe(false);
			expect(fs.readFileSync(schemaFile, "utf8")).toBe(original);
		});
	});

	test("rejects an option token as a value", () => {
		expect(
			runCli(["--schema", "s.json", "--out", "o.ts", "--react", "--watch"])
				.code,
		).toBe(1);
	});

	test("rejects an output path equal to the schema path", () => {
		withTempSchema((schemaFile, original) => {
			expect(runCli(["--schema", schemaFile, "--out", schemaFile]).code).toBe(
				1,
			);
			expect(fs.readFileSync(schemaFile, "utf8")).toBe(original);

			expect(
				runCli([
					"--schema",
					schemaFile,
					"--out",
					path.join(path.dirname(schemaFile), "o.ts"),
					"--react",
					schemaFile,
				]).code,
			).toBe(1);
			expect(fs.readFileSync(schemaFile, "utf8")).toBe(original);
		});
	});

	test("serializes overlapping runs in submission order", async () => {
		const events: string[] = [];
		let releaseFirst!: () => void;
		const firstGate = new Promise<void>((resolve) => {
			releaseFirst = resolve;
		});
		let runs = 0;
		const schedule = serialQueue(async () => {
			const current = ++runs;
			events.push(`start ${current}`);
			if (current === 1) await firstGate;
			events.push(`end ${current}`);
		});
		const macrotask = () => new Promise((resolve) => setTimeout(resolve, 0));

		schedule();
		schedule();
		await macrotask();
		expect(events).toEqual(["start 1"]);

		releaseFirst();
		await macrotask();
		expect(events).toEqual(["start 1", "end 1", "start 2", "end 2"]);
	});

	test("returns exit codes without killing the caller process", async () => {
		const stderr = spyOn(process.stderr, "write").mockImplementation(
			() => true,
		);
		try {
			expect(await generate([])).toBe(1);
			const tmpDir = fs.mkdtempSync(
				path.join(os.tmpdir(), "zyncbase-generate-"),
			);
			try {
				const schemaFile = path.join(tmpDir, "schema.json");
				const outFile = path.join(tmpDir, "types.ts");
				fs.writeFileSync(schemaFile, "null");
				expect(await generate(["--schema", schemaFile, "--out", outFile])).toBe(
					1,
				);
				expect(fs.existsSync(outFile)).toBe(false);
			} finally {
				fs.rmSync(tmpDir, { recursive: true, force: true });
			}
		} finally {
			stderr.mockRestore();
		}
	});

	test("built bundle imports cleanly and runs as an executable", () => {
		const distDir = path.resolve(import.meta.dir, "../dist/cli");
		const libFile = path.join(distDir, "generate.js");
		const binFile = path.join(distDir, "bin.js");
		if (!fs.existsSync(libFile) || !fs.existsSync(binFile)) {
			throw new Error(
				"Run bun run --filter @zyncbase/client build before testing",
			);
		}
		const importScript = `const m = await import(${JSON.stringify(pathToFileURL(libFile).href)}); if (typeof m.validateSchema !== "function" || typeof m.generateTypes !== "function") process.exit(2);`;
		const nodeImport = spawnSync(
			"node",
			["--input-type=module", "-e", importScript],
			{ encoding: "utf8" },
		);
		expect(nodeImport.status).toBe(0);
		expect(nodeImport.stderr).toBe("");
		const bunImport = spawnSync(process.execPath, ["-e", importScript], {
			encoding: "utf8",
		});
		expect(bunImport.status).toBe(0);
		expect(bunImport.stderr).toBe("");

		const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "zyncbase-bundle-"));
		try {
			const schemaFile = path.join(tmpDir, "schema.json");
			const outFile = path.join(tmpDir, "types.ts");
			fs.writeFileSync(schemaFile, JSON.stringify(sampleSchema));
			const nodeRun = spawnSync(
				"node",
				[binFile, "--schema", schemaFile, "--out", outFile],
				{ encoding: "utf8" },
			);
			expect(nodeRun.status).toBe(0);
			expect(fs.existsSync(outFile)).toBe(true);
			const bunCheck = spawnSync(
				process.execPath,
				[binFile, "--schema", schemaFile, "--out", outFile, "--check"],
				{ encoding: "utf8" },
			);
			expect(bunCheck.status).toBe(0);
			const badArgs = spawnSync("node", [binFile], { encoding: "utf8" });
			expect(badArgs.status).toBe(1);
			expect(badArgs.stderr).toContain("Usage:");
		} finally {
			fs.rmSync(tmpDir, { recursive: true, force: true });
		}
	});
});
