const std = @import("std");

const Diagnostics = @import("../diagnostics.zig").Diagnostics;
const read = @import("read.zig");

test "getString returns string and rejects non-string" {
    var p = try read.parseValue(std.heap.smp_allocator,
        \\{"name":"alice","age":30,"flag":true,"nothing":null}
    , null);
    defer p.deinit();
    const obj = p.value.object;
    try std.testing.expectEqualStrings("alice", (try read.getString(null, obj, "name")).?);
    try std.testing.expectError(error.TypeMismatch, read.getString(null, obj, "age"));
    try std.testing.expect((try read.getString(null, obj, "missing")) == null);
    try std.testing.expect((try read.getString(null, obj, "nothing")) == null);
}

test "getInt returns integer and rejects non-integer" {
    var p = try read.parseValue(std.heap.smp_allocator,
        \\{"age":30,"name":"x","big":9999999999,"nothing":null}
    , null);
    defer p.deinit();
    const obj = p.value.object;
    try std.testing.expectEqual(@as(i64, 30), (try read.getInt(null, obj, "age")).?);
    try std.testing.expectEqual(@as(i64, 9999999999), (try read.getInt(null, obj, "big")).?);
    try std.testing.expectError(error.TypeMismatch, read.getInt(null, obj, "name"));
    try std.testing.expect((try read.getInt(null, obj, "missing")) == null);
    try std.testing.expect((try read.getInt(null, obj, "nothing")) == null);
}

test "getBool returns bool and rejects non-bool" {
    var p = try read.parseValue(std.heap.smp_allocator,
        \\{"flag":true,"name":"x","nothing":null}
    , null);
    defer p.deinit();
    const obj = p.value.object;
    try std.testing.expectEqual(true, (try read.getBool(null, obj, "flag")).?);
    try std.testing.expectError(error.TypeMismatch, read.getBool(null, obj, "name"));
    try std.testing.expect((try read.getBool(null, obj, "missing")) == null);
    try std.testing.expect((try read.getBool(null, obj, "nothing")) == null);
}

test "getObject returns object map" {
    var p = try read.parseValue(std.heap.smp_allocator,
        \\{"nested":{"a":1},"name":"x","nothing":null}
    , null);
    defer p.deinit();
    const obj = p.value.object;
    const nested = try read.getObject(null, obj, "nested");
    try std.testing.expect(nested != null);
    try std.testing.expectEqual(@as(i64, 1), (try read.getInt(null, nested.?, "a")).?);
    try std.testing.expectError(error.TypeMismatch, read.getObject(null, obj, "name"));
    try std.testing.expect((try read.getObject(null, obj, "missing")) == null);
    try std.testing.expect((try read.getObject(null, obj, "nothing")) == null);
}

test "getArray returns array" {
    var p = try read.parseValue(std.heap.smp_allocator,
        \\{"items":[1,2,3],"name":"x","nothing":null}
    , null);
    defer p.deinit();
    const obj = p.value.object;
    const arr = try read.getArray(null, obj, "items");
    try std.testing.expect(arr != null);
    try std.testing.expectEqual(@as(usize, 3), arr.?.items.len);
    try std.testing.expectError(error.TypeMismatch, read.getArray(null, obj, "name"));
    try std.testing.expect((try read.getArray(null, obj, "missing")) == null);
    try std.testing.expect((try read.getArray(null, obj, "nothing")) == null);
}

test "setString sets optional field only when string present" {
    var p = try read.parseValue(std.heap.smp_allocator,
        \\{"secret":"abc","new_secret":"xyz","noop":42}
    , null);
    defer p.deinit();
    const obj = p.value.object;
    var field: ?[]const u8 = null;
    try read.setString(null, std.heap.smp_allocator, &field, obj, "secret");
    defer if (field) |f| std.heap.smp_allocator.free(f);
    try std.testing.expect(field != null);
    try std.testing.expectEqualStrings("abc", field.?);

    try read.setString(null, std.heap.smp_allocator, &field, obj, "new_secret");
    try std.testing.expectEqualStrings("xyz", field.?);

    var untouched: ?[]const u8 = null;
    try std.testing.expectError(error.TypeMismatch, read.setString(null, std.heap.smp_allocator, &untouched, obj, "noop"));
    try std.testing.expect(untouched == null);
}

test "replaceString frees old and dups new" {
    var p = try read.parseValue(std.heap.smp_allocator,
        \\{"host":"1.2.3.4","noop":42}
    , null);
    defer p.deinit();
    const obj = p.value.object;
    var field: []const u8 = try std.heap.smp_allocator.dupe(u8, "0.0.0.0");
    try read.replaceString(null, std.heap.smp_allocator, &field, obj, "host");
    defer std.heap.smp_allocator.free(field);
    try std.testing.expectEqualStrings("1.2.3.4", field);

    var untouched: []const u8 = try std.heap.smp_allocator.dupe(u8, "orig");
    defer std.heap.smp_allocator.free(untouched);
    try read.replaceString(null, std.heap.smp_allocator, &untouched, obj, "missing");
    try std.testing.expectEqualStrings("orig", untouched);

    var type_mismatch: []const u8 = try std.heap.smp_allocator.dupe(u8, "keep");
    defer std.heap.smp_allocator.free(type_mismatch);
    try std.testing.expectError(error.TypeMismatch, read.replaceString(null, std.heap.smp_allocator, &type_mismatch, obj, "noop"));
    try std.testing.expectEqualStrings("keep", type_mismatch);
}

test "setBool assigns when present, no-op when missing or null" {
    var p = try read.parseValue(std.heap.smp_allocator,
        \\{"on":true,"off":false,"noop":"yes","nothing":null}
    , null);
    defer p.deinit();
    const obj = p.value.object;

    var field: bool = false;
    try read.setBool(null, &field, obj, "on");
    try std.testing.expectEqual(true, field);

    try read.setBool(null, &field, obj, "off");
    try std.testing.expectEqual(false, field);

    var untouched: bool = true;
    try read.setBool(null, &untouched, obj, "missing");
    try std.testing.expectEqual(true, untouched);

    try read.setBool(null, &untouched, obj, "nothing");
    try std.testing.expectEqual(true, untouched);

    var type_mismatch: bool = false;
    try std.testing.expectError(error.TypeMismatch, read.setBool(null, &type_mismatch, obj, "noop"));
    try std.testing.expectEqual(false, type_mismatch);
}

test "setInt assigns with intCast, no-op when missing or null" {
    var p = try read.parseValue(std.heap.smp_allocator,
        \\{"port":8080,"big":9999999999,"noop":"x","nothing":null}
    , null);
    defer p.deinit();
    const obj = p.value.object;

    var u16_field: u16 = 0;
    try read.setInt(null, u16, &u16_field, obj, "port");
    try std.testing.expectEqual(@as(u16, 8080), u16_field);

    var u32_field: u32 = 0;
    try read.setInt(null, u32, &u32_field, obj, "port");
    try std.testing.expectEqual(@as(u32, 8080), u32_field);

    var usize_field: usize = 0;
    try read.setInt(null, usize, &usize_field, obj, "port");
    try std.testing.expectEqual(@as(usize, 8080), usize_field);

    var untouched: u32 = 42;
    try read.setInt(null, u32, &untouched, obj, "missing");
    try std.testing.expectEqual(@as(u32, 42), untouched);

    try read.setInt(null, u32, &untouched, obj, "nothing");
    try std.testing.expectEqual(@as(u32, 42), untouched);

    var type_mismatch: u32 = 0;
    try std.testing.expectError(error.TypeMismatch, read.setInt(null, u32, &type_mismatch, obj, "noop"));
    try std.testing.expectEqual(@as(u32, 0), type_mismatch);
}

test "null value treated same as absent in setString and replaceString" {
    var p = try read.parseValue(std.heap.smp_allocator,
        \\{"key":"value","empty":null}
    , null);
    defer p.deinit();
    const obj = p.value.object;

    var opt_field: ?[]const u8 = null;
    try read.setString(null, std.heap.smp_allocator, &opt_field, obj, "key");
    defer if (opt_field) |f| std.heap.smp_allocator.free(f);
    try std.testing.expectEqualStrings("value", opt_field.?);

    var opt_field2: ?[]const u8 = null;
    try read.setString(null, std.heap.smp_allocator, &opt_field2, obj, "empty");
    try std.testing.expect(opt_field2 == null);

    var field: []const u8 = try std.heap.smp_allocator.dupe(u8, "original");
    defer std.heap.smp_allocator.free(field);
    try read.replaceString(null, std.heap.smp_allocator, &field, obj, "empty");
    try std.testing.expectEqualStrings("original", field);
}

test "diagnostics name the position of a JSON syntax error" {
    const cases = [_]struct { text: []const u8, expected: []const u8 }{
        .{ .text = "{\n  \"a\": 1,\n  \"b\" 2\n}", .expected = ":3:7: invalid JSON" },
        .{ .text = "{\"a\": [1, 2", .expected = ":1:12: unexpected end of JSON" },
        // Detected once the duplicate entry is complete.
        .{ .text = "{\"a\": 1, \"a\": 2}", .expected = ":1:16: duplicate key" },
    };
    for (cases) |case| {
        var diag = Diagnostics.init(std.testing.allocator);
        defer diag.deinit();
        if (read.parseValue(std.testing.allocator, case.text, &diag)) |parsed| {
            var owned = parsed;
            owned.deinit();
            return error.TestUnexpectedResult;
        } else |_| {}
        try std.testing.expectEqual(@as(usize, 1), diag.items().len);
        try std.testing.expectEqualStrings(case.expected, diag.items()[0]);
    }
}

test "diagnostics name the key of a type mismatch, overflow, or unknown key" {
    var p = try read.parseValue(std.heap.smp_allocator,
        \\{"port":"3000","big":99999999999,"typo":1}
    , null);
    defer p.deinit();
    const obj = p.value.object;

    var diag = Diagnostics.init(std.testing.allocator);
    defer diag.deinit();
    try std.testing.expectError(error.TypeMismatch, read.getInt(&diag, obj, "port"));
    var small: u32 = 0;
    try std.testing.expectError(error.Overflow, read.setInt(&diag, u32, &small, obj, "big"));
    try std.testing.expectError(error.UnknownTestKey, read.rejectUnknownKeys(&diag, error.UnknownTestKey, &.{ "port", "big" }, obj));

    try std.testing.expectEqual(@as(usize, 3), diag.items().len);
    try std.testing.expectEqualStrings("\"port\" must be an integer", diag.items()[0]);
    try std.testing.expectEqualStrings("\"big\" is out of range", diag.items()[1]);
    try std.testing.expectEqualStrings("unknown key \"typo\"", diag.items()[2]);
}
