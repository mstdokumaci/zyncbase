import * as fs from "node:fs";
import {
	type E2ETestContext,
	PRESENCE_E2E_JWT_SECRET,
	runCli,
	startServerExpectFailure,
} from "./harness";

/** Error messages from the server's log output, which is JSON lines before and after config load. */
function errorMessages(output: string): string[] {
	const messages: string[] = [];
	for (const line of output.split("\n")) {
		try {
			const record = JSON.parse(line) as { level?: unknown; msg?: unknown };
			if (record.level === "error" && typeof record.msg === "string") {
				messages.push(record.msg);
			}
		} catch {
			// Not a JSON log line (the startup logo, or text-format output).
		}
	}
	return messages;
}

function expectMessage(output: string, expected: string, label: string): void {
	const messages = errorMessages(output);
	if (!messages.includes(expected)) {
		throw new Error(
			`${label}: expected error "${expected}"\nerrors: ${JSON.stringify(messages)}\n${output}`,
		);
	}
}

export async function run(ctx: E2ETestContext): Promise<void> {
	const dataDir = ctx.dataPath("startup-errors");

	// A schema typo names the schema file and the bad value.
	const badSchemaPath = ctx.artifactPath("bad-schema.json");
	fs.writeFileSync(
		badSchemaPath,
		JSON.stringify({
			version: "1.0.0",
			store: { tasks: { fields: { status: { type: "strng" } } } },
		}),
	);
	const badSchema = await startServerExpectFailure(ctx, {
		schemaPath: badSchemaPath,
		dataDir,
		configName: "zyncbase-config-bad-schema.json",
	});
	expectMessage(
		badSchema.stderr,
		`${badSchemaPath}: unknown field type "strng"`,
		"schema typo",
	);

	// A misspelled claim in a rule would never match, so startup rejects it.
	const schemaPath = ctx.artifactPath("schema.json");
	fs.writeFileSync(
		schemaPath,
		JSON.stringify({
			version: "1.0.0",
			store: { tasks: { fields: { status: { type: "string" } } } },
		}),
	);
	const authPath = ctx.artifactPath("bad-authorization.json");
	fs.writeFileSync(
		authPath,
		JSON.stringify({
			namespaces: [
				{
					pattern: "public",
					storeFilter: true,
					presenceRead: true,
					presenceWrite: true,
				},
			],
			store: [
				{
					collection: "tasks",
					read: true,
					write: { "$session.rol": { eq: "admin" } },
				},
			],
		}),
	);
	const badRules = await startServerExpectFailure(ctx, {
		schemaPath,
		dataDir,
		configName: "zyncbase-config-bad-rules.json",
		authPath,
		jwtSecret: PRESENCE_E2E_JWT_SECRET,
	});
	expectMessage(
		badRules.stderr,
		`${authPath}: unknown session variable "$session.rol"; map the claim in authentication.session.claims`,
		"claim typo",
	);

	// Broken config JSON names the file, line, and column.
	const badConfigPath = ctx.artifactPath("zyncbase-config-bad-json.json");
	fs.writeFileSync(
		badConfigPath,
		'{\n  "server": {\n    "port": 3000,\n  }\n}',
	);
	const badConfig = runCli(["--config", badConfigPath]);
	if (badConfig.code === 0) {
		throw new Error(`server accepted a broken config\n${badConfig.stderr}`);
	}
	expectMessage(
		badConfig.stderr,
		`${badConfigPath}:4:3: invalid JSON`,
		"config syntax",
	);
}
