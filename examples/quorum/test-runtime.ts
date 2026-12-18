import { join } from "node:path";
import { createTestRuntime, type TestRuntime } from "@zyncbase/testing";
import { resetInMemorySubject } from "../../sdk/typescript/client/src/anonymous";
import { createClient } from "../../sdk/typescript/client/src/client";
import type { ClientOptions } from "../../sdk/typescript/client/src/types";
import type {
	AppClient,
	ZyncBaseActions,
	ZyncBasePresence,
	ZyncBaseSchema,
} from "./schema-types";
import { startQuorumWorkers } from "./worker-main";

export function createQuorumTestClient(options: ClientOptions): AppClient {
	resetInMemorySubject();
	if (typeof localStorage !== "undefined") localStorage.clear();
	// The source client shares its anonymous subject with resetInMemorySubject;
	// it is the same client as the dist AppClient, under a second type identity.
	return createClient<ZyncBaseSchema, ZyncBaseActions, ZyncBasePresence>(
		options,
	) as unknown as AppClient;
}

export async function startQuorumTestRuntime(
	options: {
		roomTtlMs?: number;
		overrides?: Parameters<typeof createTestRuntime>[0]["overrides"];
	} = {},
): Promise<TestRuntime> {
	const previousOrigins = process.env.ORIGINS;
	process.env.ORIGINS = [
		...(previousOrigins?.split(",") ?? []),
		"http://localhost:5173",
	]
		.filter(Boolean)
		.join(",");
	let runtime: TestRuntime;
	try {
		runtime = await createTestRuntime({
			config: join(import.meta.dir, "zyncbase-config.json"),
			overrides: options.overrides,
		});
	} finally {
		if (previousOrigins === undefined) delete process.env.ORIGINS;
		else process.env.ORIGINS = previousOrigins;
	}
	try {
		const workers = await startQuorumWorkers({
			url: runtime.url,
			serviceSecret: runtime.serviceSecret,
			roomTtlMs: options.roomTtlMs,
		});
		runtime.onStop(() => workers.stop());
		return runtime;
	} catch (error) {
		await runtime.stop();
		throw error;
	}
}
