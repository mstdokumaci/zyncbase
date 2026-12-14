import {
	createClient,
	type PresenceEntry,
	type ZyncBaseClient,
} from "@zyncbase/client";
import { eventually, nextPresence } from "@zyncbase/testing";
import { createTestJwt } from "./harness";

async function testUserPresence(
	clientA: ZyncBaseClient,
	clientB: ZyncBaseClient,
): Promise<void> {
	console.log("Test 1: User presence set + subscribe...");
	await clientA.presence.set({ status: "active", name: "Alice" });

	await nextPresence(clientB, (users) =>
		users.some((u) => u.data.name === "Alice"),
	);
	console.log("  Client B received Client A's presence.");

	console.log("Test 2: Merge semantics...");
	await clientA.presence.set({ cursor: { x: 100, y: 200 } });

	await nextPresence(clientB, (users) => {
		const alice = users.find((u) => u.data.name === "Alice");
		return (
			alice !== undefined && (alice.data.cursor as { x: number })?.x === 100
		);
	});

	const aliceEntry = clientB.presence
		.getAll()
		.find((u) => u.data.name === "Alice");
	if (!aliceEntry || aliceEntry.data.status !== "active") {
		throw new Error(
			`Expected status 'active' after cursor update, got '${aliceEntry?.data?.status}'`,
		);
	}
	console.log("  Merge semantics verified.");

	console.log("Test 3: Nested field unflattening...");
	const cursor = aliceEntry.data.cursor as { x: number; y: number };
	if (cursor.x !== 100 || cursor.y !== 200) {
		throw new Error(
			`Expected cursor {x:100, y:200}, got ${JSON.stringify(cursor)}`,
		);
	}
	console.log("  Nested cursor field correctly unflattened.");
}

async function testSharedState(
	clientA: ZyncBaseClient,
	clientB: ZyncBaseClient,
): Promise<() => Promise<void>> {
	console.log("Test 4: Shared state...");
	// getShared() only reflects the server while a shared subscription is open.
	const unsubShared = await clientB.presence.subscribeShared(() => {});

	await clientA.presence.setShared({ slide: 5 });
	await eventually(
		"Client B to see shared.slide=5",
		() => clientB.presence.getShared()?.slide === 5,
	);
	console.log("  Client B received shared state from Client A.");

	console.log("Test 5: Shared state merge...");
	await clientA.presence.setShared({ playing: true });
	await eventually("merged shared {slide:5, playing:true}", () => {
		const shared = clientB.presence.getShared();
		return shared?.slide === 5 && shared.playing === true;
	});
	console.log("  Shared state merge verified.");

	return unsubShared;
}

async function testRemove(
	clientA: ZyncBaseClient,
	clientB: ZyncBaseClient,
): Promise<void> {
	console.log("Test 6: Presence remove...");
	await clientA.presence.remove();
	await nextPresence(clientB, (users) => users.length === 0);
	console.log("  Client B state is empty after Alice left.");
}

async function testNamespaceSwitch(
	clientA: ZyncBaseClient,
	clientB: ZyncBaseClient,
	bUsers: PresenceEntry[][],
): Promise<void> {
	console.log("Test 7: Namespace switch...");
	// Rejoin so the switch has a non-empty cache to clear.
	await clientA.presence.set({ name: "Alice" });
	await nextPresence(clientB, (users) => users.length === 1);

	// A stays in "public": only B's switch can empty B's cache.
	const initialLen = bUsers.length;
	await clientB.setPresenceNamespace("other-room");

	await eventually(
		"an empty replacement snapshot after namespace switch",
		() => bUsers.length > initialLen && bUsers.at(-1)?.length === 0,
	);
	await clientA.setPresenceNamespace("other-room");
	console.log(
		"  Subscription received replacement snapshot after namespace switch.",
	);

	const afterSwitch = clientB.presence.getAll();
	if (afterSwitch.length !== 0) {
		throw new Error(
			`Expected empty presence after namespace switch, got ${afterSwitch.length} users`,
		);
	}
	console.log("  Namespace switch clears presence cache.");
}

async function testMultipleConnections(
	url: string,
	jwtSecret: string,
	clientB: ZyncBaseClient,
): Promise<void> {
	console.log("Test 8: Multiple connections for one user...");
	const aliceTab1 = createClient({
		url,
		auth: { token: createTestJwt(jwtSecret, "presence-alice") },
	});
	const aliceTab2 = createClient({
		url,
		auth: { token: createTestJwt(jwtSecret, "presence-alice") },
	});

	try {
		await Promise.all([aliceTab1.connect(), aliceTab2.connect()]);
		await Promise.all([
			aliceTab1.setPresenceNamespace("multi-conn"),
			aliceTab2.setPresenceNamespace("multi-conn"),
			clientB.setPresenceNamespace("multi-conn"),
		]);

		await aliceTab1.presence.set({ name: "Alice", status: "active" });
		await aliceTab2.presence.set({ cursor: { x: 7, y: 9 } });

		await nextPresence(clientB, (users) =>
			users.some(
				(u) =>
					u.data.name === "Alice" &&
					(u.data.cursor as { x?: number } | undefined)?.x === 7,
			),
		);

		const aliceEntries = clientB.presence
			.getAll()
			.filter((u) => u.data.name === "Alice");
		if (aliceEntries.length !== 1) {
			throw new Error(
				`Expected one merged Alice entry, got ${aliceEntries.length}`,
			);
		}
		console.log("  Two same-user connections merge into one presence entry.");

		aliceTab1.disconnect();
		await Bun.sleep(300);
		if (!clientB.presence.getAll().some((u) => u.data.name === "Alice")) {
			throw new Error("Alice left after only one of her connections closed");
		}
		console.log("  Closing one tab keeps the user present.");

		aliceTab2.disconnect();
		await nextPresence(clientB, (users) => users.length === 0);
		console.log("  Closing the last tab emits leave.");
	} finally {
		aliceTab1.disconnect();
		aliceTab2.disconnect();
	}
}

export async function run(port: number, jwtSecret: string) {
	const url = `ws://127.0.0.1:${port}`;
	const clientA = createClient({
		url,
		auth: { token: createTestJwt(jwtSecret, "presence-alice") },
	});
	const clientB = createClient({
		url,
		auth: { token: createTestJwt(jwtSecret, "presence-bob") },
	});

	try {
		console.log("Connecting clients...");
		await Promise.all([clientA.connect(), clientB.connect()]);
		console.log("Clients connected.");

		await clientA.setPresenceNamespace("public");
		await clientB.setPresenceNamespace("public");

		// Also keeps B's presence cache (getAll) alive between one-shot waits.
		const bUsers: PresenceEntry[][] = [];
		const unsubB = await clientB.presence.subscribe((users) =>
			bUsers.push(users),
		);

		await testUserPresence(clientA, clientB);
		const unsubShared = await testSharedState(clientA, clientB);
		await testRemove(clientA, clientB);
		await testNamespaceSwitch(clientA, clientB, bUsers);
		await testMultipleConnections(url, jwtSecret, clientB);

		await unsubB();
		await unsubShared();

		console.log("All presence tests passed!");
	} finally {
		clientA.disconnect();
		clientB.disconnect();
	}
}
