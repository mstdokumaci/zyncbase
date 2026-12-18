const std = @import("std");

const comptimeEncodeKey = @import("comptime.zig").comptimeEncodeKey;

pub const WireError = struct {
    code: []const u8,
    message: []const u8,
    retry_after_ms: ?u64 = null,
};

fn wireError(comptime code: []const u8, comptime message: []const u8) WireError {
    return .{
        .code = comptimeEncodeKey(code),
        .message = comptimeEncodeKey(message),
    };
}

const internal_error = wireError("INTERNAL_ERROR", "Zig core failure");

pub const response_too_large = wireError("RESPONSE_TOO_LARGE", "Query response exceeded the configured maximum size; reduce the query limit");

const wire_error_map = std.StaticStringMap(WireError).initComptime(.{
    .{ "UnknownTable", wireError("COLLECTION_NOT_FOUND", "Collection missing in schema") },
    .{ "UnknownField", wireError("FIELD_NOT_FOUND", "Field missing in schema") },
    .{ "ImmutableField", wireError("IMMUTABLE_FIELD", "Attempted to modify a system-protected field") },
    .{ "TypeMismatch", wireError("SCHEMA_VALIDATION_FAILED", "Field type mismatch") },
    .{ "ConstraintViolation", wireError("SCHEMA_VALIDATION_FAILED", "Schema constraint violation") },
    .{ "UniqueConstraintViolation", wireError("UNIQUE_CONSTRAINT_VIOLATED", "Unique constraint violated") },
    .{ "DocumentIdConflict", wireError("UNIQUE_CONSTRAINT_VIOLATED", "Document id already exists in another namespace") },
    .{ "MissingRequiredField", wireError("SCHEMA_VALIDATION_FAILED", "Required field missing during document creation") },
    .{ "NullNotAllowed", wireError("SCHEMA_VALIDATION_FAILED", "Required field cannot be null") },
    .{ "SchemaValidationFailed", wireError("SCHEMA_VALIDATION_FAILED", "Schema validation failed") },
    .{ "EnumViolation", wireError("SCHEMA_VALIDATION_FAILED", "Value not in allowed enum values") },
    .{ "PatternViolation", wireError("SCHEMA_VALIDATION_FAILED", "Value does not match required pattern") },
    .{ "FormatViolation", wireError("SCHEMA_VALIDATION_FAILED", "Value does not match required format") },
    .{ "LengthViolation", wireError("SCHEMA_VALIDATION_FAILED", "Value length outside allowed range") },
    .{ "RangeViolation", wireError("SCHEMA_VALIDATION_FAILED", "Numeric value outside allowed range") },
    .{ "PreconditionFailed", wireError("PRECONDITION_FAILED", "Write precondition did not hold; the write was not applied") },
    .{ "IncrementNotSupported", wireError("SCHEMA_VALIDATION_FAILED", "Atomic increments require an unconstrained, non-unique integer field") },
    .{ "IncrementValueAuthUnsupported", wireError("SCHEMA_VALIDATION_FAILED", "Atomic increments are not supported when the collection's write rule references $value; use schema bounds and 'if' for result invariants") },
    .{ "InvalidIncrement", wireError("SCHEMA_VALIDATION_FAILED", "Increment delta must be a non-zero integer") },
    .{ "PreconditionTooLarge", wireError("MESSAGE_TOO_LARGE", "Write precondition exceeds the condition limit") },
    .{ "QueryLimitTooLarge", wireError("INVALID_MESSAGE", "Query limit exceeds 10000; page with after") },
    .{ "FilterTooLarge", wireError("MESSAGE_TOO_LARGE", "Filter exceeds 64 conditions or 1024 in/notIn items") },
    .{ "EmptyPrecondition", wireError("INVALID_MESSAGE", "Write precondition requires at least one condition") },
    .{ "InvalidPrecondition", wireError("INVALID_MESSAGE", "Write precondition is always true") },
    .{ "InvalidArrayElement", wireError("INVALID_ARRAY_ELEMENT", "Array field contains non-literal value") },
    .{ "InvalidFieldName", wireError("INVALID_FIELD_NAME", "Field name contains forbidden characters") },
    .{ "InvalidMessageFormat", wireError("INVALID_MESSAGE_FORMAT", "Malformed MessagePack frame") },
    .{ "InvalidMessageType", wireError("INVALID_MESSAGE_TYPE", "Only binary MessagePack frames are supported") },
    .{ "UnknownMessageType", wireError("INVALID_MESSAGE_TYPE", "Unknown or invalid message type") },
    .{ "MissingRequiredFields", wireError("INVALID_MESSAGE", "Request missing required fields") },
    .{ "MissingSubscriptionId", wireError("INVALID_MESSAGE_FORMAT", "Request missing subscription ID") },
    .{ "InvalidPayload", wireError("INVALID_MESSAGE", "Invalid payload structure") },
    .{ "InvalidConditionFormat", wireError("INVALID_MESSAGE", "Invalid query filter format") },
    .{ "InvalidOperatorCode", wireError("INVALID_MESSAGE", "Unknown query operator") },
    .{ "InvalidSortFormat", wireError("INVALID_MESSAGE", "Malformed sort parameters") },
    .{ "MissingOperand", wireError("INVALID_MESSAGE", "Query operator is missing an operand") },
    .{ "UnexpectedOperand", wireError("INVALID_MESSAGE", "Query operator does not accept an operand") },
    .{ "InvalidOperandType", wireError("INVALID_MESSAGE", "Query operand type is invalid for this field") },
    .{ "InvalidInOperand", wireError("INVALID_MESSAGE", "IN and NOT IN require an array operand") },
    .{ "NullOperandUnsupported", wireError("INVALID_MESSAGE", "Null is not allowed as a query operand") },
    .{ "UnsupportedOperatorForFieldType", wireError("INVALID_MESSAGE", "Query operator is not supported for this field type") },
    .{ "UnsupportedSortFieldType", wireError("INVALID_MESSAGE", "Array fields cannot be used for sorting") },
    .{ "InvalidCursorSortValue", wireError("INVALID_MESSAGE", "Cursor sort value does not match the active sort field") },
    .{ "InvalidSubscriptionId", wireError("INVALID_MESSAGE", "Invalid subscription ID format") },
    .{ "SubscriptionNotFound", wireError("SUBSCRIPTION_NOT_FOUND", "Subscription not found") },
    .{ "MissingExternalIdentity", wireError("AUTH_FAILED", "Identity verification failed") },
    .{ "AuthFailed", wireError("AUTH_FAILED", "Identity verification failed") },
    .{ "TokenExpired", wireError("TOKEN_EXPIRED", "Session has expired") },
    .{ "PermissionDenied", wireError("PERMISSION_DENIED", "Rule blocked operation") },
    .{ "AccessDenied", wireError("PERMISSION_DENIED", "Rule blocked operation") },
    .{ "SessionNotReady", wireError("SESSION_NOT_READY", "Scoped session is not ready") },
    .{ "NamespaceUnauthorized", wireError("NAMESPACE_UNAUTHORIZED", "No access to namespace") },
    .{ "NamespaceSwitchRejected", wireError("NAMESPACE_SWITCH_REJECTED", "Namespace switching is not allowed when users.namespaced is enabled") },
    .{ "MaxDepthExceeded", wireError("MESSAGE_TOO_LARGE", "Payload too big") },
    .{ "BinDataLengthTooLong", wireError("MESSAGE_TOO_LARGE", "Binary payload exceeds maximum length") },
    .{ "StringTooLong", wireError("MESSAGE_TOO_LARGE", "String payload exceeds maximum length") },
    .{ "ExtDataTooLarge", wireError("MESSAGE_TOO_LARGE", "Payload too big") },
    .{ "RateLimited", wireError("RATE_LIMITED", "Too many requests") },
    .{ "WriteQueueFull", wireError("RATE_LIMITED", "Server write queue is full; the write was not applied") },
    .{ "ReadQueueFull", wireError("RATE_LIMITED", "Server read queue is full") },
    .{ "TooManySubscriptions", wireError("RESOURCE_EXHAUSTED", "Subscription limit reached") },
    .{ "RequestSuperseded", wireError("REQUEST_SUPERSEDED", "Scope superseded by newer request") },
    .{ "BatchTooLarge", wireError("BATCH_TOO_LARGE", "Batch exceeds 500 operations") },
    .{ "EngineUnhealthy", wireError("ENGINE_UNHEALTHY", "Write engine is in a degraded state") },
    .{ "NoActionWorker", wireError("NO_ACTION_WORKER", "No worker is registered for this action") },
    .{ "ActionTimeout", wireError("ACTION_TIMEOUT", "Worker did not reply before the deadline; the action may still execute") },
    .{ "WorkerDisconnected", wireError("WORKER_DISCONNECTED", "Worker disconnected while processing a sync action; it may have partially executed") },
    .{ "UnknownAction", wireError("SCHEMA_VALIDATION_FAILED", "Action is not present in the loaded schema") },
    .{ "TooManyPatterns", wireError("RESOURCE_EXHAUSTED", "Action pattern registration limit reached") },
});

pub fn getWireError(err: anyerror) WireError {
    return wire_error_map.get(@errorName(err)) orelse internal_error;
}
