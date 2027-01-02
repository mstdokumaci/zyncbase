import { afterAll, beforeAll, describe, setDefaultTimeout } from "bun:test";
import {
	buildServerIfNeeded,
	cleanupE2EArtifacts,
	PRESENCE_E2E_JWT_SECRET,
	resetE2ERoots,
	runE2ETest,
	SANITIZER_RUN,
	SERVER_BIN,
	test,
	withServer,
} from "./harness";
import { run as runActions } from "./test-actions";
import { run as runAuthRefresh } from "./test-auth-refresh";
import {
	ALLOWED_ORIGIN,
	run as runAuthTicket,
	WILDCARD_ORIGIN,
} from "./test-auth-ticket";
import { run as runBackpressure } from "./test-backpressure";
import { run as runBackup } from "./test-backup";
import { run as runBatch } from "./test-batch";
import { run as runComboStress } from "./test-combo-stress";
import { run as runConditional } from "./test-conditional";
import { run as runConnectionLimit } from "./test-connection-limit";
import { run as runCrash } from "./test-crash";
import { run as runCrossReactorChurn } from "./test-cross-reactor-churn";
import { run as runErrors } from "./test-errors";
import { run as runFilterConformance } from "./test-filter-conformance";
import { run as runFilters } from "./test-filters";
import { run as runGlobalSubscription } from "./test-global-subscription";
import { run as runGoogleAuth } from "./test-google-auth";
import { run as runLauncher } from "./test-launcher";
import { runLogHygiene, runStderrBackpressure } from "./test-log-resilience";
import { run as runMigrations } from "./test-migrations";
import {
	run as runObservability,
	runDisabled as runObservabilityDisabled,
	STATS_TOKEN,
} from "./test-observability";
import { run as runPersistence } from "./test-persistence";
import { run as runPresence } from "./test-presence";
import { run as runPresenceLayers } from "./test-presence-layers";
import { run as runPresenceStress } from "./test-presence-stress";
import { run as runResponseLimit } from "./test-response-limit";
import { run as runServiceAuth } from "./test-service-auth";
import { run as runShutdown } from "./test-shutdown";
import { run as runShutdownLoad } from "./test-shutdown-load";
import { run as runSorting } from "./test-sorting";
import { run as runStartupErrors } from "./test-startup-errors";
import { run as runStoreOnly } from "./test-store-only";
import { run as runSubjectLimit } from "./test-subject-limit";
import { run as runSync } from "./test-sync";
import { run as runYjs } from "./test-yjs";

setDefaultTimeout(SANITIZER_RUN ? 300_000 : 90_000);

beforeAll(
	() => {
		buildServerIfNeeded();
		resetE2ERoots();
	},
	{ timeout: 300_000 },
);

afterAll(() => {
	cleanupE2EArtifacts();
});

describe("ZyncBase E2E", () => {
	test("bi-directional sync, batch operations, and error reporting", async () => {
		await runE2ETest(
			"Bi-directional sync, batch operations, and errors",
			async (ctx) => {
				await withServer(
					ctx,
					{
						schemaPath: ctx.schemaPath("schema-sync.json"),
						dataDir: ctx.dataPath("sync"),
						configName: "zyncbase-config-sync.json",
						authPath: ctx.schemaPath("auth-allow-all.json"),
					},
					async ({ port }) => {
						await runSync(port);
						await runBatch(port);
						await runErrors(port);
					},
				);
			},
		);
	});

	test("a store-only app connects without presence authorization", async () => {
		await runE2ETest("Store-only session", async (ctx) => {
			await withServer(
				ctx,
				{
					schemaPath: ctx.schemaPath("schema-sync.json"),
					dataDir: ctx.dataPath("store-only"),
					configName: "zyncbase-config-store-only.json",
					authPath: ctx.schemaPath("auth-store-only.json"),
				},
				async ({ port }) => {
					await runStoreOnly(port);
				},
			);
		});
	});

	test("conditional writes and atomic increments", async () => {
		await runE2ETest(
			"Conditional writes and atomic increments",
			async (ctx) => {
				await withServer(
					ctx,
					{
						schemaPath: ctx.schemaPath("schema-conditional.json"),
						dataDir: ctx.dataPath("conditional"),
						configName: "zyncbase-config-conditional.json",
						authPath: ctx.schemaPath("auth-allow-all.json"),
					},
					async ({ port }) => {
						await runConditional(port);
					},
				);
			},
		);
	});

	test("HTTP observability endpoints (/health, /stats, /metrics)", async () => {
		await runE2ETest("Observability endpoints", async (ctx) => {
			await withServer(
				ctx,
				{
					schemaPath: ctx.schemaPath("schema-sync.json"),
					dataDir: ctx.dataPath("observability"),
					configName: "zyncbase-config-observability.json",
					authPath: ctx.schemaPath("auth-allow-all.json"),
					statsToken: STATS_TOKEN,
				},
				async ({ port }) => {
					await runObservability(port);
				},
			);
		});
	});

	test("HTTP observability endpoints are hidden without a token", async () => {
		await runE2ETest("Observability endpoints disabled", async (ctx) => {
			await withServer(
				ctx,
				{
					schemaPath: ctx.schemaPath("schema-sync.json"),
					dataDir: ctx.dataPath("observability-disabled"),
					configName: "zyncbase-config-observability-disabled.json",
					authPath: ctx.schemaPath("auth-allow-all.json"),
				},
				async ({ port }) => {
					await runObservabilityDisabled(port);
				},
			);
		});
	});

	test("persistence survives server restart", async () => {
		await runE2ETest("Persistence", async (ctx) => {
			const serverOptions = {
				schemaPath: ctx.schemaPath("schema-persistence.json"),
				dataDir: ctx.dataPath("persistence"),
				configName: "zyncbase-config-persistence.json",
			};

			await withServer(ctx, serverOptions, async ({ port }) => {
				await runPersistence("set", port, ctx.artifactDir);
			});
			await withServer(ctx, serverOptions, async ({ port }) => {
				await runPersistence("get", port, ctx.artifactDir);
			});
		});
	});

	test("filtered subscriptions stay consistent", async () => {
		await runE2ETest("Filtered subscriptions", async (ctx) => {
			await withServer(
				ctx,
				{
					schemaPath: ctx.schemaPath("schema-filters.json"),
					dataDir: ctx.dataPath("filters"),
					configName: "zyncbase-config-filters.json",
				},
				async ({ port }) => {
					await runFilters(port);
					await runSorting(port);
				},
			);
		});
	});

	test("subscribing to a non-namespaced collection sees changes from other namespaces", async () => {
		await runE2ETest("Global collection subscription", async (ctx) => {
			await withServer(
				ctx,
				{
					schemaPath: ctx.schemaPath("schema-global.json"),
					dataDir: ctx.dataPath("global-subscription"),
					configName: "zyncbase-config-global.json",
					authPath: ctx.schemaPath("auth-allow-all.json"),
				},
				async ({ port }) => {
					await runGlobalSubscription(port);
				},
			);
		});
	});

	test("server filter matching agrees with the SDK evaluator", async () => {
		await runE2ETest("Filter conformance", async (ctx) => {
			await withServer(
				ctx,
				{
					schemaPath: ctx.schemaPath("schema-filter-conformance.json"),
					dataDir: ctx.dataPath("filter-conformance"),
					configName: "zyncbase-config-filter-conformance.json",
				},
				async ({ port }) => {
					await runFilterConformance(port);
				},
			);
		});
	});

	test("presence: user state, shared state, merge, namespace switch", async () => {
		await runE2ETest("Presence", async (ctx) => {
			await withServer(
				ctx,
				{
					schemaPath: ctx.schemaPath("schema-presence.json"),
					dataDir: ctx.dataPath("presence"),
					configName: "zyncbase-config-presence.json",
					authPath: ctx.schemaPath("auth-allow-all.json"),
					jwtSecret: PRESENCE_E2E_JWT_SECRET,
					idleTimeoutSeconds: 239,
				},
				async ({ port }) => {
					await runPresence(port, PRESENCE_E2E_JWT_SECRET);
				},
			);
		});
	});

	test("a layer-only client publishes its merged presence layers", async () => {
		await runE2ETest("Presence layers", async (ctx) => {
			await withServer(
				ctx,
				{
					schemaPath: ctx.schemaPath("schema-presence.json"),
					dataDir: ctx.dataPath("presence-layers"),
					configName: "zyncbase-config-presence-layers.json",
					authPath: ctx.schemaPath("auth-allow-all.json"),
					jwtSecret: PRESENCE_E2E_JWT_SECRET,
				},
				async ({ port }) => {
					await runPresenceLayers(port, PRESENCE_E2E_JWT_SECRET);
				},
			);
		});
	});

	test("presence: 2,000 clients across two rooms stay consistent", async () => {
		await runE2ETest("Presence stress", async (ctx) => {
			await withServer(
				ctx,
				{
					schemaPath: ctx.schemaPath("schema-presence.json"),
					dataDir: ctx.dataPath("presence-stress"),
					configName: "zyncbase-config-presence-stress.json",
					authPath: ctx.schemaPath("auth-allow-all.json"),
					jwtSecret: PRESENCE_E2E_JWT_SECRET,
					idleTimeoutSeconds: 239,
				},
				async ({ port }) => {
					await runPresenceStress(port, PRESENCE_E2E_JWT_SECRET);
				},
			);
		});
	});

	test("actions: service workers, dispatchers, draining stop, errors, and authorization", async () => {
		await runE2ETest("Actions", async (ctx) => {
			await withServer(
				ctx,
				{
					schemaPath: ctx.schemaPath("schema-actions.json"),
					dataDir: ctx.dataPath("actions"),
					configName: "zyncbase-config-actions.json",
					authPath: ctx.schemaPath("auth-actions.json"),
					jwtSecret: PRESENCE_E2E_JWT_SECRET,
				},
				async ({ port }) => {
					await runActions(port, PRESENCE_E2E_JWT_SECRET);
				},
			);
		});
	});

	test("query response over the configured size limit fails with RESPONSE_TOO_LARGE", async () => {
		await runE2ETest("Response limit", async (ctx) => {
			await withServer(
				ctx,
				{
					schemaPath: ctx.schemaPath("schema-sync.json"),
					dataDir: ctx.dataPath("response-limit"),
					configName: "zyncbase-config-response-limit.json",
					authPath: ctx.schemaPath("auth-allow-all.json"),
					maxQueryResponseSize: 1024,
				},
				async ({ port }) => {
					await runResponseLimit(port);
				},
			);
		});
	});

	test("/auth/ticket limits bodies and origins, and WebSocket upgrades check origins", async () => {
		await runE2ETest("Ticket body and origin limits", async (ctx) => {
			await withServer(
				ctx,
				{
					schemaPath: ctx.schemaPath("schema-sync.json"),
					dataDir: ctx.dataPath("ticket-body-limit"),
					configName: "zyncbase-config-ticket-body-limit.json",
					allowedOrigins: [ALLOWED_ORIGIN, WILDCARD_ORIGIN],
				},
				async ({ port }) => {
					await runAuthTicket(port);
				},
			);
		});
	});

	test("auth refresh with changed claims reconnects and re-authorizes", async () => {
		await runE2ETest("Claims-change refresh", async (ctx) => {
			await withServer(
				ctx,
				{
					schemaPath: ctx.schemaPath("schema-sync.json"),
					dataDir: ctx.dataPath("auth-refresh"),
					configName: "zyncbase-config-auth-refresh.json",
					authPath: ctx.schemaPath("auth-claims.json"),
					jwtSecret: PRESENCE_E2E_JWT_SECRET,
				},
				async ({ port }) => {
					await runAuthRefresh(port, PRESENCE_E2E_JWT_SECRET);
				},
			);
		});
	});

	test("zyncbase/dev: database port 0 and an ephemeral data dir", async () => {
		await runE2ETest("Launcher", async (ctx) => {
			await runLauncher(ctx, SERVER_BIN);
		});
	});

	test("service tokens get $session.isService and keep their subject namespace", async () => {
		await runE2ETest("Service auth", async (ctx) => {
			await withServer(
				ctx,
				{
					schemaPath: ctx.schemaPath("schema-sync.json"),
					dataDir: ctx.dataPath("service-auth"),
					configName: "zyncbase-config-service-auth.json",
					authPath: ctx.schemaPath("auth-service.json"),
					jwtSecret: PRESENCE_E2E_JWT_SECRET,
				},
				async ({ port }) => {
					await runServiceAuth(port, PRESENCE_E2E_JWT_SECRET);
				},
			);
		});
	});

	test("Google OIDC login exchanges RS256 id_token for isolated session token", async () => {
		await runE2ETest("Google auth", async (ctx) => {
			await runGoogleAuth(ctx);
		});
	});

	test("Yjs provider syncs, chunks, snapshots, and cascades", async () => {
		await runE2ETest("Yjs provider", async (ctx) => {
			await withServer(
				ctx,
				{
					schemaPath: ctx.schemaPath("schema-yjs.json"),
					dataDir: ctx.dataPath("yjs"),
					configName: "zyncbase-config-yjs.json",
					authPath: ctx.schemaPath("auth-allow-all.json"),
					jwtSecret: PRESENCE_E2E_JWT_SECRET,
					maxMessagesPerSecond: 10_000,
				},
				async ({ port }) => {
					await runYjs(port, PRESENCE_E2E_JWT_SECRET);
				},
			);
		});
	});

	test("combo stress: 10k clients with filtered store + presence across 4 processes", async () => {
		await runE2ETest("Combo stress", async (ctx) => {
			await withServer(
				ctx,
				{
					schemaPath: ctx.schemaPath("schema-combo-stress.json"),
					dataDir: ctx.dataPath("combo-stress"),
					configName: "zyncbase-config-combo-stress.json",
					authPath: ctx.schemaPath("auth-allow-all.json"),
					jwtSecret: PRESENCE_E2E_JWT_SECRET,
					idleTimeoutSeconds: 239,
				},
				async ({ port }) => {
					await runComboStress(port, PRESENCE_E2E_JWT_SECRET);
				},
			);
		});
	});

	test("SIGTERM/SIGINT shut down gracefully", async () => {
		await runE2ETest("Graceful shutdown signals", async (ctx) => {
			await runShutdown(ctx);
		});
	});

	test("connection limit rejects without wedging the server", async () => {
		await runE2ETest("Connection limit", async (ctx) => {
			await runConnectionLimit(ctx);
		});
	});

	test("client-rejection log hygiene and text-frame close", async () => {
		await runE2ETest("Client-rejection log hygiene", async (ctx) => {
			await runLogHygiene(ctx);
		});
	});

	test("reactors stay live with a full, undrained stderr pipe", async () => {
		await runE2ETest("Full stderr pipe liveness", async (ctx) => {
			await runStderrBackpressure(ctx);
		});
	});

	test("connection limit per subject rejects only that subject", async () => {
		await runE2ETest("Subject connection limit", async (ctx) => {
			await withServer(
				ctx,
				{
					schemaPath: ctx.schemaPath("schema-sync.json"),
					dataDir: ctx.dataPath("subject-limit"),
					configName: "zyncbase-config-subject-limit.json",
					authPath: ctx.schemaPath("auth-allow-all.json"),
					jwtSecret: PRESENCE_E2E_JWT_SECRET,
					maxConnectionsPerSubject: 1,
				},
				async ({ port }) => {
					await runSubjectLimit(port, PRESENCE_E2E_JWT_SECRET);
				},
			);
		});
	});

	test("backup, verify, and restore", async () => {
		await runE2ETest("Backup and restore", async (ctx) => {
			await runBackup(ctx);
		});
	});

	test("startup errors name the file and the problem", async () => {
		await runE2ETest("Startup errors", async (ctx) => {
			await runStartupErrors(ctx);
		});
	});
	test("schema migrations: refuse, scaffold, check, and apply at startup", async () => {
		await runE2ETest("Schema migrations", async (ctx) => {
			await runMigrations(ctx);
		});
	});

	test("committed writes survive SIGKILL", async () => {
		await runE2ETest("Crash recovery", async (ctx) => {
			await runCrash(ctx);
		});
	});

	test("cross-reactor subscription churn converges under concurrent writes", async () => {
		await runE2ETest("Cross-reactor churn", async (ctx) => {
			await withServer(
				ctx,
				{
					schemaPath: ctx.schemaPath("schema-tsan.json"),
					dataDir: ctx.dataPath("cross-reactor-churn"),
					configName: "zyncbase-config-cross-reactor-churn.json",
					authPath: ctx.schemaPath("auth-allow-all.json"),
					jwtSecret: PRESENCE_E2E_JWT_SECRET,
					performance: { batchTimeout: 30 },
				},
				async ({ port }) => {
					await runCrossReactorChurn(port);
				},
			);
		});
	});

	test("SIGTERM under active load drains and preserves committed writes", async () => {
		await runE2ETest("Shutdown under load", async (ctx) => {
			await runShutdownLoad(ctx);
		});
	});

	test("slow consumer backpressure closes only the slow subscriber", async () => {
		await runE2ETest("Backpressure slow consumer", async (ctx) => {
			await withServer(
				ctx,
				{
					schemaPath: ctx.schemaPath("schema-tsan.json"),
					dataDir: ctx.dataPath("backpressure"),
					configName: "zyncbase-config-backpressure.json",
					authPath: ctx.schemaPath("auth-allow-all.json"),
					jwtSecret: PRESENCE_E2E_JWT_SECRET,
					performance: { batchTimeout: 10 },
				},
				async ({ port }) => {
					await runBackpressure(port);
				},
			);
		});
	});
});
