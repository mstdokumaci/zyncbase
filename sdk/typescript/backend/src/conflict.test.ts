import { describe, expect, test } from "bun:test";
import { ErrorCodes, ZyncBaseError } from "@zyncbase/client";
import { isConflict, isUniqueViolation, retryOnConflict } from "./conflict";

function conflict(): ZyncBaseError {
	return new ZyncBaseError("condition failed", {
		code: ErrorCodes.PRECONDITION_FAILED,
		category: "state",
		retryable: false,
	});
}

describe("retryOnConflict", () => {
	test("reruns the step until the guarded write succeeds", async () => {
		let runs = 0;
		const result = await retryOnConflict(async () => {
			runs++;
			if (runs < 3) throw conflict();
			return "done";
		});
		expect(result).toBe("done");
		expect(runs).toBe(3);
	});

	test("rethrows the last conflict after the final attempt", async () => {
		let runs = 0;
		const error = await retryOnConflict(
			async () => {
				runs++;
				throw conflict();
			},
			{ attempts: 2 },
		).catch((caught: unknown) => caught);
		expect(isConflict(error)).toBe(true);
		expect(runs).toBe(2);
	});

	test("rejects an invalid attempts limit before running the step", async () => {
		for (const attempts of [0, -1, 1.5, Number.NaN, Number.POSITIVE_INFINITY]) {
			let runs = 0;
			await expect(
				retryOnConflict(
					async () => {
						runs++;
					},
					{ attempts },
				),
			).rejects.toThrow("positive integer");
			expect(runs).toBe(0);
		}
	});

	test("passes other errors through without retrying", async () => {
		let runs = 0;
		const failure = new Error("boom");
		await expect(
			retryOnConflict(async () => {
				runs++;
				throw failure;
			}),
		).rejects.toBe(failure);
		expect(runs).toBe(1);
	});

	test("retryIf replaces the default conflict predicate", async () => {
		let runs = 0;
		const result = await retryOnConflict(
			async () => {
				runs++;
				if (runs < 3) throw new Error("transient");
				return "ok";
			},
			{
				retryIf: (error) =>
					error instanceof Error && error.message === "transient",
			},
		);
		expect(result).toBe("ok");
		expect(runs).toBe(3);
	});

	test("isUniqueViolation matches only unique-constraint errors", () => {
		const unique = new ZyncBaseError("duplicate", {
			code: ErrorCodes.UNIQUE_CONSTRAINT_VIOLATED,
			category: "validation",
			retryable: false,
		});
		expect(isUniqueViolation(unique)).toBe(true);
		expect(isUniqueViolation(conflict())).toBe(false);
		expect(isUniqueViolation(new Error("duplicate"))).toBe(false);
	});
});
