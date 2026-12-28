const std = @import("std");

const origin_policy = @import("../authentication/origin_policy.zig");
const diagnostics = @import("../diagnostics.zig");
const fs_utils = @import("../fs_utils.zig");
const json_read = @import("../json/read.zig");
const Config = @import("state.zig").Config;
const Synchronous = @import("state.zig").Synchronous;

const Allocator = std.mem.Allocator;
const Diagnostics = diagnostics.Diagnostics;

const root_keys = [_][]const u8{ "server", "authentication", "dataDir", "schema", "authorization", "migrations", "security", "logging", "performance", "storage" };
const server_keys = [_][]const u8{ "host", "port", "idleTimeoutSeconds", "tls" };
const tls_keys = [_][]const u8{ "certFile", "keyFile" };
const authentication_keys = [_][]const u8{ "jwt", "ticket", "service", "google", "anonymous", "session" };
const jwt_keys = [_][]const u8{ "secret", "algorithm", "issuer", "audience", "jwksUrl", "subjectClaim" };
const ticket_keys = [_][]const u8{ "secret", "ttlSeconds" };
const service_keys = [_][]const u8{"secret"};
const google_keys = [_][]const u8{ "clientId", "secret", "sessionTtlSeconds", "jwksUrl" };
const anonymous_keys = [_][]const u8{"enabled"};

const default_google_jwks_url = "https://www.googleapis.com/oauth2/v3/certs";
const default_google_session_ttl_seconds: u32 = 604_800; // 7 days
const min_google_session_ttl_seconds: u32 = 60; // > client 30s expiry buffer
const max_google_session_ttl_seconds: u32 = 2_592_000; // 30 days
const session_keys = [_][]const u8{ "tokenGracePeriodSeconds", "claims" };
const migrations_keys = [_][]const u8{ "dir", "snapshot" };
const security_keys = [_][]const u8{ "allowedOrigins", "allowLocalhost", "maxMessagesPerSecond", "maxConnections", "maxConnectionsPerSubject", "maxSubscriptions", "maxMessageSize", "maxQueryResponseSize", "violationThreshold", "statsToken" };
const logging_keys = [_][]const u8{ "level", "format" };
const performance_keys = [_][]const u8{ "messageBufferSize", "batchWrites", "batchSize", "batchTimeout", "presenceBatchTimeoutMs", "presenceBatchMaxUpdates", "statementCacheSize" };
const storage_keys = [_][]const u8{"synchronous"};

/// Built-in `$session` names; a claim mapped to one of them would be shadowed.
const builtin_session_names = [_][]const u8{ "userId", "externalId", "isService", "isAnonymous" };

pub const ConfigLoader = struct {
    pub const LoadMode = enum { server, cli };

    /// Loads and validates the config at `path` for server startup. On failure,
    /// logs what is wrong prefixed with `path` and returns the error.
    pub fn load(io: std.Io, environ: *const std.process.Environ.Map, allocator: Allocator, path: []const u8) !Config {
        return loadMode(io, environ, allocator, path, .server);
    }

    /// Loads and validates the config at `path` for offline CLI commands,
    /// skipping server-only runtime secret, origin, authorization-file, and
    /// data-directory creation checks.
    pub fn loadCli(io: std.Io, environ: *const std.process.Environ.Map, allocator: Allocator, path: []const u8) !Config {
        return loadMode(io, environ, allocator, path, .cli);
    }

    fn loadMode(
        io: std.Io,
        environ: *const std.process.Environ.Map,
        allocator: Allocator,
        path: []const u8,
        mode: LoadMode,
    ) !Config {
        var diag = Diagnostics.init(allocator);
        defer diag.deinit();
        return loadWithDiagnosticsMode(io, environ, allocator, path, mode, &diag) catch |err| {
            diag.logFor(path, err);
            return err;
        };
    }

    /// Like `load`, but records what is wrong in `diag` instead of logging it.
    pub fn loadWithDiagnostics(
        io: std.Io,
        environ: *const std.process.Environ.Map,
        allocator: Allocator,
        path: []const u8,
        diag: *Diagnostics,
    ) !Config {
        return loadWithDiagnosticsMode(io, environ, allocator, path, .server, diag);
    }

    /// Like `loadWithDiagnostics`, parameterized by `mode`.
    pub fn loadWithDiagnosticsMode(
        io: std.Io,
        environ: *const std.process.Environ.Map,
        allocator: Allocator,
        path: []const u8,
        mode: LoadMode,
        diag: *Diagnostics,
    ) !Config {
        const file_content = std.Io.Dir.cwd().readFileAlloc(
            io,
            path,
            allocator,
            .limited(10 * 1024 * 1024),
        ) catch |err| {
            if (err == error.FileNotFound) {
                std.log.info("Config file not found, using defaults", .{});
                return loadDefaults(allocator);
            }
            return diagnostics.fail(diag, err, "cannot read the file ({s})", .{@errorName(err)});
        };
        defer allocator.free(file_content);

        var parsed = try json_read.parseValue(allocator, file_content, diag);
        defer parsed.deinit();
        try substituteEnvVars(environ, parsed.arena.allocator(), &parsed.value);

        var config = try buildConfig(diag, allocator, parsed.value, mode);
        errdefer config.deinit();

        if (std.fs.path.dirname(path)) |config_dir| try resolvePaths(allocator, &config, config_dir);
        try validateConfig(io, diag, &config, mode);

        return config;
    }

    pub fn loadDefaults(allocator: Allocator) !Config {
        return Config{
            .server = .{
                .host = try allocator.dupe(u8, "0.0.0.0"),
            },
            .authentication = .{
                .jwt_algorithm = try allocator.dupe(u8, "HS256"),
                .jwt_subject_claim = try allocator.dupe(u8, "sub"),
            },
            .security = .{},
            .logging = .{},
            .performance = .{},
            .storage = .{},
            .data_dir = try allocator.dupe(u8, "./data"),
            .schema_file = try allocator.dupe(u8, "./schema.json"),
            .authorization_file = null,
            .allocator = allocator,
        };
    }

    /// Substitutes `${NAME}` in string values after parsing, so a value is used
    /// byte for byte: quotes and backslashes in it need no JSON escaping.
    fn substituteEnvVars(environ: *const std.process.Environ.Map, arena: Allocator, value: *std.json.Value) Allocator.Error!void {
        switch (value.*) {
            .string => |s| value.* = .{ .string = try substituteString(environ, arena, s) },
            .array => |*array| for (array.items) |*item| try substituteEnvVars(environ, arena, item),
            .object => |*object| {
                var it = object.iterator();
                while (it.next()) |entry| try substituteEnvVars(environ, arena, entry.value_ptr);
            },
            else => {},
        }
    }

    fn substituteString(environ: *const std.process.Environ.Map, allocator: Allocator, content: []const u8) Allocator.Error![]const u8 {
        if (std.mem.indexOf(u8, content, "${") == null) return content;
        var result: std.ArrayList(u8) = .empty;
        errdefer result.deinit(allocator);

        var i: usize = 0;
        while (i < content.len) {
            if (i + 2 < content.len and content[i] == '$' and content[i + 1] == '{') {
                const start = i + 2;
                var end = start;
                while (end < content.len and content[end] != '}') {
                    end += 1;
                }

                if (end < content.len) {
                    const var_name = content[start..end];

                    if (environ.get(var_name)) |value| {
                        try result.appendSlice(allocator, value);
                    } else {
                        try result.appendSlice(allocator, content[i .. end + 1]);
                    }

                    i = end + 1;
                    continue;
                }
            }

            try result.append(allocator, content[i]);
            i += 1;
        }

        return result.toOwnedSlice(allocator);
    }

    fn buildConfig(diag: *Diagnostics, allocator: Allocator, json: std.json.Value, mode: LoadMode) !Config {
        var config = Config{
            .server = .{
                .host = try allocator.dupe(u8, "0.0.0.0"),
            },
            .authentication = .{
                .jwt_algorithm = try allocator.dupe(u8, "HS256"),
                .jwt_subject_claim = try allocator.dupe(u8, "sub"),
            },
            .security = .{},
            .logging = .{},
            .performance = .{},
            .storage = .{},
            .data_dir = try allocator.dupe(u8, "./data"),
            .schema_file = try allocator.dupe(u8, "./schema.json"),
            .authorization_file = null,
            .allocator = allocator,
        };
        errdefer config.deinit();

        if (json != .object) return diagnostics.fail(diag, error.InvalidConfigFormat, "the root must be an object", .{});
        const obj = json.object;
        try json_read.rejectUnknownKeys(diag, error.UnknownConfigKey, &root_keys, obj);

        try parseServer(diag, allocator, &config, obj);
        try parseAuthentication(diag, allocator, &config, obj);
        try parseDataAndSchema(diag, allocator, &config, obj);
        try parseSecurity(diag, allocator, &config, obj, mode);
        try parseLogging(diag, &config, obj);
        try parsePerformance(diag, &config, obj);
        try parseStorage(diag, &config, obj);

        return config;
    }

    fn parseServer(diag: *Diagnostics, allocator: Allocator, config: *Config, obj: std.json.ObjectMap) !void {
        const server_obj = (try json_read.getObject(diag, obj, "server")) orelse return;
        try json_read.rejectUnknownKeys(diag, error.UnknownConfigKey, &server_keys, server_obj);
        const port_opt = try json_read.getInt(diag, server_obj, "port");
        if (port_opt) |port| {
            // 0 asks the OS for a free port; the server logs the one it bound.
            if (port < 0 or port > 65535) {
                return diagnostics.fail(diag, error.InvalidPort, "\"port\" must be between 0 and 65535, got {d}", .{port});
            }
            config.server.port = @intCast(port);
        }
        const idle_timeout_opt = try json_read.getInt(diag, server_obj, "idleTimeoutSeconds");
        if (idle_timeout_opt) |idle_timeout_seconds| {
            if (idle_timeout_seconds < 2 or idle_timeout_seconds > 239) {
                return diagnostics.fail(diag, error.InvalidIdleTimeout, "\"idleTimeoutSeconds\" must be between 2 and 239, got {d}", .{idle_timeout_seconds});
            }
            config.server.idle_timeout_seconds = @intCast(idle_timeout_seconds);
        }
        try json_read.replaceString(diag, allocator, &config.server.host, server_obj, "host");
        try parseTls(diag, allocator, config, server_obj);
    }

    fn parseTls(diag: *Diagnostics, allocator: Allocator, config: *Config, server_obj: std.json.ObjectMap) !void {
        if (server_obj.get("tls")) |v| {
            if (v == .null) return diagnostics.fail(diag, error.TypeMismatch, "\"tls\" must be an object, not null", .{});
        }
        const tls = (try json_read.getObject(diag, server_obj, "tls")) orelse return;
        try json_read.rejectUnknownKeys(diag, error.UnknownConfigKey, &tls_keys, tls);
        try json_read.setString(diag, allocator, &config.server.tls_cert_file, tls, "certFile");
        try json_read.setString(diag, allocator, &config.server.tls_key_file, tls, "keyFile");
        const cert = config.server.tls_cert_file orelse return missingTlsFile(diag);
        const key = config.server.tls_key_file orelse return missingTlsFile(diag);
        if (cert.len == 0 or key.len == 0 or
            std.mem.indexOfScalar(u8, cert, 0) != null or
            std.mem.indexOfScalar(u8, key, 0) != null)
        {
            return diagnostics.fail(diag, error.InvalidTlsConfig, "\"certFile\" and \"keyFile\" must be non-empty paths", .{});
        }
    }

    fn missingTlsFile(diag: *Diagnostics) error{InvalidTlsConfig} {
        return diagnostics.fail(diag, error.InvalidTlsConfig, "\"tls\" needs both \"certFile\" and \"keyFile\"", .{});
    }

    fn parseAuthentication(diag: *Diagnostics, allocator: Allocator, config: *Config, obj: std.json.ObjectMap) !void {
        const auth_obj = (try json_read.getObject(diag, obj, "authentication")) orelse return;
        try json_read.rejectUnknownKeys(diag, error.UnknownConfigKey, &authentication_keys, auth_obj);
        try parseAuthJwt(diag, allocator, &config.authentication, auth_obj);
        try parseAuthTicket(diag, allocator, &config.authentication, auth_obj);
        try parseAuthService(diag, allocator, &config.authentication, auth_obj);
        try parseAuthGoogle(diag, allocator, &config.authentication, auth_obj);
        try parseAuthAnonymous(diag, &config.authentication, auth_obj);
        try parseAuthSession(diag, allocator, &config.authentication, auth_obj);
    }

    fn parseAuthJwt(diag: *Diagnostics, allocator: Allocator, auth: *Config.AuthConfig, auth_obj: std.json.ObjectMap) !void {
        const jwt_obj = (try json_read.getObject(diag, auth_obj, "jwt")) orelse return;
        try json_read.rejectUnknownKeys(diag, error.UnknownConfigKey, &jwt_keys, jwt_obj);
        try json_read.setString(diag, allocator, &auth.jwt_secret, jwt_obj, "secret");
        try json_read.replaceString(diag, allocator, &auth.jwt_algorithm, jwt_obj, "algorithm");
        try json_read.setString(diag, allocator, &auth.jwt_issuer, jwt_obj, "issuer");
        try json_read.setString(diag, allocator, &auth.jwt_audience, jwt_obj, "audience");
        try json_read.setString(diag, allocator, &auth.jwt_jwks_url, jwt_obj, "jwksUrl");
        try json_read.replaceString(diag, allocator, &auth.jwt_subject_claim, jwt_obj, "subjectClaim");
    }

    fn parseAuthTicket(diag: *Diagnostics, allocator: Allocator, auth: *Config.AuthConfig, auth_obj: std.json.ObjectMap) !void {
        const ticket_obj = (try json_read.getObject(diag, auth_obj, "ticket")) orelse return;
        try json_read.rejectUnknownKeys(diag, error.UnknownConfigKey, &ticket_keys, ticket_obj);
        try json_read.setString(diag, allocator, &auth.ticket_secret, ticket_obj, "secret");
        try json_read.setInt(diag, u32, &auth.ticket_ttl_seconds, ticket_obj, "ttlSeconds");
    }

    fn parseAuthService(diag: *Diagnostics, allocator: Allocator, auth: *Config.AuthConfig, auth_obj: std.json.ObjectMap) !void {
        const service_obj = (try json_read.getObject(diag, auth_obj, "service")) orelse return;
        try json_read.rejectUnknownKeys(diag, error.UnknownConfigKey, &service_keys, service_obj);
        try json_read.setString(diag, allocator, &auth.service_secret, service_obj, "secret");
    }

    fn parseAuthGoogle(diag: *Diagnostics, allocator: Allocator, auth: *Config.AuthConfig, auth_obj: std.json.ObjectMap) !void {
        const google_obj = (try json_read.getObject(diag, auth_obj, "google")) orelse return;
        try json_read.rejectUnknownKeys(diag, error.UnknownConfigKey, &google_keys, google_obj);

        const client_id_raw = (try json_read.getString(diag, google_obj, "clientId")) orelse
            return diagnostics.fail(diag, error.InvalidGoogleConfig, "authentication.google.clientId is required", .{});
        const secret_raw = (try json_read.getString(diag, google_obj, "secret")) orelse
            return diagnostics.fail(diag, error.InvalidGoogleConfig, "authentication.google.secret is required", .{});
        const jwks_url_raw = (try json_read.getString(diag, google_obj, "jwksUrl")) orelse default_google_jwks_url;

        var session_ttl_seconds: u32 = default_google_session_ttl_seconds;
        try json_read.setInt(diag, u32, &session_ttl_seconds, google_obj, "sessionTtlSeconds");

        const client_id = try allocator.dupe(u8, client_id_raw);
        errdefer allocator.free(client_id);
        const secret = try allocator.dupe(u8, secret_raw);
        errdefer allocator.free(secret);
        const jwks_url = try allocator.dupe(u8, jwks_url_raw);
        errdefer allocator.free(jwks_url);

        auth.google = .{
            .client_id = client_id,
            .secret = secret,
            .session_ttl_seconds = session_ttl_seconds,
            .jwks_url = jwks_url,
        };
    }

    fn parseAuthAnonymous(diag: *Diagnostics, auth: *Config.AuthConfig, auth_obj: std.json.ObjectMap) !void {
        const anon_obj = (try json_read.getObject(diag, auth_obj, "anonymous")) orelse return;
        try json_read.rejectUnknownKeys(diag, error.UnknownConfigKey, &anonymous_keys, anon_obj);
        try json_read.setBool(diag, &auth.anonymous_enabled, anon_obj, "enabled");
    }

    fn parseAuthSession(diag: *Diagnostics, allocator: Allocator, auth: *Config.AuthConfig, auth_obj: std.json.ObjectMap) !void {
        const session_obj = (try json_read.getObject(diag, auth_obj, "session")) orelse return;
        try json_read.rejectUnknownKeys(diag, error.UnknownConfigKey, &session_keys, session_obj);
        try json_read.setInt(diag, u32, &auth.session.token_grace_period_seconds, session_obj, "tokenGracePeriodSeconds");
        const claims_obj = (try json_read.getObject(diag, session_obj, "claims")) orelse return;
        var it = claims_obj.iterator();
        while (it.next()) |entry| {
            if (entry.value_ptr.* != .string) continue;
            const name = entry.value_ptr.*.string;
            for (builtin_session_names) |builtin| {
                if (std.mem.eql(u8, name, builtin)) {
                    return diagnostics.fail(diag, error.ReservedSessionClaim, "claim \"{s}\" cannot map to the built-in \"$session.{s}\"", .{ entry.key_ptr.*, name });
                }
            }
            const jwt_claim = try allocator.dupe(u8, entry.key_ptr.*);
            errdefer allocator.free(jwt_claim);
            const session_var = try allocator.dupe(u8, name);
            errdefer allocator.free(session_var);
            try auth.session.claims.put(allocator, jwt_claim, session_var);
        }
    }

    fn parseDataAndSchema(diag: *Diagnostics, allocator: Allocator, config: *Config, obj: std.json.ObjectMap) !void {
        try json_read.replaceString(diag, allocator, &config.data_dir, obj, "dataDir");

        if (obj.get("schema")) |schema_val| {
            switch (schema_val) {
                .string => |s| {
                    const new_schema_file = try allocator.dupe(u8, s);
                    allocator.free(config.schema_file);
                    config.schema_file = new_schema_file;
                    config.schema_file_explicit = true;
                },
                .object => |schema_obj| {
                    _ = schema_obj;
                    config.schema_content = try std.json.Stringify.valueAlloc(allocator, schema_val, .{});
                },
                else => {},
            }
        }

        try json_read.setString(diag, allocator, &config.authorization_file, obj, "authorization");

        if (try json_read.getObject(diag, obj, "migrations")) |migrations_obj| {
            try json_read.rejectUnknownKeys(diag, error.UnknownConfigKey, &migrations_keys, migrations_obj);
            try json_read.setString(diag, allocator, &config.migrations.dir, migrations_obj, "dir");
            try json_read.setBool(diag, &config.migrations.snapshot, migrations_obj, "snapshot");
        }
    }

    fn parseSecurity(diag: *Diagnostics, allocator: Allocator, config: *Config, obj: std.json.ObjectMap, mode: LoadMode) !void {
        const security_obj = (try json_read.getObject(diag, obj, "security")) orelse return;
        try json_read.rejectUnknownKeys(diag, error.UnknownConfigKey, &security_keys, security_obj);

        const origins_opt = try json_read.getArray(diag, security_obj, "allowedOrigins");
        if (origins_opt) |origins| {
            var origin_list: std.ArrayList([]const u8) = .empty;
            errdefer {
                for (origin_list.items) |origin| {
                    allocator.free(origin);
                }
                origin_list.deinit(allocator);
            }
            for (origins.items) |origin| {
                if (origin != .string) {
                    return diagnostics.fail(diag, error.InvalidAllowedOrigin, "\"allowedOrigins\" entries must be strings", .{});
                }
                if (mode == .server and !origin_policy.isValidOrigin(origin.string)) {
                    return diagnostics.fail(diag, error.InvalidAllowedOrigin, "invalid origin \"{s}\"; use an origin like \"https://app.example.com\" or \"https://*.example.com\"", .{origin.string});
                }
                // Lowercase once here so matching is a plain comparison.
                const lowered = try std.ascii.allocLowerString(allocator, origin.string);
                errdefer allocator.free(lowered);
                try origin_list.append(allocator, lowered);
            }
            config.security.allowed_origins = try origin_list.toOwnedSlice(allocator);
        }

        try json_read.setBool(diag, &config.security.allow_localhost, security_obj, "allowLocalhost");
        try json_read.setInt(diag, u32, &config.security.max_messages_per_second, security_obj, "maxMessagesPerSecond");
        try json_read.setInt(diag, u32, &config.security.max_connections, security_obj, "maxConnections");
        try json_read.setInt(diag, u32, &config.security.max_connections_per_subject, security_obj, "maxConnectionsPerSubject");
        try json_read.setInt(diag, usize, &config.security.max_subscriptions, security_obj, "maxSubscriptions");
        try json_read.setInt(diag, usize, &config.security.max_message_size, security_obj, "maxMessageSize");
        try json_read.setInt(diag, usize, &config.security.max_query_response_size, security_obj, "maxQueryResponseSize");
        try json_read.setInt(diag, u32, &config.security.violation_threshold, security_obj, "violationThreshold");
        try json_read.setString(diag, allocator, &config.security.stats_token, security_obj, "statsToken");
    }

    fn parseLogging(diag: *Diagnostics, config: *Config, obj: std.json.ObjectMap) !void {
        const logging_obj = (try json_read.getObject(diag, obj, "logging")) orelse return;
        try json_read.rejectUnknownKeys(diag, error.UnknownConfigKey, &logging_keys, logging_obj);

        const level_opt = try json_read.getString(diag, logging_obj, "level");
        if (level_opt) |level| {
            config.logging.level = std.meta.stringToEnum(Config.LoggingConfig.LogLevel, level) orelse
                return diagnostics.fail(diag, error.InvalidLogLevel, "unknown log level \"{s}\"; use debug, info, warn, or error", .{level});
        }

        const format_opt = try json_read.getString(diag, logging_obj, "format");
        if (format_opt) |format| {
            config.logging.format = std.meta.stringToEnum(Config.LoggingConfig.LogFormat, format) orelse
                return diagnostics.fail(diag, error.InvalidLogFormat, "unknown log format \"{s}\"; use json or text", .{format});
        }
    }

    fn parsePerformance(diag: *Diagnostics, config: *Config, obj: std.json.ObjectMap) !void {
        const perf_obj = (try json_read.getObject(diag, obj, "performance")) orelse return;
        try json_read.rejectUnknownKeys(diag, error.UnknownConfigKey, &performance_keys, perf_obj);

        try json_read.setInt(diag, usize, &config.performance.message_buffer_size, perf_obj, "messageBufferSize");
        try json_read.setBool(diag, &config.performance.batch_writes, perf_obj, "batchWrites");
        try json_read.setInt(diag, usize, &config.performance.batch_size, perf_obj, "batchSize");
        try json_read.setInt(diag, u32, &config.performance.batch_timeout, perf_obj, "batchTimeout");
        try json_read.setInt(diag, u32, &config.performance.presence_batch_timeout, perf_obj, "presenceBatchTimeoutMs");
        try json_read.setInt(diag, usize, &config.performance.presence_batch_max_updates, perf_obj, "presenceBatchMaxUpdates");
        try json_read.setInt(diag, usize, &config.performance.statement_cache_size, perf_obj, "statementCacheSize");
    }

    fn parseStorage(diag: *Diagnostics, config: *Config, obj: std.json.ObjectMap) !void {
        const storage_obj = (try json_read.getObject(diag, obj, "storage")) orelse return;
        try json_read.rejectUnknownKeys(diag, error.UnknownConfigKey, &storage_keys, storage_obj);

        const sync_opt = try json_read.getString(diag, storage_obj, "synchronous");
        if (sync_opt) |sync| {
            config.storage.synchronous = std.meta.stringToEnum(Synchronous, sync) orelse
                return diagnostics.fail(diag, error.InvalidSynchronousMode, "unknown \"synchronous\" mode \"{s}\"; use full or normal", .{sync});
        }
    }

    /// Relative paths, including the defaults, resolve against the config
    /// file's directory, so a config means the same from any working directory.
    fn resolvePaths(allocator: Allocator, config: *Config, config_dir: []const u8) !void {
        try resolvePath(allocator, config_dir, &config.data_dir);
        try resolvePath(allocator, config_dir, &config.schema_file);
        if (config.authorization_file) |*file| try resolvePath(allocator, config_dir, file);
        if (config.server.tls_cert_file) |*file| try resolvePath(allocator, config_dir, file);
        if (config.server.tls_key_file) |*file| try resolvePath(allocator, config_dir, file);
        if (config.migrations.dir) |*dir| {
            try resolvePath(allocator, config_dir, dir);
        } else if (config.schema_content != null) {
            // A schema file already carries its directory; an inline schema has none.
            config.migrations.dir = try std.fs.path.resolve(allocator, &.{ config_dir, "migrations" });
        }
    }

    /// Empty paths stay empty so validation still reports them.
    fn resolvePath(allocator: Allocator, config_dir: []const u8, path: *[]const u8) !void {
        if (path.len == 0 or std.fs.path.isAbsolute(path.*)) return;
        const resolved = try std.fs.path.resolve(allocator, &.{ config_dir, path.* });
        allocator.free(path.*);
        path.* = resolved;
    }

    fn validateConfig(io: std.Io, diag: *Diagnostics, config: *Config, mode: LoadMode) !void {
        if (config.schema_content == null) {
            if (config.schema_file.len == 0) {
                return diagnostics.fail(diag, error.InvalidSchemaFile, "\"schema\" must not be empty", .{});
            }

            std.Io.Dir.cwd().access(io, config.schema_file, .{}) catch |err| {
                if (err != error.FileNotFound) {
                    return diagnostics.fail(diag, err, "cannot read schema file \"{s}\" ({s})", .{ config.schema_file, @errorName(err) });
                }
                if (config.schema_file_explicit) {
                    return diagnostics.fail(diag, error.SchemaFileNotFound, "schema file \"{s}\" not found", .{config.schema_file});
                }
                std.log.info("Schema file not found, using implicit users-only schema", .{});
            };
        }

        try requirePositive(diag, config.performance.message_buffer_size, error.InvalidBufferSize, "messageBufferSize");
        try requirePositive(diag, config.performance.batch_size, error.InvalidBatchSize, "batchSize");
        try requirePositive(diag, config.performance.statement_cache_size, error.InvalidStatementCacheSize, "statementCacheSize");
        try requirePositive(diag, config.security.max_message_size, error.InvalidMaxMessageSize, "maxMessageSize");
        try requirePositive(diag, config.security.max_query_response_size, error.InvalidMaxQueryResponseSize, "maxQueryResponseSize");
        try requirePositive(diag, config.security.max_subscriptions, error.InvalidMaxSubscriptions, "maxSubscriptions");
        // A zero TTL makes every ticket expire on issue, so no upgrade can succeed.
        try requirePositive(diag, config.authentication.ticket_ttl_seconds, error.InvalidTicketTtl, "ttlSeconds");

        if (mode == .server) {
            if (config.authorization_file) |auth_file| {
                std.Io.Dir.cwd().access(io, auth_file, .{}) catch |err| {
                    if (err == error.FileNotFound) {
                        return diagnostics.fail(diag, error.AuthRulesFileNotFound, "authorization file \"{s}\" not found", .{auth_file});
                    }
                    return diagnostics.fail(diag, error.AuthRulesFileNotFound, "cannot read authorization file \"{s}\" ({s})", .{ auth_file, @errorName(err) });
                };
            }

            if (config.security.stats_token) |token| {
                if (token.len == 0) {
                    return diagnostics.fail(diag, error.InvalidStatsToken, "statsToken must not be empty", .{});
                }
                // Env substitution leaves `${NAME}` intact when the variable is
                // missing; a credential must never silently become the placeholder.
                // `${` is rejected outright (documented) so a literal sequence in a
                // token is an explicit misconfiguration, not an ambiguous case.
                if (std.mem.indexOf(u8, token, "${") != null) {
                    return diagnostics.fail(diag, error.InvalidStatsToken, "statsToken contains an unresolved environment variable placeholder", .{});
                }
            }

            // RFC 7518 §3.2: an HMAC key must be at least as long as the hash output.
            if (config.authentication.jwt_secret) |secret| {
                const min_len = hmacMinKeyLen(config.authentication.jwt_algorithm);
                if (secret.len < min_len) {
                    return diagnostics.fail(diag, error.JwtSecretTooShort, "authentication.jwt.secret must be at least {d} bytes for {s}", .{ min_len, config.authentication.jwt_algorithm });
                }
            }
            if (config.authentication.jwt_jwks_url) |url| {
                try validateJwksUrl(diag, url, "authentication.jwt.jwksUrl");
            }

            // Tickets are signed with HMAC-SHA256.
            if (config.authentication.ticket_secret) |secret| {
                if (secret.len < 32) {
                    return diagnostics.fail(diag, error.TicketSecretTooShort, "authentication.ticket.secret must be at least 32 bytes", .{});
                }
            }

            // Service tokens are HS256.
            if (config.authentication.service_secret) |secret| {
                if (secret.len < 32) {
                    return diagnostics.fail(diag, error.ServiceSecretTooShort, "authentication.service.secret must be at least 32 bytes", .{});
                }
                // Whoever holds the user-token secret could otherwise sign service
                // tokens, e.g. an HMAC identity provider.
                if (config.authentication.jwt_secret) |jwt_secret| {
                    if (std.mem.eql(u8, secret, jwt_secret)) {
                        return diagnostics.fail(diag, error.ServiceSecretMatchesJwtSecret, "authentication.service.secret must differ from authentication.jwt.secret", .{});
                    }
                }
            }

            if (config.authentication.google) |google| {
                if (google.client_id.len == 0 or std.mem.indexOf(u8, google.client_id, "${") != null) {
                    return diagnostics.fail(diag, error.InvalidGoogleConfig, "authentication.google.clientId must be non-empty and contain no unresolved placeholder", .{});
                }
                if (google.jwks_url.len == 0 or std.mem.indexOf(u8, google.jwks_url, "${") != null) {
                    return diagnostics.fail(diag, error.InvalidGoogleConfig, "authentication.google.jwksUrl must be non-empty and contain no unresolved placeholder", .{});
                }
                try validateJwksUrl(diag, google.jwks_url, "authentication.google.jwksUrl");
                if (google.secret.len == 0 or std.mem.indexOf(u8, google.secret, "${") != null) {
                    return diagnostics.fail(diag, error.InvalidGoogleConfig, "authentication.google.secret must be non-empty and contain no unresolved placeholder", .{});
                }
                if (google.secret.len < 32) {
                    return diagnostics.fail(diag, error.GoogleSecretTooShort, "authentication.google.secret must be at least 32 bytes", .{});
                }
                if (config.authentication.service_secret) |service_secret| {
                    if (std.mem.eql(u8, google.secret, service_secret)) {
                        return diagnostics.fail(diag, error.GoogleSecretMatchesServiceSecret, "authentication.google.secret must differ from authentication.service.secret", .{});
                    }
                }
                if (config.authentication.jwt_secret) |jwt_secret| {
                    if (std.mem.eql(u8, google.secret, jwt_secret)) {
                        return diagnostics.fail(diag, error.GoogleSecretMatchesJwtSecret, "authentication.google.secret must differ from authentication.jwt.secret", .{});
                    }
                }
                if (google.session_ttl_seconds < min_google_session_ttl_seconds or google.session_ttl_seconds > max_google_session_ttl_seconds) {
                    return diagnostics.fail(diag, error.InvalidGoogleSessionTtl, "authentication.google.sessionTtlSeconds must be between {d} and {d}", .{ min_google_session_ttl_seconds, max_google_session_ttl_seconds });
                }
            }

            // Last, so an invalid config leaves nothing behind on disk.
            fs_utils.createDirPathBounded(io, config.data_dir) catch |err| {
                return diagnostics.fail(diag, error.InvalidDataDir, "cannot create data directory \"{s}\" ({s})", .{ config.data_dir, @errorName(err) });
            };
        }
    }

    fn requirePositive(diag: *Diagnostics, value: anytype, err: anytype, key: []const u8) @TypeOf(err)!void {
        if (value == 0) return diagnostics.fail(diag, err, "\"{s}\" must be greater than 0", .{key});
    }

    fn hmacMinKeyLen(algorithm: []const u8) usize {
        if (std.mem.eql(u8, algorithm, "HS384")) return 48;
        if (std.mem.eql(u8, algorithm, "HS512")) return 64;
        return 32;
    }

    fn validateJwksUrl(diag: *Diagnostics, url: []const u8, key: []const u8) !void {
        const uri = std.Uri.parse(url) catch {
            return diagnostics.fail(diag, error.InvalidJwksUrl, "{s} must be a valid HTTP(S) URL", .{key});
        };
        const is_https = std.ascii.eqlIgnoreCase(uri.scheme, "https");
        if (!is_https and !(std.ascii.eqlIgnoreCase(uri.scheme, "http") and isLoopbackJwksHost(uri))) {
            return diagnostics.fail(diag, error.InvalidJwksUrl, "{s} must use https (http is allowed only for loopback hosts)", .{key});
        }
    }

    fn isLoopbackJwksHost(uri: std.Uri) bool {
        const host = uri.host orelse return false;
        var buf: [std.Io.net.HostName.max_len]u8 = undefined;
        const raw = host.toRaw(&buf) catch return false;
        return std.ascii.eqlIgnoreCase(raw, "localhost") or
            std.ascii.eqlIgnoreCase(raw, "127.0.0.1") or
            std.ascii.eqlIgnoreCase(raw, "[::1]");
    }
};
