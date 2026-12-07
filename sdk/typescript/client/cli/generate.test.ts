import { describe, expect, setDefaultTimeout, test } from "bun:test";
import * as fs from "node:fs";
import * as os from "node:os";
import * as path from "node:path";

import {
	generate,
	generateTypes,
	type SchemaFile,
	validateSchema,
} from "./generate";

// tsc spawns are slow — give the compile test plenty of time
setDefaultTimeout(120_000);

const sampleSchema: SchemaFile = {
	version: "1.0.0",
	store: {
		users: {
			unique: [["profile.handle"]],
			fields: {
				name: { type: "string" },
				score: { type: "integer" },
				role: { type: "string", enum: ["admin", "player"] },
				tags: { type: "array" },
				profile: {
					type: "object",
					fields: {
						handle: { type: "string" },
						address: {
							type: "object",
							fields: { city: { type: "string" } },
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

describe("validateSchema", () => {
	test("accepts the sample schema", () => {
		expect(validateSchema(sampleSchema)).toBeNull();
	});

	test("rejects a required field that does not exist", () => {
		const schema: SchemaFile = {
			version: "1.0.0",
			store: { users: { required: ["missing"], fields: {} } },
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
});

describe("generated schema compiles against the typed API", () => {
	test("generated types drive store, query, action, and presence typing", () => {
		const typesContent = generateSample();

		const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "zyncbase-cli-"));
		const typesFile = path.join(tmpDir, "zync-types.ts");
		const consumerFile = path.join(tmpDir, "consumer.ts");
		const sdkTypes = path
			.resolve(import.meta.dir, "../src/index.ts")
			.replace(/\\/g, "/");

		const consumer = `import type { Actions, Presence, Store } from "@zyncbase/client";
import {
	type AppBatchOperation,
	type AppClient,
	createAppClient,
	schemaVersion,
	type ZyncBaseActions,
	type ZyncBasePresence,
	type ZyncBaseSchema,
} from "./zync-types";

const client: AppClient = createAppClient({ url: "ws://localhost:3000" });
const row = (await client.store.query("chunks"))[0];
const owner: string = row.owner_id;
const createdAt: number = row.created_at;
await client.actions.call("player_move", { direction: "up", seq: 1 });
void owner;
void createdAt;

const version: "1.0.0" = schemaVersion;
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

void version;
void name;
void bytes;
void city;
void id;
void userId;
`;

		try {
			fs.writeFileSync(typesFile, typesContent);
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
						baseUrl: ".",
						paths: { "@zyncbase/client": [sdkTypes] },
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
	test("creates missing output directories", async () => {
		const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "zyncbase-generate-"));
		try {
			const schemaFile = path.join(tmpDir, "schema.json");
			fs.writeFileSync(schemaFile, JSON.stringify(sampleSchema));
			const outFile = path.join(tmpDir, "nested", "deep", "schema-types.ts");

			await generate(["--schema", schemaFile, "--out", outFile]);

			expect(fs.existsSync(outFile)).toBe(true);
			expect(fs.readFileSync(outFile, "utf8")).toContain("ZyncBaseSchema");
		} finally {
			fs.rmSync(tmpDir, { recursive: true, force: true });
		}
	});
});
