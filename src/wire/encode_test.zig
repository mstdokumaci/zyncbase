const std = @import("std");

const msgpack_test_helpers = @import("../msgpack_test_helpers.zig");
const msgpack = @import("../msgpack_utils.zig");
const th = @import("../presence/test_helpers.zig");
const query_ast = @import("../query/ast.zig");
const query_parser = @import("../query/parser.zig");
const schema_parse = @import("../schema/parse.zig");
const schema_system = @import("../schema/system.zig");
const schema_helpers = @import("../schema/test_helpers.zig");
const typed_doc_id = @import("../typed/doc_id.zig");
const tth = @import("../typed/test_helpers.zig");
const typed = @import("../typed/types.zig");
const wire_encode = @import("encode.zig");
const wire_errors = @import("errors.zig");
const msgpack_skip = @import("msgpack_skip_test_helpers.zig");
const helpers = @import("test_helpers.zig");
const PresenceManager = @import("../presence/manager.zig").PresenceManager;
const DeltaOp = @import("message_type.zig").DeltaOp;
const MessageType = @import("message_type.zig").MessageType;
const PresenceEventTag = @import("message_type.zig").PresenceEventTag;

const Allocator = std.mem.Allocator;
const testing = std.testing;
const makeDeltaTestRecord = helpers.makeDeltaTestRecord;

fn expectType(bytes: []const u8, parsed: msgpack.Payload, expected: MessageType) !void {
    if (bytes.len == 0) return error.Truncated;
    // Positional messages carry the type at index 0.
    if (bytes[0] >= 0x90 and bytes[0] <= 0x9f) {
        if (parsed != .arr or parsed.arr.len < 1) return error.NotArray;
        try testing.expect(parsed.arr[0] == .uint);
        try testing.expectEqual(expected, std.enums.fromInt(MessageType, parsed.arr[0].uint) orelse return error.TestExpectedError);
        return;
    }
    // Walk the top-level map structurally so only the "type" key at the top
    // level is located; nested payloads or truncated matches elsewhere in the
    // buffer cannot be mistaken for it. The value must be a one-byte positive
    // fixint (0x00-0x7f), never a uint8/16/32/64 marker (0xcc-0xcf).
    if (bytes[0] < 0x80 or bytes[0] > 0x8f) return error.NotFixMap;
    const map_size = bytes[0] & 0x0f;
    var idx: usize = 1;
    for (0..map_size) |_| {
        if (idx >= bytes.len) return error.Truncated;
        const key_marker = bytes[idx];
        if (key_marker < 0xa0 or key_marker > 0xbf) return error.MalformedKey;
        const key_len: usize = key_marker & 0x1f;
        idx += 1;
        if (idx + key_len > bytes.len) return error.Truncated;
        const key = bytes[idx .. idx + key_len];
        idx += key_len;
        if (std.mem.eql(u8, key, "type")) {
            if (idx >= bytes.len) return error.Truncated;
            const type_byte = bytes[idx];
            try testing.expect(type_byte < 0x80);

            const type_val = (try parsed.mapGet("type")) orelse return error.MissingType;
            try testing.expect(type_val == .uint);
            try testing.expectEqual(expected, std.enums.fromInt(MessageType, type_val.uint) orelse return error.TestExpectedError);
            return;
        }
        try msgpack_skip.skipValue(bytes, &idx);
    }
    return error.MissingType;
}

test "encodeSuccess: produces valid MsgPack" {
    const allocator = std.heap.smp_allocator;
    const response = try wire_encode.encodeSuccess(allocator, 12345);
    defer allocator.free(response);

    var reader: std.Io.Reader = .fixed(response);
    const parsed = try msgpack.decode(allocator, &reader);
    defer parsed.free(allocator);

    try testing.expect(parsed == .map);
    try expectType(response, parsed, .ok);
    const id_val = (try parsed.mapGet("id")) orelse return error.MissingId;
    try testing.expectEqual(@as(u64, 12345), id_val.uint);
}

test "encodeSuccessIntoBuffer matches the allocated response" {
    const allocator = std.heap.smp_allocator;
    const expected = try wire_encode.encodeSuccess(allocator, 12345);
    defer allocator.free(expected);

    var buffer: [wire_encode.success_response_buffer_len]u8 = undefined;
    const actual = wire_encode.encodeSuccessIntoBuffer(12345, &buffer);
    try testing.expectEqualSlices(u8, expected, actual);
}

test "encodeError: produces valid MsgPack with and without retryAfter" {
    const allocator = std.heap.smp_allocator;
    var wire_err = wire_errors.getWireError(error.UnknownTable);
    wire_err.retry_after_ms = 500;
    const response = try wire_encode.encodeError(allocator, 999, wire_err);
    defer allocator.free(response);

    var reader: std.Io.Reader = .fixed(response);
    const parsed = try msgpack.decode(allocator, &reader);
    defer parsed.free(allocator);

    try testing.expect(parsed == .map);
    try expectType(response, parsed, .@"error");
    const id_val = (try parsed.mapGet("id")) orelse return error.MissingId;
    try testing.expectEqual(@as(u64, 999), id_val.uint);
    const code_val = (try parsed.mapGet("code")) orelse return error.MissingCode;
    try testing.expectEqualStrings("COLLECTION_NOT_FOUND", code_val.str.value());
    const msg_val = (try parsed.mapGet("message")) orelse return error.MissingMessage;
    try testing.expectEqualStrings("Collection missing in schema", msg_val.str.value());
    const retry_val = (try parsed.mapGet("retryAfter")) orelse return error.TestExpectedValue;
    try testing.expectEqual(@as(u64, 500), retry_val.uint);
}

test "encodeQuery: includes subscription pagination fields" {
    const allocator = std.heap.smp_allocator;

    var schema = try schema_helpers.createTestSchema(allocator, &[_]schema_helpers.TableDef{.{
        .name = "users",
        .fields = &.{"name"},
    }});
    defer schema.deinit();

    const table_metadata = schema.table("users") orelse return error.UnknownTable;
    const records = try allocator.alloc(typed.Record, 1);
    records[0] = try makeDeltaTestRecord(allocator, "user-123", "Ada");
    defer {
        records[0].deinit(allocator);
        allocator.free(records);
    }

    const descriptors = [_]query_ast.SortDescriptor{
        .{ .field_index = schema_system.id_field_index, .desc = false },
    };
    const cursor_values = [_]typed.Value{tth.valInt(10)};
    const next_cursor_str = try query_parser.encodeCursorToken(allocator, table_metadata.index, &descriptors, &cursor_values);
    defer allocator.free(next_cursor_str);

    const response = try wire_encode.encodeQuery(allocator, .{
        .msg_id = 44,
        .sub_id = 7,
        .records = records,
        .table = table_metadata,
        .next_cursor = next_cursor_str,
    });
    defer allocator.free(response);

    var reader: std.Io.Reader = .fixed(response);
    const parsed = try msgpack.decode(allocator, &reader);
    defer parsed.free(allocator);

    try expectType(response, parsed, .ok);
    const id_val = (try parsed.mapGet("id")) orelse return error.MissingId;
    try testing.expectEqual(@as(u64, 44), id_val.uint);
    const sub_id_val = (try parsed.mapGet("subId")) orelse return error.MissingSubId;
    try testing.expectEqual(@as(u64, 7), sub_id_val.uint);

    const rows_payload = (try parsed.mapGet("value")) orelse return error.MissingValue;
    try testing.expect(rows_payload == .arr);
    try testing.expectEqual(@as(usize, 1), rows_payload.arr.len);
    const row = rows_payload.arr[0];
    try testing.expect(row == .arr);
    try testing.expectEqual(table_metadata.fields.len, row.arr.len);
    const name_index = table_metadata.fieldIndex("name") orelse return error.MissingName;
    const name = row.arr[name_index];
    try testing.expectEqualStrings("Ada", name.str.value());

    const has_more = (try parsed.mapGet("hasMore")) orelse return error.MissingHasMore;
    try testing.expectEqual(true, has_more.bool);
    const next_cursor = (try parsed.mapGet("nextCursor")) orelse return error.MissingNextCursor;
    try testing.expect(next_cursor == .str);
    try testing.expect(next_cursor.str.value().len > 0);
}

test "encodeSetDeltaSuffix: set operation" {
    const allocator = std.heap.smp_allocator;

    var schema = try schema_helpers.createTestSchema(allocator, &[_]schema_helpers.TableDef{.{
        .name = "users",
        .fields = &.{"name"},
    }});
    defer schema.deinit();

    const table_metadata = schema.table("users") orelse return error.UnknownTable;
    const record = try makeDeltaTestRecord(allocator, "user-123", "Ada");
    defer record.deinit(allocator);

    const suffix = try wire_encode.encodeSetDeltaSuffix(allocator, table_metadata.index, record, table_metadata);
    defer allocator.free(suffix);

    const full_msg = try assembleBroadcast(allocator, &wire_encode.store_delta_header, 42, suffix);
    defer allocator.free(full_msg);
    var reader: std.Io.Reader = .fixed(full_msg);
    const p = try msgpack_test_helpers.decodeTrusted(allocator, &reader);
    defer p.free(allocator);

    try testing.expect(p == .arr);
    try testing.expectEqual(@as(usize, 5), p.arr.len);
    try testing.expectEqual(@as(u64, @backingInt(MessageType.store_delta)), p.arr[0].uint);
    try testing.expectEqual(@as(u64, 42), p.arr[1].uint);
    try testing.expectEqual(@as(u64, @backingInt(DeltaOp.set)), p.arr[2].uint);
    try testing.expectEqual(@as(u64, 0), p.arr[3].uint);
    try testing.expect(p.arr[4] == .arr);
    try testing.expectEqual(@as(usize, 6), p.arr[4].arr.len);
    try testing.expectEqualStrings("user-123", p.arr[4].arr[schema_system.id_field_index].str.value());
}

test "encodeDeleteDeltaSuffix: delete operation" {
    const allocator = std.heap.smp_allocator;

    const id_val = tth.valInt(999);
    const suffix = try wire_encode.encodeDeleteDeltaSuffix(allocator, 0, id_val);
    defer allocator.free(suffix);

    const full_msg = try assembleBroadcast(allocator, &wire_encode.store_delta_header, 42, suffix);
    defer allocator.free(full_msg);
    var reader: std.Io.Reader = .fixed(full_msg);
    const p = try msgpack_test_helpers.decodeTrusted(allocator, &reader);
    defer p.free(allocator);

    try testing.expect(p == .arr);
    try testing.expectEqual(@as(usize, 5), p.arr.len);
    try testing.expectEqual(@as(u64, @backingInt(DeltaOp.remove)), p.arr[2].uint);
    try testing.expectEqual(@as(u64, 0), p.arr[3].uint);
    try testing.expectEqual(@as(u64, 999), p.arr[4].uint);
}

test "encodeRecord: preserves nil positions and rejects wrong field count" {
    const allocator = std.heap.smp_allocator;

    var schema = try schema_helpers.createTestSchema(allocator, &[_]schema_helpers.TableDef{.{
        .name = "users",
        .fields = &.{"name"},
    }});
    defer schema.deinit();

    const table_metadata = schema.table("users") orelse return error.UnknownTable;
    var record = try makeDeltaTestRecord(allocator, "user-123", "Ada");
    defer record.deinit(allocator);
    record.values[3].deinit(allocator);
    record.values[3] = tth.valNil();

    var output: std.Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    try wire_encode.encodeRecord(&output.writer, record, table_metadata);

    var reader: std.Io.Reader = .fixed(output.written());
    const parsed = try msgpack_test_helpers.decodeTrusted(allocator, &reader);
    defer parsed.free(allocator);
    try testing.expect(parsed == .arr);
    try testing.expectEqual(table_metadata.fields.len, parsed.arr.len);
    try testing.expect(parsed.arr[3] == .nil);

    var no_values: [0]typed.Value = .{};
    try testing.expectError(error.InternalError, wire_encode.encodeRecord(&output.writer, .{ .values = &no_values }, table_metadata));
}

test "encodeWriteCommitted: compact tuple with type and request id" {
    const allocator = std.heap.smp_allocator;
    const msg = try wire_encode.encodeWriteCommitted(allocator, 0x0102030405060708);
    defer allocator.free(msg);
    try testing.expectEqual(@as(usize, 11), msg.len);

    var reader: std.Io.Reader = .fixed(msg);
    const p = try msgpack.decode(allocator, &reader);
    defer p.free(allocator);

    try expectType(msg, p, .write_committed);
    try testing.expectEqual(@as(usize, 2), p.arr.len);
    try testing.expectEqual(@as(u64, 0x0102030405060708), p.arr[1].uint);
}

test "encodeWriteError: tuple carries code, message, and nil batchIndex" {
    const allocator = std.heap.smp_allocator;
    const wire_err = wire_errors.getWireError(error.PermissionDenied);
    const msg = try wire_encode.encodeWriteError(allocator, 42, wire_err, null);
    defer allocator.free(msg);

    var reader: std.Io.Reader = .fixed(msg);
    const p = try msgpack.decode(allocator, &reader);
    defer p.free(allocator);

    try expectType(msg, p, .write_error);
    try testing.expectEqual(@as(usize, 5), p.arr.len);
    try testing.expectEqual(@as(u64, 42), p.arr[1].uint);
    try testing.expect(p.arr[2] == .str);
    try testing.expect(p.arr[3] == .str);
    try testing.expect(p.arr[4] == .nil);
}

test "encodeWriteError: batchIndex occupies the final slot" {
    const allocator = std.heap.smp_allocator;
    const wire_err = wire_errors.getWireError(error.PermissionDenied);
    const msg = try wire_encode.encodeWriteError(allocator, 42, wire_err, 2);
    defer allocator.free(msg);

    var reader: std.Io.Reader = .fixed(msg);
    const p = try msgpack.decode(allocator, &reader);
    defer p.free(allocator);

    try testing.expectEqual(@as(usize, 5), p.arr.len);
    try testing.expectEqual(@as(u64, 2), p.arr[4].uint);
}

test "store_delta_header: decodes to StoreDelta type" {
    const allocator = std.heap.smp_allocator;

    var buf = std.Io.Writer.Allocating.init(allocator);
    defer buf.deinit();
    const writer = &buf.writer;
    try writer.writeAll(&wire_encode.store_delta_header);
    try msgpack.encode(msgpack.Payload.uintToPayload(42), writer);
    try msgpack.encode(msgpack.Payload.uintToPayload(@backingInt(DeltaOp.remove)), writer);
    try msgpack.encode(msgpack.Payload.uintToPayload(0), writer);
    try msgpack.writeMsgPackStr(writer, "doc-1");

    var reader: std.Io.Reader = .fixed(buf.written());
    const p = try msgpack_test_helpers.decodeTrusted(allocator, &reader);
    defer p.free(allocator);

    try testing.expect(p == .arr);
    try testing.expectEqual(@as(usize, 5), p.arr.len);
    try testing.expectEqual(@as(u64, @backingInt(MessageType.store_delta)), p.arr[0].uint);
    try testing.expectEqual(@as(u64, 42), p.arr[1].uint);
}

test "encodeDeleteDeltaSuffix: with string id" {
    const allocator = std.heap.smp_allocator;

    const id_val = tth.valText("doc-abc-123");
    const suffix = try wire_encode.encodeDeleteDeltaSuffix(allocator, 1, id_val);
    defer allocator.free(suffix);

    const full_msg = try assembleBroadcast(allocator, &wire_encode.store_delta_header, 42, suffix);
    defer allocator.free(full_msg);
    var reader: std.Io.Reader = .fixed(full_msg);
    const p = try msgpack_test_helpers.decodeTrusted(allocator, &reader);
    defer p.free(allocator);

    try testing.expect(p == .arr);
    try testing.expectEqual(@as(u64, 1), p.arr[3].uint);
    try testing.expectEqualStrings("doc-abc-123", p.arr[4].str.value());
}

/// Test-only assembly of a full broadcast message from the production
/// comptime header, a per-recipient subId, and a production suffix.
fn assembleBroadcast(
    allocator: Allocator,
    comptime header: []const u8,
    sub_id: u64,
    suffix: []const u8,
) ![]u8 {
    var buf = std.Io.Writer.Allocating.init(allocator);
    defer buf.deinit();
    const writer = &buf.writer;
    try writer.writeAll(header);
    try msgpack.encode(msgpack.Payload.uintToPayload(sub_id), writer);
    try writer.writeAll(suffix);
    return buf.toOwnedSlice();
}

fn findUserEntry(entries: msgpack.Payload, user_id: typed_doc_id.DocId) ?msgpack.Payload {
    const id_bytes = typed_doc_id.toBytes(user_id);
    for (entries.arr) |entry| {
        if (entry != .arr or entry.arr.len < 1) continue;
        const id = entry.arr[0];
        if (id == .bin and std.mem.eql(u8, id.bin.value(), &id_bytes)) return entry;
    }
    return null;
}

test "encodePresenceBroadcast - compact tuples encode join/update/leave entries" {
    const allocator = std.heap.smp_allocator;

    const user_fields = try th.makeTestUserFields(allocator);
    defer th.freeTestFields(allocator, user_fields);
    const shared_fields = try th.makeTestSharedFields(allocator);
    defer th.freeTestFields(allocator, shared_fields);

    var manager: PresenceManager = undefined;
    manager.init(testing.io, allocator, user_fields, shared_fields);
    defer manager.deinit();

    // Watcher keeps the namespace alive after user 3 leaves.
    _ = try manager.onSubscribeUser(1, 999, 0);

    var seed_user2 = try th.makePresencePatch(allocator, &.{
        .{ .idx = 0, .value = .{ .float = 1.0 } },
    });
    defer seed_user2.free(allocator);
    var leave_user3 = try th.makePresencePatch(allocator, &.{
        .{ .idx = 0, .value = .{ .float = 1.0 } },
    });
    defer leave_user3.free(allocator);
    try manager.setUser(1, 3, 31, leave_user3);
    manager.clearUserPending(1);

    try manager.setUser(1, 2, 21, seed_user2);
    manager.clearUserPending(1);

    var update_user2 = try th.makePresencePatch(allocator, &.{
        .{ .idx = 1, .value = .{ .float = 7.0 } },
    });
    defer update_user2.free(allocator);
    try manager.setUser(1, 2, 21, update_user2);

    var join_user1 = try th.makePresencePatch(allocator, &.{
        .{ .idx = 0, .value = .{ .float = 100.5 } },
    });
    defer join_user1.free(allocator);
    try manager.setUser(1, 1, 11, join_user1);

    try manager.removeConnection(1, 3, 31);

    const ns = manager.namespaces.getPtr(1) orelse return error.TestExpectedValue;
    const bytes = try wire_encode.encodePresenceBroadcast(allocator, ns);
    defer allocator.free(bytes);

    var reader: std.Io.Reader = .fixed(bytes);
    const decoded = try msgpack.decode(allocator, &reader);
    defer decoded.free(allocator);

    try testing.expect(decoded == .arr);
    try testing.expectEqual(@as(usize, 2), decoded.arr.len);
    try testing.expectEqual(@as(u64, @backingInt(MessageType.presence_broadcast)), decoded.arr[0].uint);
    const entries = decoded.arr[1];
    try testing.expect(entries == .arr);
    try testing.expectEqual(@as(usize, 3), entries.arr.len);

    const join = findUserEntry(entries, 1) orelse return error.TestExpectedValue;
    try testing.expectEqual(@as(usize, 4), join.arr.len);
    try testing.expectEqual(@as(u64, @backingInt(PresenceEventTag.join)), join.arr[1].uint);
    try testing.expectEqual(@as(usize, 2), join.arr[2].arr.len);
    try testing.expectEqual(@as(u64, 0), join.arr[2].arr[0].uint);
    try testing.expectEqual(@as(f64, 100.5), join.arr[2].arr[1].float);
    try testing.expect((try msgpack.payloadToInt(join.arr[3])) > 0);

    const update = findUserEntry(entries, 2) orelse return error.TestExpectedValue;
    try testing.expectEqual(@as(usize, 3), update.arr.len);
    try testing.expectEqual(@as(u64, @backingInt(PresenceEventTag.update)), update.arr[1].uint);
    try testing.expectEqual(@as(usize, 2), update.arr[2].arr.len);
    try testing.expectEqual(@as(u64, 1), update.arr[2].arr[0].uint);
    try testing.expectEqual(@as(f64, 7.0), update.arr[2].arr[1].float);

    const leave = findUserEntry(entries, 3) orelse return error.TestExpectedValue;
    try testing.expectEqual(@as(usize, 2), leave.arr.len);
    try testing.expectEqual(@as(u64, @backingInt(PresenceEventTag.leave)), leave.arr[1].uint);
}

test "encodeSharedStateBroadcast - single coalesced patch in patches array" {
    const allocator = std.heap.smp_allocator;

    const user_fields = try th.makeTestUserFields(allocator);
    defer th.freeTestFields(allocator, user_fields);
    const shared_fields = try th.makeTestSharedFields(allocator);
    defer th.freeTestFields(allocator, shared_fields);

    var manager: PresenceManager = undefined;
    manager.init(testing.io, allocator, user_fields, shared_fields);
    defer manager.deinit();

    var first_patch = try th.makePresencePatch(allocator, &.{
        .{ .idx = 0, .value = .{ .uint = 7 } },
        .{ .idx = 1, .value = .{ .bool = true } },
    });
    defer first_patch.free(allocator);
    try manager.setShared(1, first_patch, 1);

    var second_patch = try th.makePresencePatch(allocator, &.{
        .{ .idx = 0, .value = .{ .uint = 9 } },
    });
    defer second_patch.free(allocator);
    try manager.setShared(1, second_patch, 2);

    const ns = manager.namespaces.getPtr(1) orelse return error.TestExpectedValue;
    const shared = ns.shared orelse return error.TestExpectedValue;
    const bytes = try wire_encode.encodeSharedStateBroadcast(allocator, &shared);
    defer allocator.free(bytes);

    var reader: std.Io.Reader = .fixed(bytes);
    const decoded = try msgpack.decode(allocator, &reader);
    defer decoded.free(allocator);

    try testing.expect(decoded == .arr);
    try testing.expectEqual(@as(usize, 2), decoded.arr.len);
    try testing.expectEqual(@as(u64, @backingInt(MessageType.shared_state_broadcast)), decoded.arr[0].uint);
    const patches = decoded.arr[1];
    try testing.expect(patches == .arr);
    try testing.expectEqual(@as(usize, 1), patches.arr.len);
    try testing.expectEqual(@as(usize, 4), patches.arr[0].arr.len);
    try testing.expectEqual(@as(u64, 0), patches.arr[0].arr[0].uint);
    try testing.expectEqual(@as(u64, 9), patches.arr[0].arr[1].uint);
    try testing.expectEqual(@as(u64, 1), patches.arr[0].arr[2].uint);
    try testing.expectEqual(true, patches.arr[0].arr[3].bool);
}

test "encodeSchemaSync: carries the schema version, and fieldFlags match bit encoding rules" {
    const allocator = std.heap.smp_allocator;

    const schema_json =
        \\{
        \\  "version": "1.0.0",
        \\  "store": {
        \\    "users": { "namespaced": false, "fields": { "email": { "type": "string" } } },
        \\    "tasks": { "fields": { "title": { "type": "string" }, "status": { "type": "string", "enum": ["todo", "doing", "done"] } } }
        \\  }
        \\}
    ;

    var schema = try schema_parse.initFromJson(allocator, schema_json);
    defer schema.deinit();

    const encoded = try wire_encode.encodeSchemaSync(allocator, &schema);
    defer allocator.free(encoded);

    var reader: std.Io.Reader = .fixed(encoded);
    const parsed = try msgpack.decode(allocator, &reader);
    defer parsed.free(allocator);

    try testing.expectEqual(@as(usize, 12), parsed.map.count());
    const version_val = (try parsed.mapGet("version")) orelse return error.MissingVersion;
    try testing.expectEqualStrings("1.0.0", version_val.str.value());

    const field_flags_val = (try parsed.mapGet("fieldFlags")) orelse {
        return error.MissingFieldFlags;
    };

    try testing.expect(field_flags_val == .arr);
    try testing.expectEqual(@as(usize, 2), field_flags_val.arr.len);

    // Users fieldFlags: [id, namespace_id, owner_id, email, created_at, updated_at]
    const users_flags = field_flags_val.arr[0];
    try testing.expectEqual(@as(usize, 6), users_flags.arr.len);
    // id=7 (0b111 = system|doc_id|required)
    try testing.expectEqual(@as(u64, 7), users_flags.arr[0].uint);
    // namespace_id=5 (0b101 = system|required)
    try testing.expectEqual(@as(u64, 5), users_flags.arr[1].uint);
    // owner_id=7 (0b111 = system|doc_id|required)
    try testing.expectEqual(@as(u64, 7), users_flags.arr[2].uint);
    // email=0 (user field, not required)
    try testing.expectEqual(@as(u64, 0), users_flags.arr[3].uint);
    // created_at=5 (0b101 = system|required)
    try testing.expectEqual(@as(u64, 5), users_flags.arr[4].uint);
    // updated_at=5 (0b101 = system|required)
    try testing.expectEqual(@as(u64, 5), users_flags.arr[5].uint);

    // Tasks fieldFlags: [id, namespace_id, owner_id, title, status, created_at, updated_at]
    const tasks_flags = field_flags_val.arr[1];
    try testing.expectEqual(@as(usize, 7), tasks_flags.arr.len);
    // id=7
    try testing.expectEqual(@as(u64, 7), tasks_flags.arr[0].uint);
    // namespace_id=5
    try testing.expectEqual(@as(u64, 5), tasks_flags.arr[1].uint);
    // owner_id=7
    try testing.expectEqual(@as(u64, 7), tasks_flags.arr[2].uint);
    // title=0 (user field, not required)
    try testing.expectEqual(@as(u64, 0), tasks_flags.arr[3].uint);
    // status=0 (user field, not required)
    try testing.expectEqual(@as(u64, 0), tasks_flags.arr[4].uint);
    // created_at=5
    try testing.expectEqual(@as(u64, 5), tasks_flags.arr[5].uint);
    // updated_at=5
    try testing.expectEqual(@as(u64, 5), tasks_flags.arr[6].uint);

    const field_enums_val = (try parsed.mapGet("fieldEnums")) orelse {
        return error.MissingFieldEnums;
    };
    try testing.expect(field_enums_val == .arr);
    try testing.expectEqual(@as(usize, 2), field_enums_val.arr.len);
    const users_enums = field_enums_val.arr[0];
    try testing.expectEqual(@as(usize, 6), users_enums.arr.len);
    for (users_enums.arr) |entry| try testing.expect(entry == .nil);
    // Tasks fieldEnums: only status (index 4) has text values.
    const tasks_enums = field_enums_val.arr[1];
    try testing.expectEqual(@as(usize, 7), tasks_enums.arr.len);
    try testing.expect(tasks_enums.arr[4] == .arr);
    const status_enums = tasks_enums.arr[4].arr;
    try testing.expectEqual(@as(usize, 3), status_enums.len);
    try testing.expectEqualStrings("todo", status_enums[0].str.value());
    try testing.expectEqualStrings("doing", status_enums[1].str.value());
    try testing.expectEqualStrings("done", status_enums[2].str.value());
}

test "encodeSchemaSync: action dictionaries encode names, fields, and flags" {
    const allocator = std.heap.smp_allocator;

    const schema_json =
        \\{
        \\  "version": "1.0.0",
        \\  "store": {},
        \\  "actions": {
        \\    "player_move": {
        \\      "params": { "direction": { "type": "string" }, "seq": { "type": "integer" } },
        \\      "returns": null,
        \\      "scope": "presence"
        \\    },
        \\    "checkout": {
        \\      "params": { "cart_id": { "type": "string" } },
        \\      "returns": { "order_id": { "type": "string" }, "remaining": { "type": "integer" } }
        \\    }
        \\  }
        \\}
    ;

    var schema = try schema_parse.initFromJson(allocator, schema_json);
    defer schema.deinit();

    const encoded = try wire_encode.encodeSchemaSync(allocator, &schema);
    defer allocator.free(encoded);

    var reader: std.Io.Reader = .fixed(encoded);
    const parsed = try msgpack.decode(allocator, &reader);
    defer parsed.free(allocator);

    const actions_val = (try parsed.mapGet("actions")) orelse return error.MissingActions;
    try testing.expectEqual(@as(usize, 2), actions_val.arr.len);
    try testing.expectEqualStrings("player_move", actions_val.arr[0].str.value());
    try testing.expectEqualStrings("checkout", actions_val.arr[1].str.value());

    const params_val = (try parsed.mapGet("actionParams")) orelse return error.MissingActionParams;
    try testing.expectEqual(@as(usize, 2), params_val.arr[0].arr.len);
    try testing.expectEqualStrings("direction", params_val.arr[0].arr[0].str.value());
    try testing.expectEqualStrings("seq", params_val.arr[0].arr[1].str.value());
    try testing.expectEqual(@as(usize, 1), params_val.arr[1].arr.len);
    try testing.expectEqualStrings("cart_id", params_val.arr[1].arr[0].str.value());

    const returns_val = (try parsed.mapGet("actionReturns")) orelse return error.MissingActionReturns;
    try testing.expectEqual(@as(usize, 0), returns_val.arr[0].arr.len);
    try testing.expectEqual(@as(usize, 2), returns_val.arr[1].arr.len);
    try testing.expectEqualStrings("order_id", returns_val.arr[1].arr[0].str.value());

    const flags_val = (try parsed.mapGet("actionFlags")) orelse return error.MissingActionFlags;
    // player_move: presence scope, async → 0b10
    try testing.expectEqual(@as(u64, 2), flags_val.arr[0].uint);
    // checkout: store scope, sync → 0b01
    try testing.expectEqual(@as(u64, 1), flags_val.arr[1].uint);
}

test "encodeActionForward: fixed tuple with bin16 userId, params, and empty claims map" {
    const allocator = std.heap.smp_allocator;
    const user_id = try typed_doc_id.generateUuidV7(std.testing.io);

    const params = msgpack.Payload{ .arr = &.{} };
    const bytes = try wire_encode.encodeActionForward(allocator, 7, user_id, 2, &params, &.{"role"}, null, "room:abc");
    defer allocator.free(bytes);

    var reader: std.Io.Reader = .fixed(bytes);
    const parsed = try msgpack.decode(allocator, &reader);
    defer parsed.free(allocator);

    try testing.expectEqual(@as(usize, 7), parsed.arr.len);
    try testing.expectEqual(@as(u64, 0x31), parsed.arr[0].uint);
    try testing.expectEqual(@as(u64, 7), parsed.arr[1].uint);
    try testing.expectEqualSlices(u8, &typed_doc_id.toBytes(user_id), parsed.arr[2].bin.value());
    try testing.expectEqual(@as(u64, 2), parsed.arr[3].uint);
    try testing.expectEqual(@as(usize, 0), parsed.arr[4].arr.len);
    try testing.expectEqual(@as(usize, 0), parsed.arr[5].map.count());
    try testing.expectEqualStrings("room:abc", parsed.arr[6].str.value());
}

test "encodeActionForward: projects declared session claims, omits absent ones" {
    const allocator = std.heap.smp_allocator;
    const user_id = try typed_doc_id.generateUuidV7(std.testing.io);

    var claims: std.StringHashMapUnmanaged(typed.Value) = .{};
    defer claims.deinit(allocator);
    try claims.put(allocator, "role", .{ .scalar = .{ .text = "admin" } });
    try claims.put(allocator, "tenant_id", .{ .scalar = .{ .integer = 42 } });

    const params = msgpack.Payload{ .arr = &.{} };
    const claim_names = [_][]const u8{ "role", "tenant_id", "correlation" };
    const bytes = try wire_encode.encodeActionForward(allocator, 9, user_id, 3, &params, &claim_names, &claims, "public");
    defer allocator.free(bytes);

    var reader: std.Io.Reader = .fixed(bytes);
    const parsed = try msgpack.decode(allocator, &reader);
    defer parsed.free(allocator);

    try testing.expectEqual(@as(usize, 7), parsed.arr.len);
    const forwarded_claims = parsed.arr[5];
    // "correlation" is declared but absent from the session → omitted.
    try testing.expectEqual(@as(usize, 2), forwarded_claims.map.count());
    try testing.expectEqualStrings("admin", (try forwarded_claims.mapGet("role")).?.str.value());
    try testing.expectEqual(@as(u64, 42), (try forwarded_claims.mapGet("tenant_id")).?.uint);
    try testing.expectEqual(@as(?msgpack.Payload, null), try forwarded_claims.mapGet("correlation"));
}

test "encodeActionOkWithValue: ok response carries returns value" {
    const allocator = std.heap.smp_allocator;

    var pairs = msgpack.Payload{ .arr = try allocator.alloc(msgpack.Payload, 2) };
    defer pairs.free(allocator);
    pairs.arr[0] = msgpack.Payload.uintToPayload(0);
    pairs.arr[1] = msgpack.Payload.uintToPayload(99);

    const bytes = try wire_encode.encodeActionOkWithValue(allocator, 12, &pairs);
    defer allocator.free(bytes);

    var reader: std.Io.Reader = .fixed(bytes);
    const parsed = try msgpack.decode(allocator, &reader);
    defer parsed.free(allocator);

    try testing.expectEqual(@as(u64, 0x00), (try parsed.mapGet("type")).?.uint);
    try testing.expectEqual(@as(u64, 12), (try parsed.mapGet("id")).?.uint);
    const value = (try parsed.mapGet("value")) orelse return error.MissingValue;
    try testing.expectEqual(@as(usize, 2), value.arr.len);
    try testing.expectEqual(@as(u64, 99), value.arr[1].uint);
}

test "encodeError: dynamic worker strings encode as valid msgpack strings" {
    const allocator = std.heap.smp_allocator;

    const bytes = try wire_encode.encodeError(allocator, 5, .{ .code = "EMPTY_CART", .message = "cart is empty" });
    defer allocator.free(bytes);

    var reader: std.Io.Reader = .fixed(bytes);
    const parsed = try msgpack.decode(allocator, &reader);
    defer parsed.free(allocator);

    try testing.expectEqual(@as(u64, 0x01), (try parsed.mapGet("type")).?.uint);
    try testing.expectEqual(@as(u64, 5), (try parsed.mapGet("id")).?.uint);
    try testing.expectEqualStrings("EMPTY_CART", (try parsed.mapGet("code")).?.str.value());
    try testing.expectEqualStrings("cart is empty", (try parsed.mapGet("message")).?.str.value());
}
