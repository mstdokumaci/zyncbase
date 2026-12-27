const std = @import("std");

const wire_errors = @import("errors.zig");

const testing = std.testing;

test "getWireError: maps errors to distinct non-empty public codes and messages" {
    const err1 = wire_errors.getWireError(error.UnknownTable);
    const err2 = wire_errors.getWireError(error.UnknownField);
    try testing.expect(err1.code.len > 0 and err1.message.len > 0);
    try testing.expect(err2.code.len > 0 and err2.message.len > 0);
    try testing.expect(!std.mem.eql(u8, err1.code, err2.code));
}

test "getWireError: query parser errors keep distinct human messages" {
    const check = struct {
        fn run(comptime err: anyerror, comptime expected: []const u8) !void {
            try testing.expectEqualStrings(expected, wire_errors.getWireError(err).message);
        }
    }.run;

    try check(error.MissingOperand, "Query operator is missing an operand");
    try check(error.UnexpectedOperand, "Query operator does not accept an operand");
    try check(error.InvalidInOperand, "IN and NOT IN require an array operand");
    try check(error.NullOperandUnsupported, "Null is not allowed as a query operand");
    try check(error.UnsupportedOperatorForFieldType, "Query operator is not supported for this field type");
    try check(error.InvalidCursorSortValue, "Cursor sort value does not match the active sort field");
}

test "getWireError: unique constraint violation maps to its public code" {
    const check = struct {
        fn run(comptime err: anyerror, comptime expected_code: []const u8, comptime expected_message: []const u8) !void {
            const wire_err = wire_errors.getWireError(err);
            try testing.expectEqualStrings(expected_code, wire_err.code);
            try testing.expectEqualStrings(expected_message, wire_err.message);
        }
    }.run;

    try check(error.UniqueConstraintViolation, "UNIQUE_CONSTRAINT_VIOLATED", "Unique constraint violated");
    // Generic constraint violations keep the existing public code.
    try check(error.ConstraintViolation, "SCHEMA_VALIDATION_FAILED", "Schema constraint violation");
    try check(error.NullNotAllowed, "SCHEMA_VALIDATION_FAILED", "Required field cannot be null");
    // Admission rejections: full queues are transient, a subscription cap is not.
    try check(error.WriteQueueFull, "RATE_LIMITED", "Server write queue is full; the write was not applied");
    try check(error.ReadQueueFull, "RATE_LIMITED", "Server read queue is full");
    try check(error.TooManySubscriptions, "RESOURCE_EXHAUSTED", "Subscription limit reached");
    try check(error.FilterTooLarge, "MESSAGE_TOO_LARGE", "Filter exceeds 64 conditions or 1024 in/notIn items");
    try check(error.ResponseTooLarge, "RESPONSE_TOO_LARGE", "Query response exceeded the configured maximum size; reduce the query limit");
}
