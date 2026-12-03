import { ErrorCodes, ZyncBaseError } from "@zyncbase/client";

export interface RetryOnConflictOptions {
	/** Total runs, including the first. Must be a positive integer. Defaults to 4. */
	attempts?: number;
}

/** True when a guarded write lost a race: its `if` condition no longer held. */
export function isConflict(error: unknown): boolean {
	return (
		error instanceof ZyncBaseError &&
		error.code === ErrorCodes.PRECONDITION_FAILED
	);
}

/**
 * Runs a read-decide-write step again when its guarded write fails with
 * `PRECONDITION_FAILED`. Each run must re-read what it decides on. Other
 * errors pass through at once; after the last attempt the conflict is
 * rethrown, so check it with `isConflict` to map it to your own error.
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
	for (let run = 1; ; run++) {
		try {
			return await attempt();
		} catch (error) {
			if (run >= attempts || !isConflict(error)) throw error;
		}
	}
}
