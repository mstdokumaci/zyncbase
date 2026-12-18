import {
	createActionDispatcher,
	databaseUrlFromEnv,
	serviceAuth,
	serviceAuthFromEnv,
} from "@zyncbase/backend";
import type { AuthConfig, DisconnectDetail } from "@zyncbase/client";
import { createAppClient, type ZyncBaseActions } from "./schema-types";
import {
	DEFAULT_ROOM_TTL_MS,
	isRoomExpired,
	roomCodeFromNamespace,
	roomNamespace,
} from "./shared";
import { startWorker } from "./worker";

/** Every schema action; the type check fails when the schema gains or loses one. */
const ROOM_ACTIONS = Object.keys({
	create_room: true,
	join_room: true,
	add_card: true,
	remove_card: true,
	start_vote: true,
	extend_vote: true,
	cast_vote: true,
	retract_vote: true,
	close_vote: true,
	start_discussion: true,
	focus_topic: true,
	add_decision: true,
	close_room: true,
} satisfies Record<keyof ZyncBaseActions, true>) as (keyof ZyncBaseActions)[];

export interface QuorumWorkersOptions {
	url?: string;
	serviceSecret?: string;
	roomTtlMs?: number;
}

export interface QuorumWorkersHandle {
	/** Resolves if the dispatcher connection ends for good outside `stop()`. */
	lost: Promise<DisconnectDetail>;
	stop: () => Promise<void>;
}

/** Callers pick the namespace, so anything that is not a room is refused. */
function roomCode(namespace: string): string {
	const code = roomCodeFromNamespace(namespace);
	if (!code) throw new Error(`Not a room namespace: ${namespace}`);
	return code;
}

/**
 * One service connection registers every room action for `room:*`; the first
 * call for a room starts its worker on a connection bound to that room.
 */
export async function startQuorumWorkers(
	options: QuorumWorkersOptions = {},
): Promise<QuorumWorkersHandle> {
	const url = options.url ?? databaseUrlFromEnv();
	const roomTtlMs =
		options.roomTtlMs ??
		Number(process.env.QUORUM_ROOM_TTL_MS ?? DEFAULT_ROOM_TTL_MS);
	if (!Number.isSafeInteger(roomTtlMs) || roomTtlMs <= 0) {
		throw new Error("QUORUM_ROOM_TTL_MS must be a positive integer");
	}
	const auth = (sub: string): AuthConfig =>
		options.serviceSecret !== undefined
			? serviceAuth({ secret: options.serviceSecret, sub })
			: serviceAuthFromEnv(sub);

	let stopping: Promise<void> | undefined;
	const client = createAppClient({
		url,
		auth: auth("service:quorum"),
		storeNamespace: null,
	});
	const lost = new Promise<DisconnectDetail>((resolve) => {
		client.on("disconnected", (detail) => {
			if (!detail.retryable && !stopping) resolve(detail);
		});
	});
	try {
		await client.connect();
	} catch (error) {
		client.disconnect();
		throw error;
	}

	try {
		const dispatcher = await createActionDispatcher({
			client,
			pattern: "room:*",
			actions: ROOM_ACTIONS,
			maxWorkers: 100,
			// canEvict keeps live rooms and in-flight calls protect a room being
			// created, so no idle window is needed; each sweep frees the slots
			// taken by calls to rooms that are gone, closed, or made up.
			idleMs: 0,
			sweepIntervalMs: 10_000,
			start: async (namespace) => {
				const code = roomCode(namespace);
				const roomClient = createAppClient({
					url,
					auth: auth(`service:${code}`),
					storeNamespace: roomNamespace(code),
				});
				try {
					// Bounded so a stuck start fails the call instead of hanging it.
					await roomClient.connect({ timeoutMs: 5_000 });
					const room = await startWorker({
						code,
						client: roomClient,
						roomTtlMs,
					});
					return { client: roomClient, ...room };
				} catch (error) {
					roomClient.disconnect();
					throw error;
				}
			},
			canEvict: async (namespace, entry) => {
				const room = await entry.client.store
					.queryOne("rooms", { where: { room_code: roomCode(namespace) } })
					.catch(() => undefined);
				if (room === undefined) return false;
				return room === null || room.phase === "closed" || isRoomExpired(room);
			},
			onError: (error, namespace) => {
				console.error(`Quorum worker ${namespace}:`, error);
			},
		});
		return {
			lost,
			stop: () => {
				stopping ??= dispatcher.stop().finally(() => client.disconnect());
				return stopping;
			},
		};
	} catch (error) {
		client.disconnect();
		throw error;
	}
}

if (import.meta.main) {
	const workers = await startQuorumWorkers();
	const exit = (code: number) => {
		void workers.stop().then(
			() => process.exit(code),
			(error: unknown) => {
				console.error("Quorum workers failed to stop cleanly:", error);
				process.exit(1);
			},
		);
	};
	process.once("SIGINT", () => exit(0));
	process.once("SIGTERM", () => exit(0));
	// A supervisor restarts the process; staying up would serve nothing.
	void workers.lost.then((detail) => {
		console.error(
			`Quorum dispatcher disconnected for good (${detail.code}): ${detail.reason}`,
		);
		exit(1);
	});
}
