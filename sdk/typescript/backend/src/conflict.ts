import { isConflict } from "@zyncbase/client";

export { isConflict, isUniqueViolation } from "@zyncbase/client";

export interface RetryOnConflictOptions {
	/** Total runs, including the first. Must be a positive integer. Defaults to 4. */
	attempts?: number;
	/** Predicate matching errors that trigger another attempt. Defaults to `isConflict`. */
	retryIf?: (error: unknown) => boolean;
}

/**
 * Runs a read-decide-write step again when its guarded write fails with
 * `PRECONDITION_FAILED`. Each run must re-read what it decides on. Other
 * errors pass through at once; after the last attempt the conflict is
 * rethrown, so check it with `isConflict` to map it to your own error.
 * `retryIf` replaces the retry predicate for other optimistic failures.
 */
export async function retryOnConflict<T>(
	attempt: () => Promise<T>,
	options: RetryOnConflictOptions = {},
): Promise<T> {
	const attempts = options.attempts ?? 4;
	if (!Number.isInteger(attempts) || attempts < 1) {
		throw new RangeError(
			"retryOnConflict: attempts must be a positive integer",
		);
	}
	const shouldRetry = options.retryIf ?? isConflict;
	for (let run = 1; ; run++) {
		try {
			return await attempt();
		} catch (error) {
			if (run >= attempts || !shouldRetry(error)) throw error;
		}
	}
}
