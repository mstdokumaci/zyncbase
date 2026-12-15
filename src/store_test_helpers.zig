const std = @import("std");

const msgpack_test_helpers = @import("msgpack_test_helpers.zig");
const msgpack_utils = @import("msgpack_utils.zig");
const schema_types = @import("schema/types.zig");
const typed_doc_id = @import("typed/doc_id.zig");
const MessageType = @import("wire/message_type.zig").MessageType;

pub fn createStoreSetMessageWithPayload(
    allocator: std.mem.Allocator,
    id: u64,
    _namespace_id: i64,
    table_index: usize,
    doc_id_value: typed_doc_id.DocId,
    value: msgpack_utils.Payload,
) ![]u8 {
    _ = _namespace_id;
    var buf = std.Io.Writer.Allocating.init(allocator);
    errdefer buf.deinit();
    const writer = &buf.writer;

    try writer.writeByte(0x95); // fixarray(5): [type, id, path, value, if]
    try msgpack_utils.encode(msgpack_utils.Payload.uintToPayload(@backingInt(MessageType.store_set)), writer);

    try writer.writeByte(0xcf); // uint64
    try writer.writeInt(u64, id, .big);

    try writer.writeByte(0x92); // path = [table_index, doc_id]
    try writer.writeByte(0xcf); // uint64
    try writer.writeInt(u64, table_index, .big);

    const doc_id_bytes = typed_doc_id.toBytes(doc_id_value);
    try msgpack_utils.writeMsgPackBin(writer, &doc_id_bytes);

    try msgpack_utils.encode(value, writer);
    try writer.writeByte(0xc0); // no precondition
    return buf.toOwnedSlice();
}

/// Reads a named query slot from a filter map, falling back to nil.
fn querySlot(filter: msgpack_utils.Payload, key: []const u8) msgpack_utils.Payload {
    if (filter == .map) {
        if (filter.map.getByString(key)) |value| return value;
    }
    return .{ .nil = {} };
}

pub fn createStoreQueryMessageWithFilterKey(
    allocator: std.mem.Allocator,
    id: u64,
    _namespace_id: i64,
    table_index: usize,
    filter: msgpack_utils.Payload,
) ![]u8 {
    _ = _namespace_id;
    var buf = std.Io.Writer.Allocating.init(allocator);
    errdefer buf.deinit();
    const writer = &buf.writer;

    try writer.writeByte(0x98); // fixarray(8)
    try msgpack_utils.encode(msgpack_utils.Payload.uintToPayload(@backingInt(MessageType.store_query)), writer);
    try writer.writeByte(0xcf);
    try writer.writeInt(u64, id, .big);
    try writer.writeByte(0xcf);
    try writer.writeInt(u64, table_index, .big);
    try msgpack_utils.encode(querySlot(filter, "conditions"), writer);
    try msgpack_utils.encode(querySlot(filter, "orConditions"), writer);
    try msgpack_utils.encode(querySlot(filter, "orderBy"), writer);
    try msgpack_utils.encode(querySlot(filter, "limit"), writer);
    try msgpack_utils.encode(querySlot(filter, "after"), writer);
    return buf.toOwnedSlice();
}

pub fn createStoreQueryMessageWithEmptyFilter(
    allocator: std.mem.Allocator,
    id: u64,
    namespace_id: i64,
    table_index: usize,
) ![]u8 {
    var filter = msgpack_utils.Payload.mapPayload(allocator);
    defer filter.free(allocator);
    return createStoreQueryMessageWithFilterKey(allocator, id, namespace_id, table_index, filter);
}

pub fn createStoreSubscribeMessage(
    allocator: std.mem.Allocator,
    id: u64,
    _namespace_id: i64,
    table_index: usize,
    filter: msgpack_utils.Payload,
    _subscription_id: u64,
) ![]u8 {
    _ = _namespace_id;
    _ = _subscription_id;
    var buf = std.Io.Writer.Allocating.init(allocator);
    errdefer buf.deinit();
    const writer = &buf.writer;

    try writer.writeByte(0x98); // fixarray(8)
    try msgpack_utils.encode(msgpack_utils.Payload.uintToPayload(@backingInt(MessageType.store_subscribe)), writer);
    try writer.writeByte(0xcf);
    try writer.writeInt(u64, id, .big);
    try writer.writeByte(0xcf);
    try writer.writeInt(u64, table_index, .big);
    try msgpack_utils.encode(querySlot(filter, "conditions"), writer);
    try msgpack_utils.encode(querySlot(filter, "orConditions"), writer);
    try msgpack_utils.encode(querySlot(filter, "orderBy"), writer);
    try msgpack_utils.encode(querySlot(filter, "limit"), writer);
    try msgpack_utils.encode(querySlot(filter, "after"), writer);
    return buf.toOwnedSlice();
}

pub fn createCustomMessage(
    allocator: std.mem.Allocator,
    id: u64,
    msg_type: u8,
    namespace_id: i64,
    table_index: ?usize,
    path_suffix: []const []const u8,
) ![]u8 {
    _ = namespace_id;
    _ = table_index;
    _ = path_suffix;
    var buf = std.Io.Writer.Allocating.init(allocator);
    errdefer buf.deinit();
    const writer = &buf.writer;
    try writer.writeByte(0x92); // fixarray(2): [type, id]
    try msgpack_utils.encode(msgpack_utils.Payload.uintToPayload(msg_type), writer);
    try writer.writeByte(0xcf);
    try writer.writeInt(u64, id, .big);
    return buf.toOwnedSlice();
}

pub fn createInvalidStoreSetMessageMissingId(
    allocator: std.mem.Allocator,
    _namespace_id: i64,
) ![]u8 {
    _ = _namespace_id;
    var buf = std.Io.Writer.Allocating.init(allocator);
    errdefer buf.deinit();
    const writer = &buf.writer;
    try writer.writeByte(0x91); // fixarray(1): missing id
    try msgpack_utils.encode(msgpack_utils.Payload.uintToPayload(@backingInt(MessageType.store_set)), writer);
    return buf.toOwnedSlice();
}

/// Creates a MsgPack Payload representing a document as a sparse field array based on schema.
/// Translates string field names to numeric indices using table metadata.
/// Returns a sparse field array: [field_index, value, ...]
pub fn createDocumentMapPayload(allocator: std.mem.Allocator, tbl: *const schema_types.Table, fields: anytype) !msgpack_utils.Payload {
    var buf = std.Io.Writer.Allocating.init(allocator);
    defer buf.deinit();
    const writer = &buf.writer;

    const fields_info = @typeInfo(@TypeOf(fields)).@"struct".field_names;
    try msgpack_utils.encodeArrayHeader(writer, fields_info.len * 2);

    inline for (fields_info) |name| {
        const entry = @field(fields, name);
        const raw_field = entry[0];
        const val = entry[1];

        const f_idx = switch (@typeInfo(@TypeOf(raw_field))) {
            .int, .comptime_int => @as(usize, @intCast(raw_field)),
            else => tbl.fieldIndex(raw_field) orelse return error.UnknownField,
        };

        try msgpack_utils.encode(msgpack_utils.Payload.uintToPayload(f_idx), writer);
        try msgpack_test_helpers.encodeAnyToPayload(allocator, writer, val);
    }

    var reader: std.Io.Reader = .fixed(buf.written());
    return try msgpack_test_helpers.decodeTrusted(allocator, &reader);
}
