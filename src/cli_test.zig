const std = @import("std");

const cli = @import("cli.zig");
const migration_cli = @import("cli/migration.zig");
const schema_helpers = @import("schema/test_helpers.zig");
const ConfigLoader = @import("config/loader.zig").ConfigLoader;

test "isCommand recognizes healthcheck and existing commands" {
    try std.testing.expect(cli.isCommand("healthcheck"));
    try std.testing.expect(cli.isCommand("backup"));
    try std.testing.expect(cli.isCommand("restore"));
    try std.testing.expect(cli.isCommand("verify"));
    try std.testing.expect(cli.isCommand("migrate"));
    try std.testing.expect(cli.isCommand("reset"));
    try std.testing.expect(cli.isCommand("namespace"));
    try std.testing.expect(!cli.isCommand("--config"));
    try std.testing.expect(!cli.isCommand("unknown"));
}

test "parseHealthcheckArgs parses options and rejects invalid arguments" {
    const parsed_cfg = try cli.parseHealthcheckArgs(&.{ "--config", "/etc/zyncbase/zyncbase-config.json" });
    try std.testing.expectEqualStrings("/etc/zyncbase/zyncbase-config.json", parsed_cfg.config_path.?);
    try std.testing.expect(parsed_cfg.url == null);

    const parsed_url = try cli.parseHealthcheckArgs(&.{ "--url", "http://127.0.0.1:3000/health" });
    try std.testing.expect(parsed_url.config_path == null);
    try std.testing.expectEqualStrings("http://127.0.0.1:3000/health", parsed_url.url.?);

    try std.testing.expectError(error.MissingConfigPath, cli.parseHealthcheckArgs(&.{"--config"}));
    try std.testing.expectError(error.MissingUrl, cli.parseHealthcheckArgs(&.{"--url"}));
    try std.testing.expectError(error.UnknownOption, cli.parseHealthcheckArgs(&.{"--bogus"}));
    try std.testing.expectError(error.UnexpectedArgument, cli.parseHealthcheckArgs(&.{"extra"}));
}

test "formatHealthcheckUrl normalizes wildcard and IPv6 hosts" {
    const alloc = std.testing.allocator;

    const v4_wild = try cli.formatHealthcheckUrl(alloc, "0.0.0.0", 3000, false);
    defer alloc.free(v4_wild);
    try std.testing.expectEqualStrings("http://127.0.0.1:3000/health", v4_wild);

    const v6_wild = try cli.formatHealthcheckUrl(alloc, "::", 8443, true);
    defer alloc.free(v6_wild);
    try std.testing.expectEqualStrings("https://[::1]:8443/health", v6_wild);

    const v6_wild_expanded = try cli.formatHealthcheckUrl(alloc, "0:0:0:0:0:0:0:0", 8443, true);
    defer alloc.free(v6_wild_expanded);
    try std.testing.expectEqualStrings("https://[::1]:8443/health", v6_wild_expanded);

    const v6_literal = try cli.formatHealthcheckUrl(alloc, "::1", 3000, false);
    defer alloc.free(v6_literal);
    try std.testing.expectEqualStrings("http://[::1]:3000/health", v6_literal);

    const v6_expanded = try cli.formatHealthcheckUrl(alloc, "0:0:0:0:0:0:0:1", 3000, false);
    defer alloc.free(v6_expanded);
    try std.testing.expectEqualStrings("http://[0:0:0:0:0:0:0:1]:3000/health", v6_expanded);

    const named = try cli.formatHealthcheckUrl(alloc, "localhost", 4000, true);
    defer alloc.free(named);
    try std.testing.expectEqualStrings("https://localhost:4000/health", named);
}

test "isLoopbackHost distinguishes loopback and wildcard binds from external hosts" {
    try std.testing.expect(cli.isLoopbackHost("0.0.0.0"));
    try std.testing.expect(cli.isLoopbackHost("::"));
    try std.testing.expect(cli.isLoopbackHost("[::]"));
    try std.testing.expect(cli.isLoopbackHost("0:0:0:0:0:0:0:0"));
    try std.testing.expect(cli.isLoopbackHost("[0:0:0:0:0:0:0:0]"));
    try std.testing.expect(cli.isLoopbackHost("127.0.0.1"));
    try std.testing.expect(cli.isLoopbackHost("127.0.1.1"));
    try std.testing.expect(cli.isLoopbackHost("::1"));
    try std.testing.expect(cli.isLoopbackHost("[::1]"));
    try std.testing.expect(cli.isLoopbackHost("0:0:0:0:0:0:0:1"));
    try std.testing.expect(cli.isLoopbackHost("[0:0:0:0:0:0:0:1]"));
    try std.testing.expect(cli.isLoopbackHost("0000:0000:0000:0000:0000:0000:0000:0001"));
    try std.testing.expect(cli.isLoopbackHost("::0001"));
    try std.testing.expect(cli.isLoopbackHost("::ffff:127.0.0.1"));
    try std.testing.expect(cli.isLoopbackHost("[::ffff:127.0.0.1]"));
    try std.testing.expect(cli.isLoopbackHost("0:0:0:0:0:ffff:7f00:1"));
    try std.testing.expect(cli.isLoopbackHost("localhost"));
    try std.testing.expect(cli.isLoopbackHost("LOCALHOST"));

    try std.testing.expect(!cli.isLoopbackHost("zyncbase.example.com"));
    try std.testing.expect(!cli.isLoopbackHost("10.0.0.1"));
    try std.testing.expect(!cli.isLoopbackHost("127.0.0.256"));
    try std.testing.expect(!cli.isLoopbackHost("127.0.0.1.example.com"));
    try std.testing.expect(!cli.isLoopbackHost("localhost.evil.com"));
    try std.testing.expect(!cli.isLoopbackHost("2001:db8::1"));
    try std.testing.expect(!cli.isLoopbackHost("[2001:db8::1]"));
    try std.testing.expect(!cli.isLoopbackHost("::2"));
    try std.testing.expect(!cli.isLoopbackHost("fe80::1"));
    try std.testing.expect(!cli.isLoopbackHost("::ffff:10.0.0.1"));
    try std.testing.expect(!cli.isLoopbackHost("[127.0.0.1]"));
    try std.testing.expect(!cli.isLoopbackHost(""));
}

test "migrate check succeeds with unresolved secret placeholders and does not create dataDir" {
    const allocator = std.heap.smp_allocator;

    var context = try schema_helpers.TestContext.init(allocator, "cli-migrate-check-placeholders");
    defer context.deinit();

    const schema_path = try std.fs.path.join(allocator, &.{ context.test_dir, "schema.json" });
    defer allocator.free(schema_path);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{
        .sub_path = schema_path,
        .data = "{\"version\":\"0.1.0\",\"store\":{}}",
    });

    const data_dir = try std.fs.path.join(allocator, &.{ context.test_dir, "never-created-data" });
    defer allocator.free(data_dir);

    const config_content = try std.fmt.allocPrint(allocator,
        \\{{
        \\  "dataDir": "{s}",
        \\  "schema": "{s}",
        \\  "authorization": "./missing-auth.json",
        \\  "security": {{
        \\    "allowedOrigins": ["${{ZYNCBASE_TEST_UNSET_ORIGIN_9F3A}}"],
        \\    "statsToken": "${{ZYNCBASE_TEST_UNSET_STATS_9F3A}}"
        \\  }},
        \\  "authentication": {{
        \\    "jwt": {{ "secret": "${{ZYNCBASE_TEST_UNSET_JWT_9F3A}}" }},
        \\    "service": {{ "secret": "${{ZYNCBASE_TEST_UNSET_SERVICE_9F3A}}" }},
        \\    "google": {{
        \\      "clientId": "${{ZYNCBASE_TEST_UNSET_GOOGLE_ID_9F3A}}",
        \\      "secret": "${{ZYNCBASE_TEST_UNSET_GOOGLE_SECRET_9F3A}}",
        \\      "jwksUrl": "${{ZYNCBASE_TEST_UNSET_GOOGLE_JWKS_9F3A}}"
        \\    }}
        \\  }}
        \\}}
    , .{ data_dir, schema_path });
    defer allocator.free(config_content);

    const config_path = try std.fs.path.join(allocator, &.{ context.test_dir, "zyncbase-config.json" });
    defer allocator.free(config_path);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{
        .sub_path = config_path,
        .data = config_content,
    });

    var empty_env = std.process.Environ.Map.init(allocator);
    defer empty_env.deinit();
    var config = try ConfigLoader.loadCli(std.testing.io, &empty_env, allocator, config_path);
    defer config.deinit();

    const cmd = try migration_cli.parseMigrate(&.{ "check", "--config", config_path });
    var out_buf: [4096]u8 = undefined;
    var out: std.Io.Writer = .fixed(&out_buf);
    try migration_cli.execute(.{
        .io = std.testing.io,
        .allocator = allocator,
        .config = &config,
        .out = &out,
    }, cmd);
    try std.testing.expect(out.buffered().len > 0);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(std.testing.io, data_dir, .{}));
}
