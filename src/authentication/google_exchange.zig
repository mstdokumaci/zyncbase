const std = @import("std");

const json_write = @import("../json/write.zig");
const uws = @import("../uwebsockets_wrapper.zig");
const base64_utils = @import("base64_utils.zig");
const jwt_validator = @import("jwt_validator.zig");
const subjects = @import("subject.zig");
const OriginPolicy = @import("origin_policy.zig").OriginPolicy;

const Allocator = std.mem.Allocator;
const c = uws.c;
const originHeader = uws.originHeader;
const Jwks = jwt_validator.Jwks;
const VerifiedGoogleIdentity = jwt_validator.VerifiedGoogleIdentity;

const google_jwt_header = "{\"alg\":\"HS256\",\"typ\":\"JWT\",\"kid\":\"" ++ jwt_validator.google_kid ++ "\"}";

/// Largest accepted `/auth/google` request body.
pub const max_google_body_bytes: usize = 8 * 1024;

pub const MintedSession = struct {
    token: []u8,
    expires_at: i64,

    pub fn deinit(self: *MintedSession, allocator: Allocator) void {
        allocator.free(self.token);
    }
};

pub const GoogleExchange = struct {
    io: std.Io,
    allocator: Allocator,
    client_id: []u8,
    /// Full signing secret slice (never truncated to 32 bytes).
    secret: []u8,
    session_ttl_seconds: u32,
    jwks: *Jwks,
    ssl: bool,
    origin_policy: *const OriginPolicy,

    pub fn init(
        io: std.Io,
        allocator: Allocator,
        client_id: []const u8,
        secret: []const u8,
        session_ttl_seconds: u32,
        jwks: *Jwks,
        ssl: bool,
        origin_policy: *const OriginPolicy,
    ) !*GoogleExchange {
        if (secret.len < 32) return error.GoogleSecretTooShort;

        const self = try allocator.create(GoogleExchange);
        errdefer allocator.destroy(self);

        const client_id_dup = try allocator.dupe(u8, client_id);
        errdefer allocator.free(client_id_dup);

        const secret_dup = try allocator.dupe(u8, secret);
        errdefer allocator.free(secret_dup);

        self.* = .{
            .io = io,
            .allocator = allocator,
            .client_id = client_id_dup,
            .secret = secret_dup,
            .session_ttl_seconds = session_ttl_seconds,
            .jwks = jwks,
            .ssl = ssl,
            .origin_policy = origin_policy,
        };
        return self;
    }

    pub fn deinit(self: *GoogleExchange) void {
        self.allocator.free(self.client_id);
        self.allocator.free(self.secret);
        self.allocator.destroy(self);
    }

    /// Mints an HS256 Google session JWT with `kid: "zyncbase-google"`.
    pub fn mintSessionToken(
        self: *const GoogleExchange,
        allocator: Allocator,
        identity: VerifiedGoogleIdentity,
    ) !MintedSession {
        const now = std.Io.Clock.real.now(self.io).toSeconds();
        const expires_at = now + @as(i64, self.session_ttl_seconds);

        const header_b64 = try base64_utils.urlEncodeAlloc(allocator, google_jwt_header);
        defer allocator.free(header_b64);

        var payload_buf = std.ArrayList(u8).empty;
        defer payload_buf.deinit(allocator);
        var w = json_write.Writer{ .buf = &payload_buf, .allocator = allocator };

        const prefixed_sub = try std.fmt.allocPrint(allocator, "{s}{s}", .{ subjects.google_prefix, identity.sub });
        defer allocator.free(prefixed_sub);

        try w.beginObject();
        try w.field("sub", prefixed_sub);
        try w.intField("iat", now);
        try w.intField("exp", expires_at);
        if (identity.email) |email| try w.field("email", email);
        if (identity.hd) |hd| try w.field("hd", hd);
        if (identity.name) |name| try w.field("name", name);
        if (identity.picture) |picture| try w.field("picture", picture);
        try w.endObject();

        const payload_b64 = try base64_utils.urlEncodeAlloc(allocator, payload_buf.items);
        defer allocator.free(payload_b64);

        const unsigned = try std.fmt.allocPrint(allocator, "{s}.{s}", .{ header_b64, payload_b64 });
        defer allocator.free(unsigned);

        var sig_bytes: [32]u8 = undefined;
        std.crypto.auth.hmac.sha2.HmacSha256.create(&sig_bytes, unsigned, self.secret);

        var sig_b64_buf: [48]u8 = undefined;
        const sig_b64_len = std.base64.url_safe_no_pad.Encoder.calcSize(sig_bytes.len);
        const sig_b64 = sig_b64_buf[0..sig_b64_len];
        _ = std.base64.url_safe_no_pad.Encoder.encode(sig_b64, &sig_bytes);

        const token = try std.fmt.allocPrint(allocator, "{s}.{s}", .{ unsigned, sig_b64 });
        return .{ .token = token, .expires_at = expires_at };
    }

    /// Verifies a Google `id_token` JSON request body and builds the response JSON.
    pub fn exchangeRequestBody(self: *const GoogleExchange, allocator: Allocator, body: []const u8) ![]u8 {
        const id_token = (try extractIdToken(allocator, body)) orelse return error.InvalidMessage;
        defer allocator.free(id_token);

        var identity = try jwt_validator.verifyGoogleIdToken(
            self.io,
            allocator,
            self.jwks,
            self.client_id,
            id_token,
        );
        defer identity.deinit(allocator);

        var session = try self.mintSessionToken(allocator, identity);
        defer session.deinit(allocator);

        return try formatExchangeResponse(allocator, session, identity);
    }

    pub fn handlePostGoogleComplete(self: *GoogleExchange, ctx: *RequestContext) !void {
        const allocator = ctx.allocator;
        const response_body = try self.exchangeRequestBody(allocator, ctx.body.items);
        defer allocator.free(response_body);

        const ssl_val: c_int = if (ctx.ssl) 1 else 0;
        c.uws_res_write_status(ssl_val, ctx.res, "200 OK", "200 OK".len);
        writeCorsHeaders(ssl_val, ctx.res, ctx.origin);
        c.uws_res_write_header(ssl_val, ctx.res, "Content-Type", "Content-Type".len, "application/json", "application/json".len);
        c.uws_res_write_header(ssl_val, ctx.res, "Cache-Control", "Cache-Control".len, "no-store", "no-store".len);
        c.uws_res_end(ssl_val, ctx.res, response_body.ptr, response_body.len, 0);
    }
};

fn formatExchangeResponse(
    allocator: Allocator,
    session: MintedSession,
    identity: VerifiedGoogleIdentity,
) ![]u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);
    var w = json_write.Writer{ .buf = &out, .allocator = allocator };

    const external_id = try std.fmt.allocPrint(allocator, "{s}{s}", .{ subjects.google_prefix, identity.sub });
    defer allocator.free(external_id);

    try w.beginObject();
    try w.field("token", session.token);
    try w.intField("expiresAt", session.expires_at);
    try w.beginObjectField("user");
    try w.field("externalId", external_id);
    if (identity.email) |email| try w.field("email", email);
    if (identity.name) |name| try w.field("name", name);
    if (identity.picture) |picture| try w.field("picture", picture);
    if (identity.hd) |hd| try w.field("hd", hd);
    try w.endObject();
    try w.endObject();

    return out.toOwnedSlice(allocator);
}

fn extractIdToken(allocator: Allocator, json_body: []const u8) !?[]u8 {
    const GoogleRequest = struct {
        idToken: ?[]const u8 = null,
    };
    const parsed = std.json.parseFromSlice(GoogleRequest, allocator, json_body, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer parsed.deinit();
    const id_token = parsed.value.idToken orelse return null;
    if (std.mem.trim(u8, id_token, " \t\r\n").len == 0) return null;
    return try allocator.dupe(u8, id_token);
}

pub const RequestContext = struct {
    allocator: Allocator,
    exchange: *GoogleExchange,
    res: *c.uws_res_t,
    ssl: bool,
    body: std.ArrayList(u8),
    origin: ?[]const u8 = null,
    failure: ?anyerror = null,
};

fn destroyRequestContext(ctx: *RequestContext) void {
    ctx.body.deinit(ctx.allocator);
    if (ctx.origin) |origin| ctx.allocator.free(origin);
    ctx.allocator.destroy(ctx);
}

fn writeCorsHeaders(ssl: c_int, res: *c.uws_res_t, origin: ?[]const u8) void {
    const value = origin orelse return;
    c.uws_res_write_header(ssl, res, "Access-Control-Allow-Origin", "Access-Control-Allow-Origin".len, value.ptr, value.len);
    c.uws_res_write_header(ssl, res, "Vary", "Vary".len, "Origin", "Origin".len);
}

fn sendForbiddenOrigin(ssl: c_int, res: *c.uws_res_t) void {
    c.uws_res_write_status(ssl, res, "403 Forbidden", "403 Forbidden".len);
    c.uws_res_write_header(ssl, res, "Content-Type", "Content-Type".len, "application/json", "application/json".len);
    const body = "{\"code\":\"PERMISSION_DENIED\",\"message\":\"Origin not allowed\"}";
    c.uws_res_end(ssl, res, body.ptr, body.len, 0);
}

pub const GoogleErrorResponse = struct {
    status: []const u8,
    code: []const u8,
    message: []const u8,
};

pub fn googleErrorResponse(err: anyerror) GoogleErrorResponse {
    return switch (err) {
        error.PayloadTooLarge => .{
            .status = "413 Payload Too Large",
            .code = "MESSAGE_TOO_LARGE",
            .message = "Request body exceeds 8192 bytes",
        },
        error.OutOfMemory => .{
            .status = "500 Internal Server Error",
            .code = "INTERNAL_ERROR",
            .message = "Internal Server Error",
        },
        error.InvalidMessage => .{
            .status = "400 Bad Request",
            .code = "INVALID_MESSAGE",
            .message = "Missing or invalid idToken",
        },
        else => .{
            .status = "401 Unauthorized",
            .code = "AUTH_FAILED",
            .message = "Google identity verification failed",
        },
    };
}

fn sendGoogleError(ctx: *RequestContext, err: anyerror) void {
    const response = googleErrorResponse(err);
    const ssl: c_int = if (ctx.ssl) 1 else 0;
    c.uws_res_write_status(ssl, ctx.res, response.status.ptr, response.status.len);
    writeCorsHeaders(ssl, ctx.res, ctx.origin);
    c.uws_res_write_header(ssl, ctx.res, "Content-Type", "Content-Type".len, "application/json", "application/json".len);

    var response_buf: [256]u8 = undefined;
    const body = std.fmt.bufPrint(&response_buf, "{{\"code\":\"{s}\",\"message\":\"{s}\"}}", .{ response.code, response.message }) catch |fmt_err| blk: {
        std.log.warn("Failed to format Google error response: {}", .{fmt_err});
        break :blk "{\"code\":\"AUTH_FAILED\"}";
    };
    c.uws_res_end(ssl, ctx.res, body.ptr, body.len, 0);
}

fn onAbortedCallback(user_data: ?*anyopaque) callconv(.c) void {
    const ctx: *RequestContext = @ptrCast(@alignCast(user_data orelse return));
    destroyRequestContext(ctx);
}

fn onDataCallback(res: ?*c.uws_res_t, chunk: [*c]const u8, chunk_len: usize, is_last: c_int, user_data: ?*anyopaque) callconv(.c) void {
    _ = res;
    const ctx: *RequestContext = @ptrCast(@alignCast(user_data orelse return));

    if (ctx.failure == null) {
        if (ctx.body.items.len + chunk_len > max_google_body_bytes) {
            ctx.failure = error.PayloadTooLarge;
            ctx.body.clearAndFree(ctx.allocator);
        } else {
            ctx.body.appendSlice(ctx.allocator, chunk[0..chunk_len]) catch |err| {
                std.log.warn("Failed to buffer Google auth request body: {}", .{err});
                ctx.failure = err;
            };
        }
    }

    if (is_last == 0) return;

    if (ctx.failure) |err| {
        sendGoogleError(ctx, err);
    } else {
        ctx.exchange.handlePostGoogleComplete(ctx) catch |err| {
            if (err == error.OutOfMemory) {
                std.log.warn("Error handling Google auth POST: {}", .{err});
            } else {
                std.log.debug("Error handling Google auth POST: {}", .{err});
            }
            sendGoogleError(ctx, err);
        };
    }
    destroyRequestContext(ctx);
}

pub fn handleAuthGoogle(res: ?*c.uws_res_t, req: ?*c.uws_req_t, user_data: ?*anyopaque) callconv(.c) void {
    const res_nn = res orelse return;
    const req_nn = req orelse return;
    const ud = user_data orelse return;
    const exchange: *GoogleExchange = @ptrCast(@alignCast(ud));
    const allocator = exchange.allocator;
    const ssl_val: c_int = if (exchange.ssl) 1 else 0;

    const origin = originHeader(req_nn);
    if (!exchange.origin_policy.allows(origin)) {
        sendForbiddenOrigin(ssl_val, res_nn);
        return;
    }

    const origin_dup: ?[]const u8 = if (origin) |value| allocator.dupe(u8, value) catch {
        c.uws_res_write_status(ssl_val, res_nn, "500 Internal Server Error", "500 Internal Server Error".len);
        c.uws_res_end(ssl_val, res_nn, "Internal Server Error", "Internal Server Error".len, 0);
        return;
    } else null;

    const ctx = allocator.create(RequestContext) catch {
        if (origin_dup) |value| allocator.free(value);
        c.uws_res_write_status(ssl_val, res_nn, "500 Internal Server Error", "500 Internal Server Error".len);
        c.uws_res_end(ssl_val, res_nn, "Internal Server Error", "Internal Server Error".len, 0);
        return;
    };

    ctx.* = .{
        .allocator = allocator,
        .exchange = exchange,
        .res = res_nn,
        .ssl = exchange.ssl,
        .body = std.ArrayList(u8).empty,
        .origin = origin_dup,
    };

    c.uws_res_on_aborted(ssl_val, res_nn, onAbortedCallback, ctx);
    c.uws_res_on_data(ssl_val, res_nn, onDataCallback, ctx);
}

/// CORS preflight for `POST /auth/google`.
pub fn handleAuthGooglePreflight(res: ?*c.uws_res_t, req: ?*c.uws_req_t, user_data: ?*anyopaque) callconv(.c) void {
    const res_nn = res orelse return;
    const exchange: *GoogleExchange = @ptrCast(@alignCast(user_data orelse unreachable));
    const ssl_val: c_int = if (exchange.ssl) 1 else 0;

    const origin = originHeader(req) orelse return sendForbiddenOrigin(ssl_val, res_nn);
    if (!exchange.origin_policy.allows(origin)) return sendForbiddenOrigin(ssl_val, res_nn);

    c.uws_res_write_status(ssl_val, res_nn, "204 No Content", "204 No Content".len);
    writeCorsHeaders(ssl_val, res_nn, origin);
    c.uws_res_write_header(ssl_val, res_nn, "Access-Control-Allow-Methods", "Access-Control-Allow-Methods".len, "POST", "POST".len);
    c.uws_res_write_header(ssl_val, res_nn, "Access-Control-Allow-Headers", "Access-Control-Allow-Headers".len, "content-type", "content-type".len);
    c.uws_res_write_header(ssl_val, res_nn, "Access-Control-Max-Age", "Access-Control-Max-Age".len, "600", "600".len);
    c.uws_res_end(ssl_val, res_nn, "", 0, 0);
}
