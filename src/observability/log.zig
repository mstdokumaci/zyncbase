const std = @import("std");

const json_write = @import("../json/write.zig");

const Allocator = std.mem.Allocator;

/// Runtime logging configuration.
/// Defaults to .info and JSON output until the server applies the loaded config.
var config: struct {
    level: std.log.Level = .info,
    json: bool = true,
} = .{};

/// Initialize runtime logging settings from loaded config.
pub fn init(level: std.log.Level, json: bool) void {
    config.level = level;
    config.json = json;
}

/// Server-only startup helper: make stderr non-blocking when it is a pipe or
/// socketpair (Bun.spawn uses a Unix socketpair for piped stdio).
/// Leaves TTY/regular-file flags untouched (they can be shared with a parent
/// shell). Never called by CLI commands or unit tests, so CLI stderr and TSan
/// stderr stay blocking.
pub fn enableNonBlockingStderr(io: std.Io) void {
    const file = std.Io.File.stderr();
    const st = file.stat(io) catch return;
    if (st.kind != .named_pipe and st.kind != .unix_domain_socket) return;

    const fd = std.posix.STDERR_FILENO;
    const cur = std.c.fcntl(fd, std.c.F.GETFL, @as(usize, 0));
    if (cur < 0) return;
    var fl_flags: usize = @intCast(cur);
    fl_flags |= @as(usize, 1 << @bitOffsetOf(std.c.O, "NONBLOCK"));
    _ = std.c.fcntl(fd, std.c.F.SETFL, fl_flags);
}

/// Custom log function matching std.Options.logFn signature.
pub fn logFn(
    comptime level: std.log.Level,
    comptime scope: @TypeOf(.enum_literal),
    comptime format: []const u8,
    args: anytype,
) void {
    // Runtime level filtering
    if (@backingInt(level) > @backingInt(config.level)) return;

    if (config.json) {
        writeJsonLog(level, scope, format, args) catch |err| {
            // Only line construction failed (e.g. OOM). Pipe drops happen inside
            // writeStderr and never trigger a fallback line. The fallback stays
            // valid JSON so JSON output is never mixed with plain text.
            writeJsonFailure(level, err);
        };
    } else {
        writeTextLog(level, scope, format, args);
    }
}

fn writeJsonLog(
    comptime level: std.log.Level,
    comptime scope: @TypeOf(.enum_literal),
    comptime format: []const u8,
    args: anytype,
) !void {
    const allocator = std.heap.smp_allocator;

    // Build the line before writing so a failure leaves no partial JSON behind.
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(allocator);
    try line.ensureTotalCapacity(allocator, 256);
    try appendJsonLine(allocator, &line, level, scope, format, args);

    writeStderr(line.items);
}

/// Format one JSON log line (with trailing newline) into `line`.
pub fn appendJsonLine(
    allocator: Allocator,
    line: *std.ArrayList(u8),
    comptime level: std.log.Level,
    comptime scope: @TypeOf(.enum_literal),
    comptime format: []const u8,
    args: anytype,
) !void {
    var msg_buf: [2048]u8 = undefined;
    if (std.fmt.bufPrint(&msg_buf, format, args)) |msg| {
        try appendJsonObject(allocator, line, level, scope, msg);
    } else |err| switch (err) {
        // Long messages allocate instead of truncating or switching to text.
        error.NoSpaceLeft => {
            const msg = try std.fmt.allocPrint(allocator, format, args);
            defer allocator.free(msg);
            try appendJsonObject(allocator, line, level, scope, msg);
        },
    }
}

fn appendJsonObject(
    allocator: Allocator,
    line: *std.ArrayList(u8),
    comptime level: std.log.Level,
    comptime scope: @TypeOf(.enum_literal),
    msg: []const u8,
) !void {
    var json: json_write.Writer = .{ .buf = line, .allocator = allocator };
    try json.beginObject();
    try json.field("level", levelName(level));
    if (scope != .default) {
        try json.field("scope", std.fmt.comptimePrint("{t}", .{scope}));
    }
    try json.field("msg", msg);
    try json.endObject();
    try line.append(allocator, '\n');
}

/// Emit a valid JSON record when building the requested message failed.
fn writeJsonFailure(comptime level: std.log.Level, err: anyerror) void {
    var line_buf: [128]u8 = undefined;
    var line: std.Io.Writer = .fixed(&line_buf);
    // Error names are ASCII identifiers, so they need no escaping.
    line.print("{{\"level\":\"{s}\",\"msg\":\"log formatting failed: {s}\"}}\n", .{
        levelName(level),
        @errorName(err),
    }) catch return;
    writeStderr(line.buffered());
}

/// One best-effort write syscall per record. On server pipe/socketpair stderr
/// (O_NONBLOCK) a full buffer returns EAGAIN immediately and the record is dropped;
/// never locks stderr and never waits on a slow reader. CLI/tests keep blocking flags.
fn writeStderr(data: []const u8) void {
    // shortcut: records > PIPE_BUF, or any record on a Bun-spawned socketpair, can
    // partially write before EAGAIN on a nearly-full buffer; revisit with pre-write
    // truncation only if collectors ever choke on torn lines under stderr backpressure.
    _ = std.c.write(std.posix.STDERR_FILENO, data.ptr, data.len);
}

/// Formats one plain-text line matching std.log.defaultLog's non-TTY layout.
pub fn appendTextLine(
    allocator: Allocator,
    line: *std.ArrayList(u8),
    comptime level: std.log.Level,
    comptime scope: @TypeOf(.enum_literal),
    msg: []const u8,
) !void {
    try line.appendSlice(allocator, level.asText());
    if (scope != .default) {
        try line.appendSlice(allocator, "(");
        try line.appendSlice(allocator, std.fmt.comptimePrint("{t}", .{scope}));
        try line.appendSlice(allocator, ")");
    }
    try line.appendSlice(allocator, ": ");
    try line.appendSlice(allocator, msg);
    try line.appendSlice(allocator, "\n");
}

fn writeTextLog(
    comptime level: std.log.Level,
    comptime scope: @TypeOf(.enum_literal),
    comptime format: []const u8,
    args: anytype,
) void {
    const allocator = std.heap.smp_allocator;
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(allocator);

    var msg_buf: [2048]u8 = undefined;
    if (std.fmt.bufPrint(&msg_buf, format, args)) |msg| {
        appendTextLine(allocator, &line, level, scope, msg) catch return;
    } else |err| switch (err) {
        error.NoSpaceLeft => {
            const msg = std.fmt.allocPrint(allocator, format, args) catch return;
            defer allocator.free(msg);
            appendTextLine(allocator, &line, level, scope, msg) catch return;
        },
    }
    writeStderr(line.items);
}

/// Use the same level names as the `logging.level` config values.
fn levelName(comptime level: std.log.Level) []const u8 {
    return switch (level) {
        .err => "error",
        .warn => "warn",
        .info => "info",
        .debug => "debug",
    };
}
