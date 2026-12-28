const std = @import("std");

const schema_helpers = @import("../schema/test_helpers.zig");
const Diagnostics = @import("../diagnostics.zig").Diagnostics;
const ConfigLoader = @import("loader.zig").ConfigLoader;
const Config = @import("state.zig").Config;
const Synchronous = @import("state.zig").Synchronous;

/// Writes an empty schema file and the given config content under `test_dir`,
/// returning an allocated path to the config file. The caller owns the returned
/// path and schema content.
fn writeConfigWithSchema(
    allocator: std.mem.Allocator,
    test_dir: []const u8,
    config_file_name: []const u8,
    schema_file_path: []const u8,
    config_content: []const u8,
) ![]const u8 {
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = schema_file_path, .data = "{}" });
    const temp_file_path = try std.fs.path.join(allocator, &.{ test_dir, config_file_name });
    errdefer allocator.free(temp_file_path);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = temp_file_path, .data = config_content });
    return temp_file_path;
}

/// Loads without logging: the test runner fails any test that logs an error.
fn loadConfig(allocator: std.mem.Allocator, path: []const u8) !Config {
    var diag = Diagnostics.init(allocator);
    defer diag.deinit();
    return loadConfigDiag(allocator, path, &diag);
}

fn loadConfigDiag(allocator: std.mem.Allocator, path: []const u8, diag: *Diagnostics) !Config {
    var environ = try std.testing.environ.createMap(allocator);
    defer environ.deinit();
    return ConfigLoader.loadWithDiagnostics(std.testing.io, &environ, allocator, path, diag);
}

test "ConfigLoader loads defaults when file not found" {
    const allocator = std.heap.smp_allocator;

    var config = try loadConfig(allocator, "nonexistent-config.json");
    defer config.deinit();

    // Verify default values
    try std.testing.expectEqual(@as(u16, 3000), config.server.port);
    try std.testing.expectEqualStrings("0.0.0.0", config.server.host);
    try std.testing.expectEqual(@as(u16, 15), config.server.idle_timeout_seconds);
    try std.testing.expectEqualStrings("./data", config.data_dir);
    try std.testing.expectEqual(@as(usize, 500), config.performance.batch_size);
    try std.testing.expectEqual(@as(u32, 8), config.performance.presence_batch_timeout);
    try std.testing.expectEqual(@as(usize, 512), config.performance.presence_batch_max_updates);
    try std.testing.expectEqual(Synchronous.full, config.storage.synchronous);
}

test "ConfigLoader parses valid JSON config" {
    const allocator = std.heap.smp_allocator;

    // Create a temporary config file

    var context = try schema_helpers.TestContext.init(allocator, "config-parse");
    defer context.deinit();

    const temp_file = try std.fs.path.join(allocator, &.{ context.test_dir, "test-config.json" });
    defer allocator.free(temp_file);
    const schema_file = try std.fs.path.join(allocator, &.{ context.test_dir, "test-config-schema.json" });
    defer allocator.free(schema_file);

    const final_config_content = try std.mem.concat(allocator, u8, &.{ "{ \"server\": { \"port\": 8080, \"host\": \"127.0.0.1\" }, \"dataDir\": \"", context.test_dir, "\", \"logging\": { \"level\": \"debug\", \"format\": \"text\" }, \"performance\": { \"messageBufferSize\": 2000, \"batchWrites\": false, \"batchSize\": 50, \"batchTimeout\": 20, \"presenceBatchTimeoutMs\": 16, \"presenceBatchMaxUpdates\": 64 }, \"schema\": \"", context.test_dir, "/test-config-schema.json\" }" });
    defer allocator.free(final_config_content);

    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = temp_file, .data = final_config_content });
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = schema_file, .data = "{}" });

    var config = try loadConfig(allocator, temp_file);
    defer config.deinit();

    // Verify parsed values
    try std.testing.expectEqual(@as(u16, 8080), config.server.port);
    try std.testing.expectEqualStrings("127.0.0.1", config.server.host);
    try std.testing.expectEqualStrings(context.test_dir, config.data_dir);
    try std.testing.expectEqual(Config.LoggingConfig.LogLevel.debug, config.logging.level);
    try std.testing.expectEqual(Config.LoggingConfig.LogFormat.text, config.logging.format);
    try std.testing.expectEqual(@as(usize, 2000), config.performance.message_buffer_size);
    try std.testing.expectEqual(false, config.performance.batch_writes);
    try std.testing.expectEqual(@as(usize, 50), config.performance.batch_size);
    try std.testing.expectEqual(@as(u32, 20), config.performance.batch_timeout);
    try std.testing.expectEqual(@as(u32, 16), config.performance.presence_batch_timeout);
    try std.testing.expectEqual(@as(usize, 64), config.performance.presence_batch_max_updates);
}

test "ConfigLoader parses storage.synchronous" {
    const allocator = std.heap.smp_allocator;

    var context = try schema_helpers.TestContext.init(allocator, "config-storage");
    defer context.deinit();

    const schema_file = try std.fs.path.join(allocator, &.{ context.test_dir, "config-storage-schema.json" });
    defer allocator.free(schema_file);
    const config_content = try std.fmt.allocPrint(
        allocator,
        "{{ \"dataDir\": \"{s}\", \"schema\": \"{s}\", \"storage\": {{ \"synchronous\": \"normal\" }} }}",
        .{ context.test_dir, schema_file },
    );
    defer allocator.free(config_content);

    const temp_file = try writeConfigWithSchema(
        allocator,
        context.test_dir,
        "config-storage.json",
        schema_file,
        config_content,
    );
    defer allocator.free(temp_file);

    var config = try loadConfig(allocator, temp_file);
    defer config.deinit();

    try std.testing.expectEqual(Synchronous.normal, config.storage.synchronous);
}

test "ConfigLoader rejects invalid storage.synchronous" {
    const allocator = std.heap.smp_allocator;

    var context = try schema_helpers.TestContext.init(allocator, "config-storage-invalid");
    defer context.deinit();

    const schema_file = try std.fs.path.join(allocator, &.{ context.test_dir, "config-storage-invalid-schema.json" });
    defer allocator.free(schema_file);
    const config_content = try std.fmt.allocPrint(
        allocator,
        "{{ \"dataDir\": \"{s}\", \"schema\": \"{s}\", \"storage\": {{ \"synchronous\": \"sometimes\" }} }}",
        .{ context.test_dir, schema_file },
    );
    defer allocator.free(config_content);

    const temp_file = try writeConfigWithSchema(
        allocator,
        context.test_dir,
        "config-storage-invalid.json",
        schema_file,
        config_content,
    );
    defer allocator.free(temp_file);

    try std.testing.expectError(
        error.InvalidSynchronousMode,
        loadConfig(allocator, temp_file),
    );
}

test "ConfigLoader validates port range" {
    const allocator = std.heap.smp_allocator;

    var context = try schema_helpers.TestContext.init(allocator, "config-port");
    defer context.deinit();

    const temp_file = try std.fs.path.join(allocator, &.{ context.test_dir, "test-config-invalid-port.json" });
    defer allocator.free(temp_file);
    const schema_file = try std.fs.path.join(allocator, &.{ context.test_dir, "invalid-port-schema.json" });
    defer allocator.free(schema_file);

    const final_config_content = try std.mem.concat(allocator, u8, &.{ "{\"server\": {\"port\": 70000}, \"schema\": \"", context.test_dir, "/invalid-port-schema.json\"}" });
    defer allocator.free(final_config_content);

    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = temp_file, .data = final_config_content });
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = schema_file, .data = "{}" });

    const result = loadConfig(allocator, temp_file);
    try std.testing.expectError(error.InvalidPort, result);
}

test "ConfigLoader requires a complete TLS certificate and key pair" {
    const allocator = std.testing.allocator;
    var context = try schema_helpers.TestContext.init(allocator, "config-tls");
    defer context.deinit();
    const path = try std.fs.path.join(allocator, &.{ context.test_dir, "config.json" });
    defer allocator.free(path);

    for ([_][]const u8{
        "{}",
        "{\"certFile\":\"cert.pem\"}",
        "{\"keyFile\":\"key.pem\"}",
        "{\"certFile\":\"\",\"keyFile\":\"key.pem\"}",
        "{\"certFile\":\"cert.pem\",\"keyFile\":\"\"}",
        "{\"certFile\":\"cert.pem\\u0000extra\",\"keyFile\":\"key.pem\"}",
    }) |tls| {
        const content = try std.fmt.allocPrint(allocator, "{{\"server\":{{\"tls\":{s}}}}}", .{tls});
        defer allocator.free(content);
        try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = content });
        try std.testing.expectError(error.InvalidTlsConfig, loadConfig(allocator, path));
    }

    {
        const content = "{\"server\":{\"tls\":null}}";
        try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = content });
        try std.testing.expectError(error.TypeMismatch, loadConfig(allocator, path));
    }

    const content = try std.json.Stringify.valueAlloc(allocator, .{
        .dataDir = context.test_dir,
        .server = .{ .tls = .{ .certFile = "cert.pem", .keyFile = "key.pem" } },
    }, .{});
    defer allocator.free(content);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = content });
    var config = try loadConfig(allocator, path);
    defer config.deinit();
    const cert = try std.fs.path.join(allocator, &.{ context.test_dir, "cert.pem" });
    defer allocator.free(cert);
    const key = try std.fs.path.join(allocator, &.{ context.test_dir, "key.pem" });
    defer allocator.free(key);
    try std.testing.expectEqualStrings(cert, config.server.tls_cert_file.?);
    try std.testing.expectEqualStrings(key, config.server.tls_key_file.?);
}

test "ConfigLoader validates numeric ranges" {
    const allocator = std.heap.smp_allocator;

    var context = try schema_helpers.TestContext.init(allocator, "config-buffer");
    defer context.deinit();

    const temp_file = try std.fs.path.join(allocator, &.{ context.test_dir, "test-config-invalid-buffer.json" });
    defer allocator.free(temp_file);
    const schema_file = try std.fs.path.join(allocator, &.{ context.test_dir, "invalid-buffer-schema.json" });
    defer allocator.free(schema_file);

    const final_config_content = try std.mem.concat(allocator, u8, &.{ "{\"performance\": {\"messageBufferSize\": 0}, \"schema\": \"", context.test_dir, "/invalid-buffer-schema.json\"}" });
    defer allocator.free(final_config_content);

    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = temp_file, .data = final_config_content });
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = schema_file, .data = "{}" });

    const result = loadConfig(allocator, temp_file);
    try std.testing.expectError(error.InvalidBufferSize, result);
}

test "ConfigLoader validates batch size" {
    const allocator = std.heap.smp_allocator;

    var context = try schema_helpers.TestContext.init(allocator, "config-batch-size");
    defer context.deinit();

    const temp_file = try std.fs.path.join(allocator, &.{ context.test_dir, "test-config-invalid-batch-size.json" });
    defer allocator.free(temp_file);
    const schema_file = try std.fs.path.join(allocator, &.{ context.test_dir, "invalid-batch-size-schema.json" });
    defer allocator.free(schema_file);

    const final_config_content = try std.mem.concat(allocator, u8, &.{ "{\"performance\": {\"batchSize\": 0}, \"schema\": \"", context.test_dir, "/invalid-batch-size-schema.json\"}" });
    defer allocator.free(final_config_content);

    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = temp_file, .data = final_config_content });
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = schema_file, .data = "{}" });

    const result = loadConfig(allocator, temp_file);
    try std.testing.expectError(error.InvalidBatchSize, result);
}

test "ConfigLoader parses auth config" {
    const allocator = std.heap.smp_allocator;

    var context = try schema_helpers.TestContext.init(allocator, "config-auth");
    defer context.deinit();

    const temp_file = try std.fs.path.join(allocator, &.{ context.test_dir, "test-config-auth.json" });
    defer allocator.free(temp_file);
    const schema_file = try std.fs.path.join(allocator, &.{ context.test_dir, "auth-schema.json" });
    defer allocator.free(schema_file);

    const final_config_content = try std.mem.concat(allocator, u8, &.{ "{\"authentication\": {\"jwt\": {\"secret\": \"hs512-test-secret-0123456789abcdef0123456789abcdef0123456789abcdef\", \"algorithm\": \"HS512\", \"issuer\": \"zyncbase\", \"audience\": \"api\"}}, \"schema\": \"", context.test_dir, "/auth-schema.json\"}" });
    defer allocator.free(final_config_content);

    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = temp_file, .data = final_config_content });
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = schema_file, .data = "{}" });

    var config = try loadConfig(allocator, temp_file);
    defer config.deinit();

    // Verify auth config (JWT validation only - Hook Server is managed by CLI)
    try std.testing.expect(config.authentication.jwt_secret != null);
    try std.testing.expectEqualStrings("hs512-test-secret-0123456789abcdef0123456789abcdef0123456789abcdef", config.authentication.jwt_secret.?);
    try std.testing.expectEqualStrings("HS512", config.authentication.jwt_algorithm);
    try std.testing.expect(config.authentication.jwt_issuer != null);
    try std.testing.expectEqualStrings("zyncbase", config.authentication.jwt_issuer.?);
    try std.testing.expect(config.authentication.jwt_audience != null);
    try std.testing.expectEqualStrings("api", config.authentication.jwt_audience.?);
}

test "ConfigLoader parses security config" {
    const allocator = std.heap.smp_allocator;

    var context = try schema_helpers.TestContext.init(allocator, "config-security");
    defer context.deinit();

    const temp_file = try std.fs.path.join(allocator, &.{ context.test_dir, "test-config-security.json" });
    defer allocator.free(temp_file);
    const schema_file = try std.fs.path.join(allocator, &.{ context.test_dir, "security-schema.json" });
    defer allocator.free(schema_file);

    const final_config_content = try std.mem.concat(allocator, u8, &.{ "{\"security\": {\"allowedOrigins\": [\"https://example.com\", \"https://app.example.com\"], \"allowLocalhost\": false, \"maxMessagesPerSecond\": 200, \"maxConnections\": 20, \"maxConnectionsPerSubject\": 8, \"maxSubscriptions\": 5000, \"maxMessageSize\": 2097152, \"statsToken\": \"s3cret-stats-token\"}, \"schema\": \"", context.test_dir, "/security-schema.json\"}" });
    defer allocator.free(final_config_content);

    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = temp_file, .data = final_config_content });
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = schema_file, .data = "{}" });

    var config = try loadConfig(allocator, temp_file);
    defer config.deinit();

    // Verify security config
    try std.testing.expectEqual(@as(usize, 2), config.security.allowed_origins.len);
    try std.testing.expectEqualStrings("https://example.com", config.security.allowed_origins[0]);
    try std.testing.expectEqualStrings("https://app.example.com", config.security.allowed_origins[1]);
    try std.testing.expectEqual(false, config.security.allow_localhost);
    try std.testing.expectEqual(@as(u32, 200), config.security.max_messages_per_second);
    try std.testing.expectEqual(@as(u32, 20), config.security.max_connections);
    try std.testing.expectEqual(@as(u32, 8), config.security.max_connections_per_subject);
    try std.testing.expectEqual(@as(usize, 5000), config.security.max_subscriptions);
    try std.testing.expectEqual(@as(usize, 2097152), config.security.max_message_size);
    try std.testing.expectEqualStrings("s3cret-stats-token", config.security.stats_token.?);
}

test "config: allowedOrigins are lowercased and malformed entries are rejected" {
    const allocator = std.testing.allocator;

    var context = try schema_helpers.TestContext.init(allocator, "config-allowed-origins");
    defer context.deinit();
    const schema_file_path = try std.fs.path.join(allocator, &.{ context.test_dir, "schema.json" });
    defer allocator.free(schema_file_path);

    {
        const content = try std.fmt.allocPrint(allocator,
            \\{{"security": {{"allowedOrigins": ["HTTPS://App.Example.com", "http://localhost:5173", "HTTPS://*.Wild.Example.com"]}}, "schema": "{s}"}}
        , .{schema_file_path});
        defer allocator.free(content);
        const path = try writeConfigWithSchema(allocator, context.test_dir, "valid.json", schema_file_path, content);
        defer allocator.free(path);

        var config = try loadConfig(allocator, path);
        defer config.deinit();
        try std.testing.expectEqual(@as(usize, 3), config.security.allowed_origins.len);
        try std.testing.expectEqualStrings("https://app.example.com", config.security.allowed_origins[0]);
        try std.testing.expectEqualStrings("http://localhost:5173", config.security.allowed_origins[1]);
        try std.testing.expectEqualStrings("https://*.wild.example.com", config.security.allowed_origins[2]);
    }

    for ([_][]const u8{
        "\"https://app.example.com/\"",
        "\"https://app.*.example.com\"",
        "\"app.example.com\"",
        "42",
    }) |entry| {
        const content = try std.fmt.allocPrint(allocator,
            \\{{"security": {{"allowedOrigins": ["https://ok.example.com", {s}]}}, "schema": "{s}"}}
        , .{ entry, schema_file_path });
        defer allocator.free(content);
        const path = try writeConfigWithSchema(allocator, context.test_dir, "invalid.json", schema_file_path, content);
        defer allocator.free(path);
        try std.testing.expectError(error.InvalidAllowedOrigin, loadConfig(allocator, path));
    }
}

test "ConfigLoader parses inline schema configuration" {
    const allocator = std.heap.smp_allocator;

    const config_content =
        \\{
        \\  "schema": {
        \\    "tables": [
        \\      {
        \\        "name": "users",
        \\        "fields": [
        \\          { "name": "id", "type": "string" },
        \\          { "name": "name", "type": "string" }
        \\        ]
        \\      }
        \\    ]
        \\  }
        \\}
    ;

    var context = try schema_helpers.TestContext.init(allocator, "config-inline-schema");
    defer context.deinit();

    const temp_file = try std.fs.path.join(allocator, &.{ context.test_dir, "test-config-inline.json" });
    defer allocator.free(temp_file);

    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = temp_file, .data = config_content });

    var config = try loadConfig(allocator, temp_file);
    defer config.deinit();

    try std.testing.expect(config.schema_content != null);

    // Parse the generated JSON back to verify correctness
    var parsed_schema = try std.json.parseFromSlice(std.json.Value, allocator, config.schema_content.?, .{});
    defer parsed_schema.deinit();

    try std.testing.expect(parsed_schema.value == .object);
    const schema_obj = parsed_schema.value.object;
    const tables_val = schema_obj.get("tables") orelse unreachable;
    try std.testing.expect(tables_val == .array);

    const tables = tables_val.array;
    try std.testing.expectEqual(@as(usize, 1), tables.items.len);

    const user_table = tables.items[0].object;
    const name_val = user_table.get("name") orelse unreachable;
    try std.testing.expectEqualStrings("users", name_val.string);

    const fields_val = user_table.get("fields") orelse unreachable;
    const fields = fields_val.array;
    try std.testing.expectEqual(@as(usize, 2), fields.items.len);

    const f0_name = fields.items[0].object.get("name") orelse unreachable;
    try std.testing.expectEqualStrings("id", f0_name.string);

    const f1_name = fields.items[1].object.get("name") orelse unreachable;
    try std.testing.expectEqualStrings("name", f1_name.string);
}

// Configuration validation properties
// Invariant: Environment variable substitution
// For any configuration field containing ${VAR_NAME} syntax, the environment variable value should be substituted if it exists.
test "config: env var substitution" {
    const allocator = std.heap.smp_allocator;

    var context = try schema_helpers.TestContext.init(allocator, "config-env-vars");
    defer context.deinit();

    var environ = std.process.Environ.Map.init(allocator);
    defer environ.deinit();
    try environ.put("TEST_HOST", "192.168.1.1");
    try environ.put("TEST_JWT_SECRET", "test-secret-key-at-least-32-bytes");
    try environ.put("TEST_DATA_DIR", context.test_dir);

    const temp_file_path = try std.fs.path.join(allocator, &.{ context.test_dir, "test-config-env-vars.json" });
    defer allocator.free(temp_file_path);
    const schema_file_path = try std.fs.path.join(allocator, &.{ context.test_dir, "test-schema-env.json" });
    defer allocator.free(schema_file_path);

    // Create config with environment variable substitution
    const config_content = try std.fmt.allocPrint(allocator,
        \\{{
        \\  "server": {{
        \\    "host": "${{TEST_HOST}}"
        \\  }},
        \\  "authentication": {{
        \\    "jwt": {{
        \\      "secret": "${{TEST_JWT_SECRET}}"
        \\    }}
        \\  }},
        \\  "dataDir": "${{TEST_DATA_DIR}}",
        \\  "schema": "{s}"
        \\}}
    , .{schema_file_path});
    defer allocator.free(config_content);

    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = temp_file_path, .data = config_content });
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = schema_file_path, .data = "{}" });

    var config = try ConfigLoader.load(std.testing.io, &environ, allocator, temp_file_path);
    defer config.deinit();

    // Verify environment variables were substituted
    try std.testing.expectEqualStrings("192.168.1.1", config.server.host);
    try std.testing.expect(config.authentication.jwt_secret != null);
    try std.testing.expectEqualStrings("test-secret-key-at-least-32-bytes", config.authentication.jwt_secret.?);
    try std.testing.expectEqualStrings(context.test_dir, config.data_dir);
}

test "config: env var substitution - missing variable keeps original" {
    const allocator = std.heap.smp_allocator;
    var environ = std.process.Environ.Map.init(allocator);
    defer environ.deinit();

    var context = try schema_helpers.TestContext.init(allocator, "config-missing-env");
    defer context.deinit();

    const temp_file_path = try std.fs.path.join(allocator, &.{ context.test_dir, "test-config-missing-env-var.json" });
    defer allocator.free(temp_file_path);
    const schema_file_path = try std.fs.path.join(allocator, &.{ context.test_dir, "test-schema-missing-env.json" });
    defer allocator.free(schema_file_path);

    // Create config with non-existent environment variable
    // We use context.test_dir to ensure the directory is cleaned up even if substitution fails
    const config_content = try std.fmt.allocPrint(allocator,
        \\{{
        \\  "dataDir": "{s}/${{NONEXISTENT_VAR}}",
        \\  "schema": "{s}"
        \\}}
    , .{ context.test_dir, schema_file_path });
    defer allocator.free(config_content);

    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = temp_file_path, .data = config_content });
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = schema_file_path, .data = "{}" });

    var config = try ConfigLoader.load(std.testing.io, &environ, allocator, temp_file_path);
    defer config.deinit();

    // Verify original pattern is kept when variable doesn't exist
    const expected_data_dir = try std.fmt.allocPrint(allocator, "{s}/${{NONEXISTENT_VAR}}", .{context.test_dir});
    defer allocator.free(expected_data_dir);
    try std.testing.expectEqualStrings(expected_data_dir, config.data_dir);
}

test "config: env var substitution - multiple variables" {
    const allocator = std.heap.smp_allocator;

    var environ = std.process.Environ.Map.init(allocator);
    defer environ.deinit();
    try environ.put("TEST_ORIGIN_1", "https://example.com");
    try environ.put("TEST_ORIGIN_2", "https://app.example.com");

    var context = try schema_helpers.TestContext.init(allocator, "config-multiple-env");
    defer context.deinit();

    const temp_file_path = try std.fs.path.join(allocator, &.{ context.test_dir, "test-config-multiple-env-vars.json" });
    defer allocator.free(temp_file_path);
    const schema_file_path = try std.fs.path.join(allocator, &.{ context.test_dir, "test-schema-multiple-env.json" });
    defer allocator.free(schema_file_path);

    // Create config with multiple environment variables
    const config_content = try std.fmt.allocPrint(allocator,
        \\{{
        \\  "security": {{
        \\    "allowedOrigins": ["${{TEST_ORIGIN_1}}", "${{TEST_ORIGIN_2}}"]
        \\  }},
        \\  "schema": "{s}"
        \\}}
    , .{schema_file_path});
    defer allocator.free(config_content);

    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = temp_file_path, .data = config_content });
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = schema_file_path, .data = "{}" });

    var config = try ConfigLoader.load(std.testing.io, &environ, allocator, temp_file_path);
    defer config.deinit();

    // Verify all environment variables were substituted
    try std.testing.expectEqual(@as(usize, 2), config.security.allowed_origins.len);
    try std.testing.expectEqualStrings("https://example.com", config.security.allowed_origins[0]);
    try std.testing.expectEqualStrings("https://app.example.com", config.security.allowed_origins[1]);
}

// Invariant: substitution happens in parsed string values, so a value is
// used byte for byte and a placeholder outside a string is invalid JSON.
test "config: env var values keep quotes and backslashes" {
    const allocator = std.testing.allocator;
    var context = try schema_helpers.TestContext.init(allocator, "config-env-bytes");
    defer context.deinit();

    var environ = std.process.Environ.Map.init(allocator);
    defer environ.deinit();
    const secret = "has \"quotes\", a \\n backslash, and over 32 bytes";
    try environ.put("TEST_RAW_SECRET", secret);
    try environ.put("TEST_PORT", "8080");

    const path = try std.fs.path.join(allocator, &.{ context.test_dir, "config.json" });
    defer allocator.free(path);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{
        .sub_path = path,
        .data = "{\"authentication\": {\"jwt\": {\"secret\": \"${TEST_RAW_SECRET}\"}}}",
    });
    var diag = Diagnostics.init(allocator);
    defer diag.deinit();
    var config = try ConfigLoader.loadWithDiagnostics(std.testing.io, &environ, allocator, path, &diag);
    defer config.deinit();
    try std.testing.expectEqualStrings(secret, config.authentication.jwt_secret orelse return error.TestExpectedValue);

    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = "{\"server\": {\"port\": ${TEST_PORT}}}" });
    try std.testing.expectError(error.SyntaxError, ConfigLoader.loadWithDiagnostics(std.testing.io, &environ, allocator, path, &diag));
}

// Server configuration properties
// Invariant: Configuration validation
// For any configuration, validation should catch invalid values and return descriptive errors.
test "config: validation - port range" {
    const allocator = std.heap.smp_allocator;

    var context = try schema_helpers.TestContext.init(allocator, "config-port-range");
    defer context.deinit();

    const schema_file_path = try std.fs.path.join(allocator, &.{ context.test_dir, "test-schema-port-range.json" });
    defer allocator.free(schema_file_path);

    // 0 asks the OS for a free port.
    const cases = [_]struct { port: i64, expected: ?anyerror }{
        .{ .port = 0, .expected = null },
        .{ .port = 65535, .expected = null },
        .{ .port = -1, .expected = error.InvalidPort },
        .{ .port = 65536, .expected = error.InvalidPort },
    };
    for (cases, 0..) |case, i| {
        const config_content = try std.fmt.allocPrint(allocator,
            \\{{
            \\  "server": {{
            \\    "port": {d}
            \\  }},
            \\  "schema": "{s}"
            \\}}
        , .{ case.port, schema_file_path });
        defer allocator.free(config_content);

        const name = try std.fmt.allocPrint(allocator, "test-config-port-range-{d}.json", .{i});
        defer allocator.free(name);
        const temp_file_path = try writeConfigWithSchema(allocator, context.test_dir, name, schema_file_path, config_content);
        defer allocator.free(temp_file_path);

        if (case.expected) |expected| {
            try std.testing.expectError(expected, loadConfig(allocator, temp_file_path));
        } else {
            var config = try loadConfig(allocator, temp_file_path);
            defer config.deinit();
            try std.testing.expectEqual(@as(u16, @intCast(case.port)), config.server.port);
        }
    }
}

test "config: server idle timeout accepts 2 through 239 seconds" {
    const allocator = std.heap.smp_allocator;

    var context = try schema_helpers.TestContext.init(allocator, "config-idle-timeout");
    defer context.deinit();

    const schema_file_path = try std.fs.path.join(allocator, &.{ context.test_dir, "test-schema-idle-timeout.json" });
    defer allocator.free(schema_file_path);

    const cases = [_]struct { value: i64, expected: ?u16 }{
        .{ .value = 2, .expected = 2 },
        .{ .value = 239, .expected = 239 },
        .{ .value = 1, .expected = null },
        .{ .value = 240, .expected = null },
    };

    for (cases, 0..) |case, index| {
        const config_content = try std.fmt.allocPrint(allocator,
            \\{{
            \\  "server": {{"idleTimeoutSeconds": {d}}},
            \\  "schema": "{s}"
            \\}}
        , .{ case.value, schema_file_path });
        defer allocator.free(config_content);

        const config_file_name = try std.fmt.allocPrint(allocator, "test-config-idle-timeout-{d}.json", .{index});
        defer allocator.free(config_file_name);
        const config_file_path = try writeConfigWithSchema(allocator, context.test_dir, config_file_name, schema_file_path, config_content);
        defer allocator.free(config_file_path);

        if (case.expected) |expected| {
            var config = try loadConfig(allocator, config_file_path);
            defer config.deinit();
            try std.testing.expectEqual(expected, config.server.idle_timeout_seconds);
        } else {
            try std.testing.expectError(error.InvalidIdleTimeout, loadConfig(allocator, config_file_path));
        }
    }
}

test "config: validation - invalid max message size" {
    const allocator = std.heap.smp_allocator;

    var context = try schema_helpers.TestContext.init(allocator, "config-invalid-max-msg");
    defer context.deinit();

    const schema_file_path = try std.fs.path.join(allocator, &.{ context.test_dir, "test-schema-invalid-max-message.json" });
    defer allocator.free(schema_file_path);

    const config_content = try std.fmt.allocPrint(allocator,
        \\{{
        \\  "security": {{
        \\    "maxMessageSize": 0
        \\  }},
        \\  "schema": "{s}"
        \\}}
    , .{schema_file_path});
    defer allocator.free(config_content);

    const temp_file_path = try writeConfigWithSchema(allocator, context.test_dir, "test-config-invalid-max-message-size.json", schema_file_path, config_content);
    defer allocator.free(temp_file_path);

    const result = loadConfig(allocator, temp_file_path);
    try std.testing.expectError(error.InvalidMaxMessageSize, result);
}

test "config: validation - invalid max query response size" {
    const allocator = std.heap.smp_allocator;

    var context = try schema_helpers.TestContext.init(allocator, "config-invalid-max-query-resp");
    defer context.deinit();

    const schema_file_path = try std.fs.path.join(allocator, &.{ context.test_dir, "test-schema-invalid-max-query-response.json" });
    defer allocator.free(schema_file_path);

    const config_content = try std.fmt.allocPrint(allocator,
        \\{{
        \\  "security": {{
        \\    "maxQueryResponseSize": 0
        \\  }},
        \\  "schema": "{s}"
        \\}}
    , .{schema_file_path});
    defer allocator.free(config_content);

    const temp_file_path = try writeConfigWithSchema(allocator, context.test_dir, "test-config-invalid-max-query-response-size.json", schema_file_path, config_content);
    defer allocator.free(temp_file_path);

    const result = loadConfig(allocator, temp_file_path);
    try std.testing.expectError(error.InvalidMaxQueryResponseSize, result);
}

test "config: validation - zero ticket ttl" {
    const allocator = std.heap.smp_allocator;

    var context = try schema_helpers.TestContext.init(allocator, "config-invalid-ticket-ttl");
    defer context.deinit();

    const schema_file_path = try std.fs.path.join(allocator, &.{ context.test_dir, "test-schema-invalid-ticket-ttl.json" });
    defer allocator.free(schema_file_path);

    const config_content = try std.fmt.allocPrint(allocator,
        \\{{
        \\  "authentication": {{
        \\    "ticket": {{ "ttlSeconds": 0 }}
        \\  }},
        \\  "schema": "{s}"
        \\}}
    , .{schema_file_path});
    defer allocator.free(config_content);

    const temp_file_path = try writeConfigWithSchema(allocator, context.test_dir, "test-config-invalid-ticket-ttl.json", schema_file_path, config_content);
    defer allocator.free(temp_file_path);

    const result = loadConfig(allocator, temp_file_path);
    try std.testing.expectError(error.InvalidTicketTtl, result);
}

test "config: validation - short HMAC secrets" {
    const allocator = std.heap.smp_allocator;

    var context = try schema_helpers.TestContext.init(allocator, "config-short-secrets");
    defer context.deinit();

    const schema_file_path = try std.fs.path.join(allocator, &.{ context.test_dir, "test-schema-short-secrets.json" });
    defer allocator.free(schema_file_path);

    const secret_32 = "0123456789abcdef0123456789abcdef";
    const cases = [_]struct { auth: []const u8, expected: ?anyerror }{
        // HS256 needs 32 bytes, HS512 needs 64.
        .{ .auth = "\"jwt\": { \"secret\": \"" ++ secret_32[0..31] ++ "\" }", .expected = error.JwtSecretTooShort },
        .{ .auth = "\"jwt\": { \"secret\": \"" ++ secret_32 ++ "\" }", .expected = null },
        .{ .auth = "\"jwt\": { \"secret\": \"" ++ secret_32 ++ "\", \"algorithm\": \"HS512\" }", .expected = error.JwtSecretTooShort },
        .{ .auth = "\"jwt\": { \"secret\": \"" ++ secret_32 ++ secret_32 ++ "\", \"algorithm\": \"HS512\" }", .expected = null },
        .{ .auth = "\"ticket\": { \"secret\": \"" ++ secret_32[0..31] ++ "\" }", .expected = error.TicketSecretTooShort },
        .{ .auth = "\"ticket\": { \"secret\": \"" ++ secret_32 ++ "\" }", .expected = null },
        .{ .auth = "\"service\": { \"secret\": \"" ++ secret_32[0..31] ++ "\" }", .expected = error.ServiceSecretTooShort },
        .{ .auth = "\"service\": { \"secret\": \"" ++ secret_32 ++ "\" }", .expected = null },
    };

    for (cases, 0..) |case, i| {
        const config_content = try std.fmt.allocPrint(allocator,
            \\{{
            \\  "authentication": {{ {s} }},
            \\  "schema": "{s}"
            \\}}
        , .{ case.auth, schema_file_path });
        defer allocator.free(config_content);

        const name = try std.fmt.allocPrint(allocator, "test-config-short-secrets-{d}.json", .{i});
        defer allocator.free(name);
        const temp_file_path = try writeConfigWithSchema(allocator, context.test_dir, name, schema_file_path, config_content);
        defer allocator.free(temp_file_path);

        if (case.expected) |expected| {
            try std.testing.expectError(expected, loadConfig(allocator, temp_file_path));
        } else {
            var config = try loadConfig(allocator, temp_file_path);
            config.deinit();
        }
    }
}

test "config: jwksUrl requires https except loopback" {
    const allocator = std.heap.smp_allocator;

    var context = try schema_helpers.TestContext.init(allocator, "config-jwks-url");
    defer context.deinit();

    const schema_file_path = try std.fs.path.join(allocator, &.{ context.test_dir, "test-schema-jwks-url.json" });
    defer allocator.free(schema_file_path);

    const secret_32 = "0123456789abcdef0123456789abcdef";
    const client_id = "test-client-id.apps.googleusercontent.com";
    const cases = [_]struct { auth: []const u8, expected: ?anyerror }{
        .{ .auth = "\"jwt\": { \"secret\": \"" ++ secret_32 ++ "\", \"jwksUrl\": \"https://idp.example/certs\" }", .expected = null },
        .{ .auth = "\"jwt\": { \"secret\": \"" ++ secret_32 ++ "\", \"jwksUrl\": \"http://127.0.0.1:9999/certs\" }", .expected = null },
        .{ .auth = "\"jwt\": { \"secret\": \"" ++ secret_32 ++ "\", \"jwksUrl\": \"http://[::1]:9999/certs\" }", .expected = null },
        .{ .auth = "\"jwt\": { \"secret\": \"" ++ secret_32 ++ "\", \"jwksUrl\": \"HTTP://LOCALHOST/certs\" }", .expected = null },
        .{ .auth = "\"jwt\": { \"secret\": \"" ++ secret_32 ++ "\", \"jwksUrl\": \"http://idp.example/certs\" }", .expected = error.InvalidJwksUrl },
        .{ .auth = "\"jwt\": { \"secret\": \"" ++ secret_32 ++ "\", \"jwksUrl\": \"http://127.0.0.1.evil.example/certs\" }", .expected = error.InvalidJwksUrl },
        .{ .auth = "\"jwt\": { \"secret\": \"" ++ secret_32 ++ "\", \"jwksUrl\": \"ws://idp.example/certs\" }", .expected = error.InvalidJwksUrl },
        .{ .auth = "\"google\": { \"clientId\": \"" ++ client_id ++ "\", \"secret\": \"" ++ secret_32 ++ "\", \"jwksUrl\": \"http://idp.example/certs\" }", .expected = error.InvalidJwksUrl },
        .{ .auth = "\"google\": { \"clientId\": \"" ++ client_id ++ "\", \"secret\": \"" ++ secret_32 ++ "\", \"jwksUrl\": \"http://127.0.0.1:9999/certs\" }", .expected = null },
    };

    for (cases, 0..) |case, i| {
        const config_content = try std.fmt.allocPrint(allocator,
            \\{{
            \\  "authentication": {{ {s} }},
            \\  "schema": "{s}"
            \\}}
        , .{ case.auth, schema_file_path });
        defer allocator.free(config_content);

        const name = try std.fmt.allocPrint(allocator, "config-jwks-url-{d}.json", .{i});
        defer allocator.free(name);
        const temp_file_path = try writeConfigWithSchema(allocator, context.test_dir, name, schema_file_path, config_content);
        defer allocator.free(temp_file_path);

        if (case.expected) |expected| {
            try std.testing.expectError(expected, loadConfig(allocator, temp_file_path));
        } else {
            var config = try loadConfig(allocator, temp_file_path);
            config.deinit();
        }
    }
}

test "config: service secret and reserved authentication names" {
    const allocator = std.heap.smp_allocator;
    var context = try schema_helpers.TestContext.init(allocator, "config-service-auth");
    defer context.deinit();
    const schema_file_path = try std.fs.path.join(allocator, &.{ context.test_dir, "test-schema-service-auth.json" });
    defer allocator.free(schema_file_path);

    const secret = "service-secret-0123456789abcdef0123";
    const cases = [_]struct { auth: []const u8, expected: ?anyerror }{
        .{ .auth = "\"service\": { \"secret\": \"" ++ secret ++ "\" }", .expected = null },
        // An equal user-token secret would let its holder sign service tokens.
        .{ .auth = "\"jwt\": { \"secret\": \"" ++ secret ++ "\" }, \"service\": { \"secret\": \"" ++ secret ++ "\" }", .expected = error.ServiceSecretMatchesJwtSecret },
        // Service tokens are always HS256; there is nothing else to configure.
        .{ .auth = "\"service\": { \"secret\": \"" ++ secret ++ "\", \"algorithm\": \"HS512\" }", .expected = error.UnknownConfigKey },
        // Subject namespaces are fixed; the SDK always sends "anon:".
        .{ .auth = "\"anonymous\": { \"enabled\": true, \"subjectPrefix\": \"guest:\" }", .expected = error.UnknownConfigKey },
        .{ .auth = "\"session\": { \"claims\": { \"svc\": \"isService\" } }", .expected = error.ReservedSessionClaim },
        .{ .auth = "\"session\": { \"claims\": { \"guest\": \"isAnonymous\" } }", .expected = error.ReservedSessionClaim },
    };
    for (cases, 0..) |case, i| {
        const config_content = try std.fmt.allocPrint(allocator,
            \\{{
            \\  "authentication": {{ {s} }},
            \\  "schema": "{s}"
            \\}}
        , .{ case.auth, schema_file_path });
        defer allocator.free(config_content);
        const name = try std.fmt.allocPrint(allocator, "test-config-service-auth-{d}.json", .{i});
        defer allocator.free(name);
        const temp_file_path = try writeConfigWithSchema(allocator, context.test_dir, name, schema_file_path, config_content);
        defer allocator.free(temp_file_path);
        if (case.expected) |expected| {
            try std.testing.expectError(expected, loadConfig(allocator, temp_file_path));
        } else {
            var config = try loadConfig(allocator, temp_file_path);
            defer config.deinit();
            try std.testing.expectEqualStrings(secret, config.authentication.service_secret orelse return error.TestExpectedValue);
        }
    }
}

test "config: google authentication parsing and validation" {
    const allocator = std.heap.smp_allocator;
    var context = try schema_helpers.TestContext.init(allocator, "config-google-auth");
    defer context.deinit();
    const schema_file_path = try std.fs.path.join(allocator, &.{ context.test_dir, "test-schema-google-auth.json" });
    defer allocator.free(schema_file_path);

    const google_secret = "google-secret-0123456789abcdef012345";
    const other_secret = "other-secret-0123456789abcdef0123456";
    const client_id = "123456.apps.googleusercontent.com";

    // Valid defaults
    {
        const config_content = try std.fmt.allocPrint(allocator,
            \\{{
            \\  "authentication": {{
            \\    "google": {{
            \\      "clientId": "{s}",
            \\      "secret": "{s}"
            \\    }}
            \\  }},
            \\  "schema": "{s}"
            \\}}
        , .{ client_id, google_secret, schema_file_path });
        defer allocator.free(config_content);
        const temp_file_path = try writeConfigWithSchema(allocator, context.test_dir, "google-defaults.json", schema_file_path, config_content);
        defer allocator.free(temp_file_path);
        var config = try loadConfig(allocator, temp_file_path);
        defer config.deinit();
        const g = config.authentication.google orelse return error.TestExpectedValue;
        try std.testing.expectEqualStrings(client_id, g.client_id);
        try std.testing.expectEqualStrings(google_secret, g.secret);
        try std.testing.expectEqual(@as(u32, 604_800), g.session_ttl_seconds);
        try std.testing.expectEqualStrings("https://www.googleapis.com/oauth2/v3/certs", g.jwks_url);
    }

    // Valid overrides
    {
        const config_content = try std.fmt.allocPrint(allocator,
            \\{{
            \\  "authentication": {{
            \\    "jwt": {{ "secret": "{s}" }},
            \\    "google": {{
            \\      "clientId": "{s}",
            \\      "secret": "{s}",
            \\      "sessionTtlSeconds": 3600,
            \\      "jwksUrl": "http://127.0.0.1:9999/certs"
            \\    }}
            \\  }},
            \\  "schema": "{s}"
            \\}}
        , .{ other_secret, client_id, google_secret, schema_file_path });
        defer allocator.free(config_content);
        const temp_file_path = try writeConfigWithSchema(allocator, context.test_dir, "google-overrides.json", schema_file_path, config_content);
        defer allocator.free(temp_file_path);
        var config = try loadConfig(allocator, temp_file_path);
        defer config.deinit();
        const g = config.authentication.google orelse return error.TestExpectedValue;
        try std.testing.expectEqual(@as(u32, 3600), g.session_ttl_seconds);
        try std.testing.expectEqualStrings("http://127.0.0.1:9999/certs", g.jwks_url);
    }

    const cases = [_]struct { auth: []const u8, expected: anyerror }{
        .{ .auth = "\"google\": { \"secret\": \"" ++ google_secret ++ "\" }", .expected = error.InvalidGoogleConfig },
        .{ .auth = "\"google\": { \"clientId\": \"" ++ client_id ++ "\" }", .expected = error.InvalidGoogleConfig },
        .{ .auth = "\"google\": { \"clientId\": \"\", \"secret\": \"" ++ google_secret ++ "\" }", .expected = error.InvalidGoogleConfig },
        .{ .auth = "\"google\": { \"clientId\": \"${UNSET_GOOGLE_CLIENT_ID}\", \"secret\": \"" ++ google_secret ++ "\" }", .expected = error.InvalidGoogleConfig },
        .{ .auth = "\"google\": { \"clientId\": \"" ++ client_id ++ "\", \"secret\": \"${UNSET_GOOGLE_SECRET}\" }", .expected = error.InvalidGoogleConfig },
        .{ .auth = "\"google\": { \"clientId\": \"" ++ client_id ++ "\", \"secret\": \"" ++ google_secret ++ "\", \"jwksUrl\": \"${UNSET_JWKS}\" }", .expected = error.InvalidGoogleConfig },
        .{ .auth = "\"google\": { \"clientId\": \"" ++ client_id ++ "\", \"secret\": \"short-secret\" }", .expected = error.GoogleSecretTooShort },
        .{ .auth = "\"service\": { \"secret\": \"" ++ google_secret ++ "\" }, \"google\": { \"clientId\": \"" ++ client_id ++ "\", \"secret\": \"" ++ google_secret ++ "\" }", .expected = error.GoogleSecretMatchesServiceSecret },
        .{ .auth = "\"jwt\": { \"secret\": \"" ++ google_secret ++ "\" }, \"google\": { \"clientId\": \"" ++ client_id ++ "\", \"secret\": \"" ++ google_secret ++ "\" }", .expected = error.GoogleSecretMatchesJwtSecret },
        .{ .auth = "\"google\": { \"clientId\": \"" ++ client_id ++ "\", \"secret\": \"" ++ google_secret ++ "\", \"sessionTtlSeconds\": 0 }", .expected = error.InvalidGoogleSessionTtl },
        .{ .auth = "\"google\": { \"clientId\": \"" ++ client_id ++ "\", \"secret\": \"" ++ google_secret ++ "\", \"sessionTtlSeconds\": 59 }", .expected = error.InvalidGoogleSessionTtl },
        .{ .auth = "\"google\": { \"clientId\": \"" ++ client_id ++ "\", \"secret\": \"" ++ google_secret ++ "\", \"sessionTtlSeconds\": 2592001 }", .expected = error.InvalidGoogleSessionTtl },
        .{ .auth = "\"google\": { \"clientId\": \"" ++ client_id ++ "\", \"secret\": \"" ++ google_secret ++ "\", \"unknown\": true }", .expected = error.UnknownConfigKey },
    };
    for (cases, 0..) |case, i| {
        const config_content = try std.fmt.allocPrint(allocator,
            \\{{
            \\  "authentication": {{ {s} }},
            \\  "schema": "{s}"
            \\}}
        , .{ case.auth, schema_file_path });
        defer allocator.free(config_content);
        const name = try std.fmt.allocPrint(allocator, "google-err-{d}.json", .{i});
        defer allocator.free(name);
        const temp_file_path = try writeConfigWithSchema(allocator, context.test_dir, name, schema_file_path, config_content);
        defer allocator.free(temp_file_path);
        try std.testing.expectError(case.expected, loadConfig(allocator, temp_file_path));
    }
}

test "config: parses session token grace period" {
    const allocator = std.heap.smp_allocator;

    var context = try schema_helpers.TestContext.init(allocator, "config-token-grace-period");
    defer context.deinit();

    const schema_file_path = try std.fs.path.join(allocator, &.{ context.test_dir, "test-schema-token-grace-period.json" });
    defer allocator.free(schema_file_path);

    // No `claims` block: the loader must still read the grace period.
    {
        const config_content = try std.fmt.allocPrint(allocator,
            \\{{
            \\  "authentication": {{
            \\    "session": {{ "tokenGracePeriodSeconds": 5 }}
            \\  }},
            \\  "schema": "{s}"
            \\}}
        , .{schema_file_path});
        defer allocator.free(config_content);

        const temp_file_path = try writeConfigWithSchema(allocator, context.test_dir, "test-config-token-grace-period.json", schema_file_path, config_content);
        defer allocator.free(temp_file_path);

        var config = try loadConfig(allocator, temp_file_path);
        defer config.deinit();
        try std.testing.expectEqual(@as(u32, 5), config.authentication.session.token_grace_period_seconds);
    }

    // Zero means "no grace"; it is a legal value.
    {
        const config_content = try std.fmt.allocPrint(allocator,
            \\{{
            \\  "authentication": {{
            \\    "session": {{ "tokenGracePeriodSeconds": 0 }}
            \\  }},
            \\  "schema": "{s}"
            \\}}
        , .{schema_file_path});
        defer allocator.free(config_content);

        const temp_file_path = try writeConfigWithSchema(allocator, context.test_dir, "test-config-token-grace-period-zero.json", schema_file_path, config_content);
        defer allocator.free(temp_file_path);

        var config = try loadConfig(allocator, temp_file_path);
        defer config.deinit();
        try std.testing.expectEqual(@as(u32, 0), config.authentication.session.token_grace_period_seconds);
    }
}

test "config: validation - zero max subscriptions" {
    const allocator = std.heap.smp_allocator;

    var context = try schema_helpers.TestContext.init(allocator, "config-invalid-max-subscriptions");
    defer context.deinit();

    const schema_file_path = try std.fs.path.join(allocator, &.{ context.test_dir, "test-schema-invalid-max-subscriptions.json" });
    defer allocator.free(schema_file_path);

    const config_content = try std.fmt.allocPrint(allocator,
        \\{{
        \\  "security": {{ "maxSubscriptions": 0 }},
        \\  "schema": "{s}"
        \\}}
    , .{schema_file_path});
    defer allocator.free(config_content);

    const temp_file_path = try writeConfigWithSchema(allocator, context.test_dir, "test-config-invalid-max-subscriptions.json", schema_file_path, config_content);
    defer allocator.free(temp_file_path);

    try std.testing.expectError(error.InvalidMaxSubscriptions, loadConfig(allocator, temp_file_path));
}

test "config: validation - empty stats token" {
    const allocator = std.heap.smp_allocator;

    var context = try schema_helpers.TestContext.init(allocator, "config-invalid-stats-token");
    defer context.deinit();

    const schema_file_path = try std.fs.path.join(allocator, &.{ context.test_dir, "test-schema-invalid-stats-token.json" });
    defer allocator.free(schema_file_path);

    const config_content = try std.fmt.allocPrint(allocator,
        \\{{
        \\  "security": {{ "statsToken": "" }},
        \\  "schema": "{s}"
        \\}}
    , .{schema_file_path});
    defer allocator.free(config_content);

    const temp_file_path = try writeConfigWithSchema(allocator, context.test_dir, "test-config-invalid-stats-token.json", schema_file_path, config_content);
    defer allocator.free(temp_file_path);

    try std.testing.expectError(error.InvalidStatsToken, loadConfig(allocator, temp_file_path));
}

test "config: validation - unresolved stats token placeholder" {
    const allocator = std.heap.smp_allocator;

    var context = try schema_helpers.TestContext.init(allocator, "config-unresolved-stats-token");
    defer context.deinit();

    const schema_file_path = try std.fs.path.join(allocator, &.{ context.test_dir, "test-schema-unresolved-stats-token.json" });
    defer allocator.free(schema_file_path);

    const config_content = try std.fmt.allocPrint(allocator,
        \\{{
        \\  "security": {{ "statsToken": "${{ZYNCBASE_TEST_UNSET_STATS_TOKEN_9F3A}}" }},
        \\  "schema": "{s}"
        \\}}
    , .{schema_file_path});
    defer allocator.free(config_content);

    const temp_file_path = try writeConfigWithSchema(allocator, context.test_dir, "test-config-unresolved-stats-token.json", schema_file_path, config_content);
    defer allocator.free(temp_file_path);

    try std.testing.expectError(error.InvalidStatsToken, loadConfig(allocator, temp_file_path));
}

test "config: max query response size defaults to 8 MiB and is overridable" {
    const allocator = std.heap.smp_allocator;

    var context = try schema_helpers.TestContext.init(allocator, "config-max-query-resp");
    defer context.deinit();

    const schema_file_path = try std.fs.path.join(allocator, &.{ context.test_dir, "test-schema-max-query-response.json" });
    defer allocator.free(schema_file_path);

    {
        const config_content = try std.fmt.allocPrint(allocator,
            \\{{
            \\  "schema": "{s}"
            \\}}
        , .{schema_file_path});
        defer allocator.free(config_content);

        const temp_file_path = try writeConfigWithSchema(allocator, context.test_dir, "test-config-max-query-response-default.json", schema_file_path, config_content);
        defer allocator.free(temp_file_path);

        var config = try loadConfig(allocator, temp_file_path);
        defer config.deinit();
        try std.testing.expectEqual(@as(usize, 8 * 1024 * 1024), config.security.max_query_response_size);
    }

    {
        const config_content = try std.fmt.allocPrint(allocator,
            \\{{
            \\  "security": {{
            \\    "maxQueryResponseSize": 2097152
            \\  }},
            \\  "schema": "{s}"
            \\}}
        , .{schema_file_path});
        defer allocator.free(config_content);

        const temp_file_path = try writeConfigWithSchema(allocator, context.test_dir, "test-config-max-query-response-override.json", schema_file_path, config_content);
        defer allocator.free(temp_file_path);

        var config = try loadConfig(allocator, temp_file_path);
        defer config.deinit();
        try std.testing.expectEqual(@as(usize, 2097152), config.security.max_query_response_size);
    }
}

// Invariant: a missing default schema falls back to the implicit users-only
// schema, but a schema path the config names must exist.
test "config: missing schema file is allowed only when not configured" {
    const allocator = std.heap.smp_allocator;

    var context = try schema_helpers.TestContext.init(allocator, "config-missing-schema");
    defer context.deinit();

    const default_path = try std.fs.path.join(allocator, &.{ context.test_dir, "default-schema.json" });
    defer allocator.free(default_path);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = default_path, .data = "{}" });
    var defaulted = try loadConfig(allocator, default_path);
    defer defaulted.deinit();
    const default_schema = try std.fs.path.join(allocator, &.{ context.test_dir, "schema.json" });
    defer allocator.free(default_schema);
    try std.testing.expectEqualStrings(default_schema, defaulted.schema_file);
    try std.testing.expect(!defaulted.schema_file_explicit);

    const explicit_path = try std.fs.path.join(allocator, &.{ context.test_dir, "explicit-schema.json" });
    defer allocator.free(explicit_path);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = explicit_path, .data = "{\"schema\": \"/nonexistent/schema.json\"}" });
    var diag = Diagnostics.init(allocator);
    defer diag.deinit();
    try std.testing.expectError(error.SchemaFileNotFound, loadConfigDiag(allocator, explicit_path, &diag));
    try std.testing.expectEqualStrings("schema file \"/nonexistent/schema.json\" not found", diag.items()[0]);
}

test "config: file existence validation - auth rules file not found" {
    const allocator = std.heap.smp_allocator;

    var context = try schema_helpers.TestContext.init(allocator, "config-missing-auth");
    defer context.deinit();

    const temp_file_path = try std.fs.path.join(allocator, &.{ context.test_dir, "test-config-missing-auth-rules.json" });
    defer allocator.free(temp_file_path);
    const schema_file_path = try std.fs.path.join(allocator, &.{ context.test_dir, "test-schema-missing-auth.json" });
    defer allocator.free(schema_file_path);

    const config_content = try std.fmt.allocPrint(allocator,
        \\{{
        \\  "authorization": "/nonexistent/auth-rules.json",
        \\  "schema": "{s}"
        \\}}
    , .{schema_file_path});
    defer allocator.free(config_content);

    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = temp_file_path, .data = config_content });
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = schema_file_path, .data = "{}" });

    const result = loadConfig(allocator, temp_file_path);
    try std.testing.expectError(error.AuthRulesFileNotFound, result);
}

test "config: file existence validation - valid schema file" {
    const allocator = std.heap.smp_allocator;

    var context = try schema_helpers.TestContext.init(allocator, "config-valid-schema");
    defer context.deinit();

    const schema_file = try std.fs.path.join(allocator, &.{ context.test_dir, "test-schema-valid-schema-extra.json" });
    defer allocator.free(schema_file);
    const temp_file_path = try std.fs.path.join(allocator, &.{ context.test_dir, "test-config-valid-schema.json" });
    defer allocator.free(temp_file_path);

    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = schema_file, .data = "{}" });

    const config_content = try std.fmt.allocPrint(allocator,
        \\{{
        \\  "schema": "{s}"
        \\}}
    , .{schema_file});
    defer allocator.free(config_content);

    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = temp_file_path, .data = config_content });

    var config = try loadConfig(allocator, temp_file_path);
    defer config.deinit();

    // Verify schema file was loaded
    try std.testing.expectEqualStrings(schema_file, config.schema_file);
}

test "config: file existence validation - valid auth rules file" {
    const allocator = std.heap.smp_allocator;

    var context = try schema_helpers.TestContext.init(allocator, "config-valid-auth");
    defer context.deinit();

    const auth_rules_file = try std.fs.path.join(allocator, &.{ context.test_dir, "test-auth-rules.json" });
    defer allocator.free(auth_rules_file);
    const schema_file = try std.fs.path.join(allocator, &.{ context.test_dir, "test-schema-valid-auth.json" });
    defer allocator.free(schema_file);
    const temp_file_path = try std.fs.path.join(allocator, &.{ context.test_dir, "test-config-valid-auth-rules.json" });
    defer allocator.free(temp_file_path);

    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = auth_rules_file, .data = "{}" });
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = schema_file, .data = "{}" });

    const config_content = try std.fmt.allocPrint(allocator,
        \\{{
        \\  "authorization": "{s}",
        \\  "schema": "{s}"
        \\}}
    , .{ auth_rules_file, schema_file });
    defer allocator.free(config_content);

    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = temp_file_path, .data = config_content });

    var config = try loadConfig(allocator, temp_file_path);
    defer config.deinit();

    // Verify auth rules file was loaded
    try std.testing.expect(config.authorization_file != null);
    try std.testing.expectEqualStrings(auth_rules_file, config.authorization_file.?);
}

// Authorization selection properties
// Invariant: Configuration loading
// For any valid configuration, loading valid configuration produces the expected equivalent configuration.
test "config: load - server config" {
    const allocator = std.heap.smp_allocator;

    var context = try schema_helpers.TestContext.init(allocator, "config-roundtrip-server");
    defer context.deinit();

    const schema_file_path = try std.fs.path.join(allocator, &.{ context.test_dir, "test-schema-roundtrip-server.json" });
    defer allocator.free(schema_file_path);

    const config_content = try std.fmt.allocPrint(allocator,
        \\{{
        \\  "server": {{
        \\    "port": 8080,
        \\    "host": "127.0.0.1"
        \\  }},
        \\  "schema": "{s}"
        \\}}
    , .{schema_file_path});
    defer allocator.free(config_content);

    const temp_file_path = try writeConfigWithSchema(allocator, context.test_dir, "test-config-roundtrip-server.json", schema_file_path, config_content);
    defer allocator.free(temp_file_path);

    var config = try loadConfig(allocator, temp_file_path);
    defer config.deinit();

    // Verify values match original
    try std.testing.expectEqual(@as(u16, 8080), config.server.port);
    try std.testing.expectEqualStrings("127.0.0.1", config.server.host);
}

test "config: load - logging config" {
    const allocator = std.heap.smp_allocator;

    var context = try schema_helpers.TestContext.init(allocator, "config-roundtrip-logging");
    defer context.deinit();

    const schema_file_path = try std.fs.path.join(allocator, &.{ context.test_dir, "test-schema-roundtrip-logging.json" });
    defer allocator.free(schema_file_path);

    const config_content = try std.fmt.allocPrint(allocator,
        \\{{
        \\  "logging": {{
        \\    "level": "debug",
        \\    "format": "text"
        \\  }},
        \\  "schema": "{s}"
        \\}}
    , .{schema_file_path});
    defer allocator.free(config_content);

    const temp_file_path = try writeConfigWithSchema(allocator, context.test_dir, "test-config-roundtrip-logging.json", schema_file_path, config_content);
    defer allocator.free(temp_file_path);

    var config = try loadConfig(allocator, temp_file_path);
    defer config.deinit();

    // Verify values match original
    try std.testing.expectEqual(Config.LoggingConfig.LogLevel.debug, config.logging.level);
    try std.testing.expectEqual(Config.LoggingConfig.LogFormat.text, config.logging.format);
}

test "config: load - complete config" {
    const allocator = std.heap.smp_allocator;

    var context = try schema_helpers.TestContext.init(allocator, "config-roundtrip-complete");
    defer context.deinit();

    const schema_file_path = try std.fs.path.join(allocator, &.{ context.test_dir, "test-schema-roundtrip-complete.json" });
    defer allocator.free(schema_file_path);

    const config_content = try std.fmt.allocPrint(allocator,
        \\{{
        \\  "server": {{
        \\    "port": 8080,
        \\    "host": "127.0.0.1"
        \\  }},
        \\  "authentication": {{
        \\    "jwt": {{
        \\      "secret": "hs512-test-secret-0123456789abcdef0123456789abcdef0123456789abcdef",
        \\      "algorithm": "HS512",
        \\      "issuer": "zyncbase",
        \\      "audience": "api"
        \\    }}
        \\  }},
        \\  "security": {{
        \\    "allowedOrigins": ["https://example.com"],
        \\    "allowLocalhost": false,
        \\    "maxMessagesPerSecond": 200,
        \\    "maxConnections": 20,
        \\    "maxConnectionsPerSubject": 8,
        \\    "violationThreshold": 5,
        \\    "maxMessageSize": 2097152
        \\  }},
        \\  "logging": {{
        \\    "level": "debug",
        \\    "format": "text"
        \\  }},
        \\  "performance": {{
        \\    "messageBufferSize": 2000,
        \\    "batchWrites": false,
        \\    "batchSize": 50,
        \\    "batchTimeout": 20,
        \\    "statementCacheSize": 250
        \\  }},
        \\  "dataDir": "{s}",
        \\  "schema": "{s}"
        \\}}
    , .{ context.test_dir, schema_file_path });
    defer allocator.free(config_content);

    const temp_file_path = try writeConfigWithSchema(allocator, context.test_dir, "test-config-roundtrip-complete.json", schema_file_path, config_content);
    defer allocator.free(temp_file_path);

    var config = try loadConfig(allocator, temp_file_path);
    defer config.deinit();

    // Verify all values match original
    try std.testing.expectEqual(@as(u16, 8080), config.server.port);
    try std.testing.expectEqualStrings("127.0.0.1", config.server.host);

    try std.testing.expect(config.authentication.jwt_secret != null);
    try std.testing.expectEqualStrings("hs512-test-secret-0123456789abcdef0123456789abcdef0123456789abcdef", config.authentication.jwt_secret.?);
    try std.testing.expectEqualStrings("HS512", config.authentication.jwt_algorithm);
    try std.testing.expect(config.authentication.jwt_issuer != null);
    try std.testing.expectEqualStrings("zyncbase", config.authentication.jwt_issuer.?);
    try std.testing.expect(config.authentication.jwt_audience != null);
    try std.testing.expectEqualStrings("api", config.authentication.jwt_audience.?);

    try std.testing.expectEqual(@as(usize, 1), config.security.allowed_origins.len);
    try std.testing.expectEqualStrings("https://example.com", config.security.allowed_origins[0]);
    try std.testing.expectEqual(false, config.security.allow_localhost);
    try std.testing.expectEqual(@as(u32, 200), config.security.max_messages_per_second);
    try std.testing.expectEqual(@as(u32, 20), config.security.max_connections);
    try std.testing.expectEqual(@as(u32, 8), config.security.max_connections_per_subject);
    try std.testing.expectEqual(@as(u32, 5), config.security.violation_threshold);
    try std.testing.expectEqual(@as(usize, 2097152), config.security.max_message_size);

    try std.testing.expectEqual(Config.LoggingConfig.LogLevel.debug, config.logging.level);
    try std.testing.expectEqual(Config.LoggingConfig.LogFormat.text, config.logging.format);

    try std.testing.expectEqual(@as(usize, 2000), config.performance.message_buffer_size);
    try std.testing.expectEqual(false, config.performance.batch_writes);
    try std.testing.expectEqual(@as(usize, 50), config.performance.batch_size);
    try std.testing.expectEqual(@as(u32, 20), config.performance.batch_timeout);
    try std.testing.expectEqual(@as(usize, 250), config.performance.statement_cache_size);

    try std.testing.expectEqualStrings(context.test_dir, config.data_dir);
}

test "config: migrations directory defaults next to the schema file" {
    const allocator = std.testing.allocator;
    var context = try schema_helpers.TestContext.init(allocator, "config-migrations-default");
    defer context.deinit();

    const schema_file = try std.fs.path.join(allocator, &.{ context.test_dir, "app", "schema.json" });
    defer allocator.free(schema_file);
    try std.Io.Dir.cwd().createDirPath(std.testing.io, std.fs.path.dirname(schema_file) orelse return error.TestExpectedValue);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = schema_file, .data = "{}" });

    const path = try std.fs.path.join(allocator, &.{ context.test_dir, "config.json" });
    defer allocator.free(path);
    const content = try std.fmt.allocPrint(allocator, "{{\"schema\":\"{s}\"}}", .{schema_file});
    defer allocator.free(content);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = content });

    var config = try loadConfig(allocator, path);
    defer config.deinit();
    try std.testing.expect(config.migrations.snapshot);
    const dir = try config.migrationsDir(allocator);
    defer allocator.free(dir);
    const expected = try std.fs.path.join(allocator, &.{ context.test_dir, "app", "migrations" });
    defer allocator.free(expected);
    try std.testing.expectEqualStrings(expected, dir);
}

test "config: migrations settings are parsed" {
    const allocator = std.testing.allocator;
    var context = try schema_helpers.TestContext.init(allocator, "config-migrations");
    defer context.deinit();

    const path = try std.fs.path.join(allocator, &.{ context.test_dir, "config.json" });
    defer allocator.free(path);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{
        .sub_path = path,
        .data =
        \\{"schema":{"version":"1.0.0","store":{}},"migrations":{"dir":"db/migrations","snapshot":false}}
        ,
    });

    var config = try loadConfig(allocator, path);
    defer config.deinit();
    try std.testing.expect(!config.migrations.snapshot);
    const dir = try config.migrationsDir(allocator);
    defer allocator.free(dir);
    const expected = try std.fs.path.join(allocator, &.{ context.test_dir, "db", "migrations" });
    defer allocator.free(expected);
    try std.testing.expectEqualStrings(expected, dir);
}

test "config: inline schemas default to migrations next to the config" {
    const allocator = std.testing.allocator;
    var context = try schema_helpers.TestContext.init(allocator, "config-migrations-inline");
    defer context.deinit();

    const path = try std.fs.path.join(allocator, &.{ context.test_dir, "config.json" });
    defer allocator.free(path);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = "{\"schema\":{\"version\":\"1.0.0\",\"store\":{}}}" });

    var config = try loadConfig(allocator, path);
    defer config.deinit();
    const dir = try config.migrationsDir(allocator);
    defer allocator.free(dir);
    const expected = try std.fs.path.join(allocator, &.{ context.test_dir, "migrations" });
    defer allocator.free(expected);
    try std.testing.expectEqualStrings(expected, dir);
}

test "config: relative paths resolve against the config file's directory" {
    const allocator = std.testing.allocator;
    var context = try schema_helpers.TestContext.init(allocator, "config-relative-paths");
    defer context.deinit();

    // Named relative to the working directory, as a caller passes it.
    const app_dir = try std.fs.path.join(allocator, &.{ context.test_dir, "app" });
    defer allocator.free(app_dir);
    try std.Io.Dir.cwd().createDirPath(std.testing.io, app_dir);
    const files = [_][]const u8{ "schema.json", "authorization.json" };
    for (files) |name| {
        const file = try std.fs.path.join(allocator, &.{ app_dir, name });
        defer allocator.free(file);
        try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = file, .data = "{}" });
    }
    const path = try std.fs.path.join(allocator, &.{ app_dir, "zyncbase-config.json" });
    defer allocator.free(path);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{
        .sub_path = path,
        .data =
        \\{"schema":"./schema.json","authorization":"authorization.json","dataDir":"../data","migrations":{"dir":"db"}}
        ,
    });

    var config = try loadConfig(allocator, path);
    defer config.deinit();
    const authorization = config.authorization_file orelse return error.TestExpectedValue;
    const migrations_dir = config.migrations.dir orelse return error.TestExpectedValue;
    const expected = [_]struct { want: []const []const u8, got: []const u8 }{
        .{ .want = &.{ app_dir, "schema.json" }, .got = config.schema_file },
        .{ .want = &.{ app_dir, "authorization.json" }, .got = authorization },
        .{ .want = &.{ context.test_dir, "data" }, .got = config.data_dir },
        .{ .want = &.{ app_dir, "db" }, .got = migrations_dir },
    };
    for (expected) |case| {
        const want = try std.fs.path.join(allocator, case.want);
        defer allocator.free(want);
        try std.testing.expectEqualStrings(want, case.got);
    }
}

test "config: errors name the offending key or value" {
    const allocator = std.heap.smp_allocator;

    var context = try schema_helpers.TestContext.init(allocator, "config-diagnostics");
    defer context.deinit();

    const cases = [_]struct { content: []const u8, expected: anyerror, line: []const u8 }{
        .{ .content = "{\"servr\": {}}", .expected = error.UnknownConfigKey, .line = "unknown key \"servr\"" },
        .{ .content = "{\"security\": {\"allowedOrign\": []}}", .expected = error.UnknownConfigKey, .line = "unknown key \"allowedOrign\"" },
        .{ .content = "{\"server\": {\"port\": \"3000\"}}", .expected = error.TypeMismatch, .line = "\"port\" must be an integer" },
        .{ .content = "{\"server\": {\"port\": 70000}}", .expected = error.InvalidPort, .line = "\"port\" must be between 0 and 65535, got 70000" },
        .{ .content = "{\"logging\": {\"level\": \"verbose\"}}", .expected = error.InvalidLogLevel, .line = "unknown log level \"verbose\"; use debug, info, warn, or error" },
        .{ .content = "{\"security\": {\"allowedOrigins\": [\"example.com\"]}}", .expected = error.InvalidAllowedOrigin, .line = "invalid origin \"example.com\"; use an origin like \"https://app.example.com\" or \"https://*.example.com\"" },
        .{ .content = "{\"authentication\": {\"session\": {\"claims\": {\"uid\": \"userId\"}}}}", .expected = error.ReservedSessionClaim, .line = "claim \"uid\" cannot map to the built-in \"$session.userId\"" },
        .{ .content = "{\"performance\": {\"batchSize\": 0}}", .expected = error.InvalidBatchSize, .line = "\"batchSize\" must be greater than 0" },
        .{ .content = "{\n  \"server\": {\n    \"port\": 3000,\n  }\n}", .expected = error.SyntaxError, .line = ":4:3: invalid JSON" },
    };

    for (cases, 0..) |case, i| {
        const name = try std.fmt.allocPrint(allocator, "case-{d}.json", .{i});
        defer allocator.free(name);
        const path = try std.fs.path.join(allocator, &.{ context.test_dir, name });
        defer allocator.free(path);
        try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = case.content });

        var diag = Diagnostics.init(allocator);
        defer diag.deinit();
        try std.testing.expectError(case.expected, loadConfigDiag(allocator, path, &diag));
        try std.testing.expectEqual(@as(usize, 1), diag.items().len);
        try std.testing.expectEqualStrings(case.line, diag.items()[0]);
    }
}

test "config: a short JWT secret is reported without its value" {
    const allocator = std.heap.smp_allocator;

    var context = try schema_helpers.TestContext.init(allocator, "config-secret-diagnostics");
    defer context.deinit();

    const path = try std.fs.path.join(allocator, &.{ context.test_dir, "short-secret.json" });
    defer allocator.free(path);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{
        .sub_path = path,
        .data = "{\"authentication\": {\"jwt\": {\"secret\": \"sixty-four-bytes-is-what-hs512-needs\", \"algorithm\": \"HS512\"}}}",
    });

    var diag = Diagnostics.init(allocator);
    defer diag.deinit();
    try std.testing.expectError(error.JwtSecretTooShort, loadConfigDiag(allocator, path, &diag));
    try std.testing.expectEqualStrings("authentication.jwt.secret must be at least 64 bytes for HS512", diag.items()[0]);
    try std.testing.expect(std.mem.indexOf(u8, diag.items()[0], "sixty-four") == null);
}

test "config: an invalid config does not create the data directory" {
    const allocator = std.heap.smp_allocator;

    var context = try schema_helpers.TestContext.init(allocator, "config-no-side-effects");
    defer context.deinit();

    const data_dir = try std.fs.path.join(allocator, &.{ context.test_dir, "never-created" });
    defer allocator.free(data_dir);
    const content = try std.fmt.allocPrint(allocator, "{{\"dataDir\": \"{s}\", \"performance\": {{\"batchSize\": 0}}}}", .{data_dir});
    defer allocator.free(content);
    const path = try std.fs.path.join(allocator, &.{ context.test_dir, "invalid.json" });
    defer allocator.free(path);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = content });

    try std.testing.expectError(error.InvalidBatchSize, loadConfig(allocator, path));
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(std.testing.io, data_dir, .{}));
}

test "config: cli mode allows unresolved placeholders and skips creating data dir" {
    const allocator = std.heap.smp_allocator;

    var context = try schema_helpers.TestContext.init(allocator, "config-cli-mode-placeholders");
    defer context.deinit();

    const schema_file_path = try std.fs.path.join(allocator, &.{ context.test_dir, "schema.json" });
    defer allocator.free(schema_file_path);
    const data_dir = try std.fs.path.join(allocator, &.{ context.test_dir, "cli-data-never-created" });
    defer allocator.free(data_dir);

    const config_content = try std.fmt.allocPrint(allocator,
        \\{{
        \\  "dataDir": "{s}",
        \\  "schema": "{s}",
        \\  "authorization": "./missing-auth.json",
        \\  "security": {{
        \\    "allowedOrigins": ["${{APP_ORIGIN}}"],
        \\    "statsToken": "${{ZYNCBASE_STATS_TOKEN}}"
        \\  }},
        \\  "authentication": {{
        \\    "jwt": {{ "secret": "${{ZYNCBASE_JWT_SECRET}}" }},
        \\    "ticket": {{ "secret": "${{ZYNCBASE_TICKET_SECRET}}" }},
        \\    "service": {{ "secret": "${{ZYNCBASE_SERVICE_SECRET}}" }},
        \\    "google": {{
        \\      "clientId": "${{GOOGLE_CLIENT_ID}}",
        \\      "secret": "${{GOOGLE_SECRET}}",
        \\      "jwksUrl": "${{GOOGLE_JWKS_URL}}"
        \\    }}
        \\  }}
        \\}}
    , .{ data_dir, schema_file_path });
    defer allocator.free(config_content);

    const config_path = try writeConfigWithSchema(allocator, context.test_dir, "zyncbase-config.json", schema_file_path, config_content);
    defer allocator.free(config_path);

    var empty_env = std.process.Environ.Map.init(allocator);
    defer empty_env.deinit();

    // Server mode must still reject unresolved placeholders / invalid origins.
    var server_diag = Diagnostics.init(allocator);
    defer server_diag.deinit();
    try std.testing.expectError(
        error.InvalidAllowedOrigin,
        ConfigLoader.loadWithDiagnosticsMode(std.testing.io, &empty_env, allocator, config_path, .server, &server_diag),
    );

    // CLI mode accepts unresolved runtime placeholders, missing authorization file,
    // and leaves dataDir uncreated.
    var cli_diag = Diagnostics.init(allocator);
    defer cli_diag.deinit();
    var config = try ConfigLoader.loadWithDiagnosticsMode(std.testing.io, &empty_env, allocator, config_path, .cli, &cli_diag);
    defer config.deinit();
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(std.testing.io, data_dir, .{}));
}

test "config: cli mode still rejects structural errors and missing explicit schema" {
    const allocator = std.heap.smp_allocator;

    var context = try schema_helpers.TestContext.init(allocator, "config-cli-mode-errors");
    defer context.deinit();

    var empty_env = std.process.Environ.Map.init(allocator);
    defer empty_env.deinit();

    const cases = [_]struct {
        name: []const u8,
        content: []const u8,
        expected: anyerror,
    }{
        .{ .name = "bad-json.json", .content = "{not json", .expected = error.SyntaxError },
        .{ .name = "unknown-key.json", .content = "{\"bogus\": 1}", .expected = error.UnknownConfigKey },
        .{ .name = "missing-schema.json", .content = "{\"schema\": \"/nonexistent/schema.json\"}", .expected = error.SchemaFileNotFound },
        .{ .name = "bad-port.json", .content = "{\"server\": {\"port\": 70000}}", .expected = error.InvalidPort },
    };

    for (cases) |case| {
        const path = try std.fs.path.join(allocator, &.{ context.test_dir, case.name });
        defer allocator.free(path);
        try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = case.content });

        var diag = Diagnostics.init(allocator);
        defer diag.deinit();
        try std.testing.expectError(
            case.expected,
            ConfigLoader.loadWithDiagnosticsMode(std.testing.io, &empty_env, allocator, path, .cli, &diag),
        );
    }
}
