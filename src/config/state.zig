const std = @import("std");

const Allocator = std.mem.Allocator;

pub const Synchronous = enum { full, normal };

pub const Config = struct {
    server: ServerConfig,
    authentication: AuthConfig,
    security: SecurityConfig,
    logging: LoggingConfig,
    performance: PerformanceConfig,
    storage: StorageConfig,
    data_dir: []const u8,
    schema_file: []const u8,
    /// True when the config names `schema_file`; a missing file is then an
    /// error instead of the implicit users-only schema.
    schema_file_explicit: bool = false,
    schema_content: ?[]const u8 = null,
    authorization_file: ?[]const u8,
    migrations: MigrationsConfig = .{},
    allocator: Allocator,

    pub const MigrationsConfig = struct {
        /// Migration folders. `null` resolves to `<schema file dir>/migrations`
        /// (or `./migrations` for an inline schema); see `migrationsDir`.
        dir: ?[]const u8 = null,
        /// Write a verified pre-migration snapshot before a developer migration runs.
        snapshot: bool = true,
    };

    /// The configured migrations directory, or the default next to the schema file.
    /// Caller owns the result.
    pub fn migrationsDir(self: *const Config, allocator: Allocator) ![]u8 {
        if (self.migrations.dir) |dir| return allocator.dupe(u8, dir);
        if (self.schema_content != null) return allocator.dupe(u8, "./migrations");
        const schema_dir = std.fs.path.dirname(self.schema_file) orelse ".";
        return std.fs.path.join(allocator, &.{ schema_dir, "migrations" });
    }

    const ServerConfig = struct {
        port: u16 = 3000,
        host: []const u8 = "0.0.0.0",
        idle_timeout_seconds: u16 = 15,
        tls_cert_file: ?[]const u8 = null,
        tls_key_file: ?[]const u8 = null,
    };

    pub const AuthConfig = struct {
        jwt_secret: ?[]const u8 = null,
        jwt_algorithm: []const u8,
        jwt_issuer: ?[]const u8 = null,
        jwt_audience: ?[]const u8 = null,
        jwt_jwks_url: ?[]const u8 = null,
        jwt_subject_claim: []const u8,
        ticket_secret: ?[]const u8 = null,
        ticket_ttl_seconds: u32 = 60,
        /// Verifies backend-signed service tokens; null disables them.
        service_secret: ?[]const u8 = null,
        /// Built-in Google OIDC login exchange; null disables `/auth/google`.
        google: ?GoogleConfig = null,
        anonymous_enabled: bool = false,
        session: SessionConfig = .{},

        pub const GoogleConfig = struct {
            client_id: []const u8,
            secret: []const u8,
            session_ttl_seconds: u32 = 604_800,
            jwks_url: []const u8,
        };

        const SessionConfig = struct {
            claims: std.StringHashMapUnmanaged([]const u8) = .{},
            token_grace_period_seconds: u32 = 30,
        };
    };

    pub const SecurityConfig = struct {
        allowed_origins: []const []const u8 = &.{},
        allow_localhost: bool = true,
        max_messages_per_second: u32 = 100,
        max_connections: u32 = 100_000,
        /// Maximum simultaneous connections per authenticated subject; 0 disables.
        max_connections_per_subject: u32 = 0,
        /// Store subscriptions across all connections.
        max_subscriptions: usize = 1_000_000,
        violation_threshold: u32 = 10,
        max_message_size: usize = 1024 * 1024, // 1MB
        max_query_response_size: usize = 8 * 1024 * 1024, // 8MB
        /// Bearer token required by GET /stats and GET /metrics; both return 404 when null.
        stats_token: ?[]const u8 = null,
    };

    pub const LoggingConfig = struct {
        level: LogLevel = .info,
        format: LogFormat = .json,

        pub const LogLevel = enum {
            debug,
            info,
            warn,
            @"error",
        };

        pub const LogFormat = enum {
            json,
            text,
        };
    };

    pub const PerformanceConfig = struct {
        message_buffer_size: usize = 1000,
        batch_writes: bool = true,
        batch_size: usize = 500,
        batch_timeout: u32 = 8,
        /// Max age of a pending presence broadcast before it is flushed (ms).
        /// `0` flushes after every processed presence op.
        presence_batch_timeout: u32 = 8,
        /// Max pending presence updates per broadcast. `0` disables the cap;
        /// the age window still applies.
        presence_batch_max_updates: usize = 512,
        statement_cache_size: usize = 100,
    };

    pub const StorageConfig = struct {
        /// `full` fsyncs each write batch; `normal` trades power-loss
        /// durability for throughput.
        synchronous: Synchronous = .full,
    };

    pub fn deinit(self: *Config) void {
        if (self.authentication.jwt_secret) |secret| {
            self.allocator.free(secret);
        }
        self.allocator.free(self.authentication.jwt_algorithm);
        if (self.authentication.jwt_issuer) |issuer| {
            self.allocator.free(issuer);
        }
        if (self.authentication.jwt_audience) |audience| {
            self.allocator.free(audience);
        }
        if (self.authentication.jwt_jwks_url) |jwks_url| {
            self.allocator.free(jwks_url);
        }
        self.allocator.free(self.authentication.jwt_subject_claim);
        if (self.authentication.ticket_secret) |secret| {
            self.allocator.free(secret);
        }
        if (self.authentication.service_secret) |secret| {
            self.allocator.free(secret);
        }
        if (self.authentication.google) |google| {
            self.allocator.free(google.client_id);
            self.allocator.free(google.secret);
            self.allocator.free(google.jwks_url);
        }
        {
            var it = self.authentication.session.claims.iterator();
            while (it.next()) |entry| {
                self.allocator.free(entry.key_ptr.*);
                self.allocator.free(entry.value_ptr.*);
            }
            self.authentication.session.claims.deinit(self.allocator);
        }
        for (self.security.allowed_origins) |origin| {
            self.allocator.free(origin);
        }
        self.allocator.free(self.security.allowed_origins);
        if (self.security.stats_token) |token| {
            self.allocator.free(token);
        }
        self.allocator.free(self.server.host);
        if (self.server.tls_cert_file) |file| self.allocator.free(file);
        if (self.server.tls_key_file) |file| self.allocator.free(file);
        self.allocator.free(self.data_dir);
        self.allocator.free(self.schema_file);
        if (self.schema_content) |content| {
            self.allocator.free(content);
        }
        if (self.authorization_file) |file| {
            self.allocator.free(file);
        }
        if (self.migrations.dir) |dir| self.allocator.free(dir);
    }
};
