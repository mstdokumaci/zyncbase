const std = @import("std");

const log = @import("log.zig");

const testing = std.testing;

test "json log line escapes special characters" {
    const allocator = testing.allocator;

    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(allocator);

    try log.appendJsonLine(allocator, &line, .warn, .default, "a\"b\\c\nd\x01", .{});
    try testing.expectEqualStrings(
        "{\"level\":\"warn\",\"msg\":\"a\\\"b\\\\c\\nd\\u0001\"}\n",
        line.items,
    );
}

test "json log line includes scope" {
    const allocator = testing.allocator;

    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(allocator);

    try log.appendJsonLine(allocator, &line, .info, .http, "ok", .{});
    try testing.expectEqualStrings(
        "{\"level\":\"info\",\"scope\":\"http\",\"msg\":\"ok\"}\n",
        line.items,
    );
}

test "json log line has no fixed message limit" {
    var msg: [4096]u8 = undefined;
    @memset(&msg, 'a');

    const allocator = testing.allocator;
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(allocator);

    try log.appendJsonLine(allocator, &line, .info, .default, "{s}", .{msg[0..]});
    try testing.expect(std.mem.indexOf(u8, line.items, msg[0..]) != null);
    try testing.expect(std.mem.endsWith(u8, line.items, "\"}\n"));
}

test "plain text log line matches default layout and scope" {
    {
        var line: std.ArrayList(u8) = .empty;
        defer line.deinit(testing.allocator);
        try log.appendTextLine(testing.allocator, &line, .warn, .default, "careful");
        try testing.expectEqualStrings("warning: careful\n", line.items);
    }
    {
        var line: std.ArrayList(u8) = .empty;
        defer line.deinit(testing.allocator);
        try log.appendTextLine(testing.allocator, &line, .info, .http, "ok");
        try testing.expectEqualStrings("info(http): ok\n", line.items);
    }
}

test "plain text log line has no fixed message limit" {
    var msg: [4096]u8 = undefined;
    @memset(&msg, 'a');

    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(testing.allocator);

    try log.appendTextLine(testing.allocator, &line, .info, .default, msg[0..]);
    try testing.expect(std.mem.indexOf(u8, line.items, msg[0..]) != null);
    try testing.expect(std.mem.endsWith(u8, line.items, "\n"));
}
