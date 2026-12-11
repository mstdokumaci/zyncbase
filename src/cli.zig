const std = @import("std");

const backup = @import("backup.zig");
const http_client = @import("http_client.zig");
const migration_cli = @import("migration/cli.zig");
const observability_log = @import("observability/log.zig");
const ConfigLoader = @import("config/loader.zig").ConfigLoader;
const Config = @import("config/state.zig").Config;

const Allocator = std.mem.Allocator;

const healthcheck_timeout_ms: u64 = 2000;

const Parsed = struct {
    config_path: ?[]const u8 = null,
    data_dir: ?[]const u8 = null,
    no_safety_copy: bool = false,
    path: []const u8,
};

pub const HealthcheckArgs = struct {
    config_path: ?[]const u8 = null,
    url: ?[]const u8 = null,
};

pub fn isCommand(arg: []const u8) bool {
    return std.mem.eql(u8, arg, "backup") or
        std.mem.eql(u8, arg, "restore") or
        std.mem.eql(u8, arg, "verify") or
        std.mem.eql(u8, arg, "healthcheck") or
        std.mem.eql(u8, arg, "migrate") or
        std.mem.eql(u8, arg, "reset") or
        std.mem.eql(u8, arg, "help") or
        std.mem.eql(u8, arg, "--help");
}

pub fn run(
    io: std.Io,
    environ: std.process.Environ,
    allocator: Allocator,
    args: []const []const u8,
) !void {
    // The CLI is a human interface, not server observability: structured JSON
    // logging is for the server, whose format is applied after config load.
    observability_log.init(.info, false);

    if (args.len == 0) return error.MissingCommand;

    const command = args[0];
    if (std.mem.eql(u8, command, "help") or std.mem.eql(u8, command, "--help")) {
        printUsage(io, false);
        return;
    }

    const rest = args[1..];
    if (std.mem.eql(u8, command, "backup")) {
        const parsed = try parseArgs(rest, false);
        return runBackup(io, environ, allocator, parsed);
    }
    if (std.mem.eql(u8, command, "restore")) {
        const parsed = try parseArgs(rest, true);
        return runRestore(io, environ, allocator, parsed);
    }
    if (std.mem.eql(u8, command, "verify")) {
        const parsed = try parseArgs(rest, false);
        if (parsed.config_path != null or parsed.data_dir != null) return error.UnknownOption;
        try backup.verify(io, allocator, parsed.path, true);
        std.log.info("verify: {s}: ok", .{parsed.path});
        return;
    }
    if (std.mem.eql(u8, command, "healthcheck")) {
        const hc_args = parseHealthcheckArgs(rest) catch |err| {
            printUsage(io, true);
            return err;
        };
        return runHealthcheck(io, environ, allocator, hc_args);
    }
    if (std.mem.eql(u8, command, "migrate")) {
        const cmd = migration_cli.parseMigrate(rest) catch |err| {
            printUsage(io, true);
            return err;
        };
        return runMigrationCommand(io, environ, allocator, cmd);
    }
    if (std.mem.eql(u8, command, "reset")) {
        const cmd = migration_cli.parseReset(rest) catch |err| {
            printUsage(io, true);
            return err;
        };
        return runMigrationCommand(io, environ, allocator, cmd);
    }

    return error.UnknownCommand;
}

fn runMigrationCommand(
    io: std.Io,
    environ: std.process.Environ,
    allocator: Allocator,
    cmd: migration_cli.Command,
) !void {
    var env_map = try environ.createMap(allocator);
    defer env_map.deinit();
    const config_path = cmd.config_path orelse "zyncbase-config.json";
    if (cmd.config_path != null) {
        std.Io.Dir.cwd().access(io, config_path, .{}) catch |err| {
            std.log.err("Cannot read config file {s}: {s}", .{ config_path, @errorName(err) });
            return err;
        };
    }
    var config = try ConfigLoader.load(io, &env_map, allocator, config_path);
    defer config.deinit();

    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(io, &buffer);
    const result = migration_cli.execute(.{
        .io = io,
        .allocator = allocator,
        .config = &config,
        .out = &stdout.interface,
    }, cmd);
    try stdout.interface.flush();
    return result;
}

fn runBackup(
    io: std.Io,
    environ: std.process.Environ,
    allocator: Allocator,
    parsed: Parsed,
) !void {
    var config: ?Config = null;
    defer if (config) |*value| value.deinit();

    const data_dir = try resolveDataDir(io, environ, allocator, &config, parsed.config_path, parsed.data_dir);
    const db_path = try backup.dbPath(allocator, data_dir);
    defer allocator.free(db_path);

    const info = try backup.create(io, allocator, db_path, parsed.path);
    std.log.info(
        "backup: {s} (from {s}, {d} bytes, {d} ms)",
        .{ parsed.path, db_path, info.bytes, info.duration_ms },
    );
}

fn runRestore(
    io: std.Io,
    environ: std.process.Environ,
    allocator: Allocator,
    parsed: Parsed,
) !void {
    var config: ?Config = null;
    defer if (config) |*value| value.deinit();

    const data_dir = try resolveDataDir(io, environ, allocator, &config, parsed.config_path, parsed.data_dir);
    const db_path = try backup.dbPath(allocator, data_dir);
    defer allocator.free(db_path);

    var info = try backup.restore(io, allocator, data_dir, parsed.path, !parsed.no_safety_copy);
    defer info.deinit(allocator);

    std.log.info("restore: {s} -> {s}", .{ parsed.path, db_path });
    if (info.safety_copy) |path| {
        std.log.info("previous database kept at {s}", .{path});
    }
}

fn resolveDataDir(
    io: std.Io,
    environ: std.process.Environ,
    allocator: Allocator,
    config_out: *?Config,
    config_path: ?[]const u8,
    data_dir: ?[]const u8,
) ![]const u8 {
    if (data_dir) |dir| return dir;

    var env_map = try environ.createMap(allocator);
    defer env_map.deinit();

    config_out.* = try ConfigLoader.load(
        io,
        &env_map,
        allocator,
        config_path orelse "zyncbase-config.json",
    );
    return config_out.*.?.data_dir;
}

fn parseArgs(args: []const []const u8, allow_restore_flags: bool) !Parsed {
    var config_path: ?[]const u8 = null;
    var data_dir: ?[]const u8 = null;
    var no_safety_copy = false;
    var path: ?[]const u8 = null;
    var index: usize = 0;

    while (index < args.len) : (index += 1) {
        const arg = args[index];
        if (std.mem.eql(u8, arg, "--config")) {
            index += 1;
            if (index >= args.len) return error.MissingConfigPath;
            config_path = args[index];
        } else if (std.mem.eql(u8, arg, "--data-dir")) {
            index += 1;
            if (index >= args.len) return error.MissingDataDir;
            data_dir = args[index];
        } else if (allow_restore_flags and std.mem.eql(u8, arg, "--no-safety-copy")) {
            no_safety_copy = true;
        } else if (std.mem.startsWith(u8, arg, "-")) {
            return error.UnknownOption;
        } else if (path == null) {
            path = arg;
        } else {
            return error.UnexpectedArgument;
        }
    }

    return .{
        .config_path = config_path,
        .data_dir = data_dir,
        .no_safety_copy = no_safety_copy,
        .path = path orelse return error.MissingPath,
    };
}

pub fn parseHealthcheckArgs(args: []const []const u8) !HealthcheckArgs {
    var config_path: ?[]const u8 = null;
    var url: ?[]const u8 = null;
    var index: usize = 0;

    while (index < args.len) : (index += 1) {
        const arg = args[index];
        if (std.mem.eql(u8, arg, "--config")) {
            index += 1;
            if (index >= args.len) return error.MissingConfigPath;
            config_path = args[index];
        } else if (std.mem.eql(u8, arg, "--url")) {
            index += 1;
            if (index >= args.len) return error.MissingUrl;
            url = args[index];
        } else if (std.mem.startsWith(u8, arg, "-")) {
            return error.UnknownOption;
        } else {
            return error.UnexpectedArgument;
        }
    }

    return .{
        .config_path = config_path,
        .url = url,
    };
}

pub fn formatHealthcheckUrl(
    allocator: Allocator,
    host: []const u8,
    port: u16,
    tls: bool,
) ![]u8 {
    const scheme = if (tls) "https" else "http";
    if (std.mem.eql(u8, host, "0.0.0.0")) {
        return std.fmt.allocPrint(allocator, "{s}://127.0.0.1:{d}/health", .{ scheme, port });
    }
    if (std.mem.eql(u8, host, "::") or std.mem.eql(u8, host, "[::]")) {
        return std.fmt.allocPrint(allocator, "{s}://[::1]:{d}/health", .{ scheme, port });
    }
    if (std.mem.indexOfScalar(u8, host, ':') != null and !std.mem.startsWith(u8, host, "[")) {
        return std.fmt.allocPrint(allocator, "{s}://[{s}]:{d}/health", .{ scheme, host, port });
    }
    return std.fmt.allocPrint(allocator, "{s}://{s}:{d}/health", .{ scheme, host, port });
}

fn isIpv4Loopback(host: []const u8) bool {
    var octets: [4]u8 = undefined;
    var count: usize = 0;
    var iter = std.mem.splitScalar(u8, host, '.');
    while (iter.next()) |part| {
        if (count >= 4 or part.len == 0 or part.len > 3) return false;
        var val: u16 = 0;
        for (part) |ch| {
            if (ch < '0' or ch > '9') return false;
            val = val * 10 + (ch - '0');
        }
        if (val > 255) return false;
        octets[count] = @intCast(val);
        count += 1;
    }
    return count == 4 and octets[0] == 127;
}

/// Returns true for local wildcard or loopback bind addresses (`0.0.0.0`, `::`,
/// `127.0.0.0/8`, `::1`, `localhost`).
pub fn isLoopbackHost(host: []const u8) bool {
    if (std.mem.eql(u8, host, "0.0.0.0") or
        std.mem.eql(u8, host, "::") or
        std.mem.eql(u8, host, "[::]") or
        std.mem.eql(u8, host, "::1") or
        std.mem.eql(u8, host, "[::1]") or
        std.ascii.eqlIgnoreCase(host, "localhost"))
    {
        return true;
    }
    return isIpv4Loopback(host);
}

fn runHealthcheck(
    io: std.Io,
    environ: std.process.Environ,
    allocator: Allocator,
    hc_args: HealthcheckArgs,
) !void {
    var verify_ssl = true;
    const target_url = if (hc_args.url) |explicit_url|
        try allocator.dupe(u8, explicit_url)
    else blk: {
        var env_map = try environ.createMap(allocator);
        defer env_map.deinit();
        const config_path = hc_args.config_path orelse "zyncbase-config.json";
        if (hc_args.config_path != null) {
            std.Io.Dir.cwd().access(io, config_path, .{}) catch |err| {
                std.log.err("Cannot read config file {s}: {s}", .{ config_path, @errorName(err) });
                return err;
            };
        }
        var config = try ConfigLoader.load(io, &env_map, allocator, config_path);
        defer config.deinit();
        // Local loopback probes connect to 127.0.0.1 / [::1], which typically does
        // not match an external certificate SAN; non-loopback hosts still verify TLS.
        verify_ssl = !isLoopbackHost(config.server.host);
        break :blk try formatHealthcheckUrl(
            allocator,
            config.server.host,
            config.server.port,
            config.server.tls_cert_file != null,
        );
    };
    defer allocator.free(target_url);

    const status = try http_client.probeStatus(io, allocator, target_url, .{
        .timeout_ms = healthcheck_timeout_ms,
        .verify_ssl = verify_ssl,
    });
    if (status != .ok) {
        return error.Unhealthy;
    }
}

fn printUsage(io: std.Io, to_stderr: bool) void {
    const file: std.Io.File = if (to_stderr) .stderr() else .stdout();
    // Best-effort help output: a closed pipe is not a CLI failure.
    std.Io.File.writeStreamingAll(file, io,
        \\Usage:
        \\  zyncbase [--config <path>]                 Start the server
        \\  zyncbase backup <out.db> [--config <path>] [--data-dir <dir>]
        \\  zyncbase restore <in.db> [--config <path>] [--data-dir <dir>] [--no-safety-copy]
        \\  zyncbase verify <in.db>
        \\  zyncbase healthcheck [--config <path>] [--url <url>]
        \\  zyncbase migrate status [--config <path>] [--data-dir <dir>] [--db <file>]
        \\  zyncbase migrate new <name> [--from <file.db|schema.json>] [--amend] [--config <path>] [--data-dir <dir>]
        \\  zyncbase migrate check [--config <path>]
        \\  zyncbase migrate apply [--dry-run] [--config <path>] [--data-dir <dir>] [--db <file>]
        \\  zyncbase reset --yes [--config <path>] [--data-dir <dir>] [--no-safety-copy]
        \\
    ) catch return;
}
