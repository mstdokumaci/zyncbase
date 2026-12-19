import { describe, expect, test } from "bun:test";
import * as fc from "fast-check";
import {
	AuthRequiredError,
	ErrorCodes,
	SchemaError,
	toConnectionError,
	toZyncError,
	ZyncBaseError,
} from "./errors";

/**
 * Property 11: ZyncBaseError construction from server response
 * Validates: Requirements 9.2
 */
describe("ZyncBaseError", () => {
	test("Property 11: error.code and error.message match server response payload", () => {
		fc.assert(
			fc.property(
				fc.record({ code: fc.string(), message: fc.string() }),
				(payload) => {
					const error = ZyncBaseError.fromServerResponse(payload);
					return (
						error.code === payload.code && error.message === payload.message
					);
				},
			),
			{ numRuns: 100 },
		);
	});

	test("UNIQUE_CONSTRAINT_VIOLATED derives validation category and is non-retryable", () => {
		const error = ZyncBaseError.fromServerResponse({
			code: ErrorCodes.UNIQUE_CONSTRAINT_VIOLATED,
			message: "Unique constraint violated",
		});
		expect(error.code).toBe("UNIQUE_CONSTRAINT_VIOLATED");
		expect(error.category).toBe("validation");
		expect(error.retryable).toBe(false);
	});

	test("RESOURCE_EXHAUSTED derives server category and is non-retryable", () => {
		const error = ZyncBaseError.fromServerResponse({
			code: ErrorCodes.RESOURCE_EXHAUSTED,
			message: "Subscription limit reached",
		});
		expect(error.code).toBe("RESOURCE_EXHAUSTED");
		expect(error.category).toBe("server");
		expect(error.retryable).toBe(false);
	});

	test("SESSION_CLAIMS_CHANGED derives authentication category and reconnects", () => {
		const error = ZyncBaseError.fromServerResponse({
			code: ErrorCodes.SESSION_CLAIMS_CHANGED,
			message: "Session claims changed; reconnect to re-authorize.",
		});
		expect(error.code).toBe("SESSION_CLAIMS_CHANGED");
		expect(error.category).toBe("authentication");
		expect(error.retryable).toBe(true);
	});

	test("AUTH_FAILED is an AuthRequiredError; other codes stay plain", () => {
		const error = ZyncBaseError.fromServerResponse({
			code: ErrorCodes.AUTH_FAILED,
			message: "bad credentials",
		});
		expect(error).toBeInstanceOf(AuthRequiredError);
		expect(error).toMatchObject({
			name: "AuthRequiredError",
			code: "AUTH_FAILED",
			category: "authentication",
			retryable: false,
		});
		const other = ZyncBaseError.fromServerResponse({
			code: ErrorCodes.PERMISSION_DENIED,
			message: "denied",
		});
		expect(other).not.toBeInstanceOf(AuthRequiredError);
		expect(new AuthRequiredError("signed out")).toMatchObject({
			code: "AUTH_FAILED",
			category: "authentication",
			retryable: false,
		});
	});

	test("PRECONDITION_FAILED derives state category and is non-retryable", () => {
		const error = ZyncBaseError.fromServerResponse({
			code: ErrorCodes.PRECONDITION_FAILED,
			message: "Write precondition did not hold",
		});
		expect(error.code).toBe("PRECONDITION_FAILED");
		expect(error.category).toBe("state");
		expect(error.retryable).toBe(false);
	});
});

describe("toZyncError", () => {
	test("passes a ZyncBaseError through unchanged", () => {
		const original = new ZyncBaseError("already normalized", {
			code: ErrorCodes.RATE_LIMITED,
			category: "rate_limit",
			retryable: true,
		});
		expect(toZyncError(original, "fallback")).toBe(original);
	});

	test("wraps an Error as a retryable INTERNAL_ERROR", () => {
		const error = toZyncError(new Error("boom"), "fallback");
		expect(error).toMatchObject({
			code: ErrorCodes.INTERNAL_ERROR,
			category: "server",
			retryable: true,
			message: "boom",
		});
	});

	test("uses the fallback message for non-Error values and honors retryable=false", () => {
		expect(toZyncError("nope", "fallback")).toMatchObject({
			message: "fallback",
			retryable: true,
		});
		expect(toZyncError(null, "fallback", false)).toMatchObject({
			code: ErrorCodes.INTERNAL_ERROR,
			retryable: false,
		});
	});

	test("maps schema path errors to their public codes", () => {
		expect(
			toZyncError(new SchemaError("unknown field", "FIELD_NOT_FOUND"), "x"),
		).toMatchObject({
			code: ErrorCodes.FIELD_NOT_FOUND,
			category: "validation",
			retryable: false,
			message: "unknown field",
		});
		expect(
			toZyncError(new SchemaError("bad path", "INVALID_PATH"), "x"),
		).toMatchObject({
			code: ErrorCodes.INVALID_PATH,
			category: "client",
			retryable: false,
		});
		expect(
			toZyncError(new SchemaError("unknown table", "TABLE_NOT_FOUND"), "x"),
		).toMatchObject({
			code: ErrorCodes.COLLECTION_NOT_FOUND,
			category: "validation",
			retryable: false,
		});
	});

	test("leaves non-path SchemaError codes on the internal path", () => {
		expect(
			toZyncError(new SchemaError("unknown action", "ACTION_NOT_FOUND"), "x"),
		).toMatchObject({
			code: ErrorCodes.INTERNAL_ERROR,
			category: "server",
			retryable: true,
		});
	});
});

describe("toConnectionError", () => {
	test("passes a ZyncBaseError through unchanged", () => {
		const original = new ZyncBaseError("already normalized", {
			code: ErrorCodes.AUTH_FAILED,
			category: "authentication",
			retryable: false,
		});
		expect(toConnectionError(original, "fallback")).toBe(original);
	});

	test("wraps an Error as a retryable CONNECTION_FAILED", () => {
		expect(
			toConnectionError(new Error("socket died"), "fallback"),
		).toMatchObject({
			code: ErrorCodes.CONNECTION_FAILED,
			category: "network",
			retryable: true,
			message: "socket died",
		});
		expect(toConnectionError(undefined, "fallback").message).toBe("fallback");
	});
});
