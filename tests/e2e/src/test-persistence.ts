import * as fs from "node:fs";
import * as path_pkg from "node:path";
import { createClient } from "@zyncbase/client";

type PersistenceRecord = {
	status?: string;
	timestamp?: number;
};

export async function run(
	mode: "set" | "get",
	port: number = 3000,
	artifactDir: string = "test-artifacts/e2e",
) {
	const client = createClient({ url: `ws://localhost:${port}` });
	const timestampFile = path_pkg.resolve(
		artifactDir,
		"persistence_timestamp.txt",
	);

	try {
		await client.connect();
		const path = ["persistence", "test"];

		if (mode === "set") {
			const timestamp = Date.now();
			console.log(`Setting persistence record with timestamp: ${timestamp}...`);
			await client.store.set(path, { status: "persisted", timestamp });

			// Store timestamp for verification in "get" phase
			fs.writeFileSync(timestampFile, timestamp.toString());
			console.log("Record set and timestamp stored.");
		} else {
			console.log("Verifying persistence record...");

			if (!fs.existsSync(timestampFile)) {
				throw new Error("Timestamp file not found from 'set' phase.");
			}
			const expectedTimestamp = parseInt(
				fs.readFileSync(timestampFile, "utf-8"),
				10,
			);

			const data = (await client.store.get(path)) as PersistenceRecord | null;
			console.log("Retrieved data:", data);

			if (
				data?.status === "persisted" &&
				data?.timestamp === expectedTimestamp
			) {
				console.log("Persistence verified with exact timestamp match.");
			} else {
				throw new Error(
					`Persistence verification failed. Expected timestamp ${expectedTimestamp}, got ${data?.timestamp}`,
				);
			}
		}
	} catch (err) {
		console.error("Test failed:", err);
		throw err;
	} finally {
		client.disconnect();
	}
}
