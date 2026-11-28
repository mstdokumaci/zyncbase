const std = @import("std");

const json_write = @import("../json/write.zig");
const typed_codec = @import("../typed/codec.zig");
const typed = @import("../typed/types.zig");
const uws = @import("../uwebsockets_wrapper.zig");
const base64_utils = @import("base64_utils.zig");
const JwtValidator = @import("jwt_validator.zig").JwtValidator;
const OriginPolicy = @import("origin_policy.zig").OriginPolicy;
const Session = @import("session.zig").Session;

const Allocator = std.mem.Allocator;
const c = uws.c;
const originHeader = uws.originHeader;

pub const TicketExchange = struct {
    io: std.Io,
    allocator: Allocator,
    ticket_secret: [32]u8,
    ttl_seconds: u32,
    jwt_validator: ?*JwtValidator,
    anonymous_enabled: bool,
    anonymous_prefix: []const u8,
    ssl: bool,
    claims_mapping: *const std.StringHashMapUnmanaged([]const u8),
    origin_policy: *const OriginPolicy,

    /// Redeemed ticket ids, guarded by `mutex`.
    replay_guard: ReplayGuard,
    mutex: std.Io.Mutex = .init,

    pub fn init(
        io: std.Io,
        allocator: Allocator,
        ticket_secret_opt: ?[]const u8,
        ttl_seconds: u32,
        jwt_validator: ?*JwtValidator,
        anonymous_enabled: bool,
        anonymous_prefix: ?[]const u8,
        ssl: bool,
        claims_mapping: *const std.StringHashMapUnmanaged([]const u8),
        origin_policy: *const OriginPolicy,
    ) !*TicketExchange {
        const self = try allocator.create(TicketExchange);
        errdefer allocator.destroy(self);

        var secret_key: [32]u8 = undefined;
        if (ticket_secret_opt) |secret| {
            if (secret.len >= 32) {
                @memcpy(secret_key[0..32], secret[0..32]);
            } else {
                @memset(&secret_key, 0);
                @memcpy(secret_key[0..secret.len], secret);
            }
        } else {
            try io.randomSecure(&secret_key);
        }

        const prefix = if (anonymous_prefix) |p| try allocator.dupe(u8, p) else try allocator.dupe(u8, "anon:");
        errdefer allocator.free(prefix);

        self.* = .{
            .io = io,
            .allocator = allocator,
            .ticket_secret = secret_key,
            .ttl_seconds = ttl_seconds,
            .jwt_validator = jwt_validator,
            .anonymous_enabled = anonymous_enabled,
            .anonymous_prefix = prefix,
            .ssl = ssl,
            .claims_mapping = claims_mapping,
            .origin_policy = origin_policy,
            .replay_guard = .{
                .ttl = ttl_seconds,
                .rotated_at = std.Io.Clock.real.now(io).toSeconds(),
            },
            .mutex = .init,
        };

        return self;
    }

    pub fn deinit(self: *TicketExchange) void {
        self.allocator.free(self.anonymous_prefix);
        self.replay_guard.deinit(self.allocator);
        self.allocator.destroy(self);
    }

    /// Verifies a ticket string. Returns the subject name allocated with `allocator` if valid.
    pub fn verifyTicket(self: *TicketExchange, allocator: Allocator, ticket: []const u8) !Session {
        const parts = try parseTicketParts(ticket);

        try verifyTicketHmac(self.ticket_secret[0..], parts.payload_b64, parts.sig_b64);

        const payload_json = try base64_utils.urlDecodeAlloc(allocator, parts.payload_b64);
        defer allocator.free(payload_json);

        const parsed = std.json.parseFromSlice(TicketJson, allocator, payload_json, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidTicket,
        };
        defer parsed.deinit();
        const extracted = parsed.value;
        const sess = extracted.session;

        const now = std.Io.Clock.real.now(self.io).toSeconds();
        if (now >= extracted.exp) {
            return error.TokenExpired;
        }

        // SAFETY: fully written by hexToBytes; the length is checked first
        var jti: [16]u8 = undefined;
        if (extracted.jti.len != jti.len * 2) return error.InvalidTicket;
        _ = std.fmt.hexToBytes(&jti, extracted.jti) catch return error.InvalidTicket;
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            try self.replay_guard.redeem(self.allocator, jti, now);
        }

        const external_id_slice = (if (sess) |s| s.externalId else null) orelse extracted.sub;
        const external_id = try allocator.dupe(u8, external_id_slice);

        var claims: std.StringHashMapUnmanaged(typed.Value) = .{};
        errdefer {
            allocator.free(external_id);
            var it = claims.iterator();
            while (it.next()) |entry| {
                allocator.free(entry.key_ptr.*);
                entry.value_ptr.deinit(allocator);
            }
            claims.deinit(allocator);
        }

        if (sess) |s| {
            if (s.claims) |claims_value| {
                if (claims_value == .object and claims_value.object.count() > 0) {
                    claims = try extractClaims(allocator, claims_value.object);
                }
            }
        }

        const token_expires_at: ?i64 = if (sess) |s| s.tokenExpiresAt else null;

        return Session{
            .external_id = external_id,
            .is_anonymous = if (sess) |s| s.isAnonymous else false,
            .token_expires_at = token_expires_at orelse return error.InvalidTicket,
            .claims = claims,
        };
    }

    /// Generates a signed ticket string.
    pub fn generateTicket(
        self: *TicketExchange,
        allocator: Allocator,
        subject: []const u8,
        is_anonymous: bool,
        token_expires_at: i64,
        claims: *const std.StringHashMapUnmanaged(typed.Value),
    ) ![]const u8 {
        const exp = std.Io.Clock.real.now(self.io).toSeconds() + self.ttl_seconds;
        var jti_bytes: [16]u8 = undefined;
        try self.io.randomSecure(&jti_bytes);
        const jti_hex = std.fmt.bytesToHex(jti_bytes, .lower);

        var payload_buf = std.ArrayListUnmanaged(u8).empty;
        defer payload_buf.deinit(allocator);
        var value_json_buf = std.ArrayListUnmanaged(u8).empty;
        defer value_json_buf.deinit(allocator);
        var w = json_write.Writer{ .buf = &payload_buf, .allocator = allocator };

        try w.beginObject();
        try w.field("sub", subject);
        try w.intField("exp", exp);
        try w.field("jti", &jti_hex);
        try w.beginObjectField("session");
        try w.field("externalId", subject);
        try w.boolField("isAnonymous", is_anonymous);
        try w.intField("tokenExpiresAt", token_expires_at);
        try w.beginObjectField("claims");
        var claims_it = claims.iterator();
        while (claims_it.next()) |entry| {
            value_json_buf.clearRetainingCapacity();
            try typed_codec.writeJsonToBuf(&value_json_buf, allocator, entry.value_ptr.*);
            try w.rawField(entry.key_ptr.*, value_json_buf.items);
        }
        try w.endObject();
        try w.endObject();
        try w.endObject();

        const payload_b64 = try base64_utils.urlEncodeAlloc(allocator, payload_buf.items);
        defer allocator.free(payload_b64);

        var sig_bytes: [32]u8 = undefined;
        std.crypto.auth.hmac.sha2.HmacSha256.create(&sig_bytes, payload_b64, &self.ticket_secret);

        var sig_b64_buf: [48]u8 = undefined;
        const sig_b64_len = std.base64.url_safe_no_pad.Encoder.calcSize(32);
        const sig_b64 = sig_b64_buf[0..sig_b64_len];
        _ = std.base64.url_safe_no_pad.Encoder.encode(sig_b64, &sig_bytes);

        return try std.fmt.allocPrint(allocator, "zyc_tk_{s}.{s}", .{ payload_b64, sig_b64 });
    }

    pub fn handlePostTicketComplete(self: *TicketExchange, ctx: *RequestContext) !void {
        const allocator = ctx.allocator;

        // SAFETY: subject is always assigned before use in the if/else branches below
        var subject: []const u8 = undefined;
        var is_anonymous = false;
        var token_expires_at: i64 = 0;
        var claims: std.StringHashMapUnmanaged(typed.Value) = .{};
        defer {
            var it = claims.iterator();
            while (it.next()) |entry| {
                allocator.free(entry.key_ptr.*);
                entry.value_ptr.deinit(allocator);
            }
            claims.deinit(allocator);
        }

        if (ctx.auth_header) |hdr| {
            if (hdr.len > 7 and std.ascii.eqlIgnoreCase(hdr[0..7], "bearer ")) {
                const token = hdr[7..];
                if (self.jwt_validator) |val| {
                    const validated = try val.validateWithClaims(allocator, token, self.claims_mapping.*);
                    subject = validated.subject;
                    token_expires_at = validated.expires_at;
                    claims = validated.claims;
                } else {
                    std.log.warn("JWT authentication attempted but JWT validator not configured", .{});
                    return error.AuthFailed;
                }
            } else {
                return error.InvalidMessage;
            }
        } else {
            const body = ctx.body.items;
            const anon_sub = (try extractAnonymousSubject(allocator, body)) orelse return error.InvalidMessage;
            errdefer allocator.free(anon_sub);
            try self.validateAnonymousSubject(anon_sub);
            subject = anon_sub;
            is_anonymous = true;
        }

        defer allocator.free(subject);

        const exp = std.Io.Clock.real.now(self.io).toSeconds() + self.ttl_seconds;
        const ticket = try self.generateTicket(allocator, subject, is_anonymous, token_expires_at, &claims);
        defer allocator.free(ticket);

        const response_body = try std.fmt.allocPrint(allocator,
            \\{{"ticket":"{s}","expiresAt":{d}}}
        , .{ ticket, exp });
        defer allocator.free(response_body);

        const ssl_val: c_int = if (ctx.ssl) 1 else 0;
        c.uws_res_write_status(ssl_val, ctx.res, "200 OK", "200 OK".len);
        writeCorsHeaders(ssl_val, ctx.res, ctx.origin);
        c.uws_res_write_header(ssl_val, ctx.res, "Content-Type", "Content-Type".len, "application/json", "application/json".len);
        c.uws_res_end(ssl_val, ctx.res, response_body.ptr, response_body.len, 0);
    }

    pub fn validateAnonymousSubject(self: *TicketExchange, subject: []const u8) !void {
        if (!self.anonymous_enabled) return error.AnonymousDisabled;
        if (!std.mem.startsWith(u8, subject, self.anonymous_prefix)) return error.InvalidAnonymousSubject;
        const hex = subject[self.anonymous_prefix.len..];
        if (hex.len < 32) return error.InvalidAnonymousSubject;
        for (hex) |char| {
            switch (char) {
                '0'...'9', 'a'...'f', 'A'...'F' => {},
                else => return error.InvalidAnonymousSubject,
            }
        }
    }
};

/// Remembers redeemed ticket ids for at least one ticket lifetime in two
/// generations, so expiry is a whole-map clear instead of a scan. A ticket is
/// redeemed within `ttl` seconds of issue; its id survives until its
/// generation is cleared on the second rotation after it was inserted, at
/// least `ttl` seconds later, by which time the ticket has expired.
pub const ReplayGuard = struct {
    generations: [2]std.AutoHashMapUnmanaged([16]u8, void) = .{ .empty, .empty },
    current: u1 = 0,
    rotated_at: i64,
    /// Ticket lifetime in seconds.
    ttl: i64,

    /// Fails with `AuthFailed` when `jti` was already redeemed.
    pub fn redeem(self: *ReplayGuard, allocator: Allocator, jti: [16]u8, now: i64) !void {
        const age = now - self.rotated_at;
        if (age >= 2 * self.ttl) {
            // No redeem ran for a whole lifetime, so every stored id has expired.
            for (&self.generations) |*generation| generation.clearRetainingCapacity();
            self.rotated_at = now;
        } else if (age >= self.ttl) {
            self.current +%= 1;
            self.generations[self.current].clearRetainingCapacity();
            self.rotated_at = now;
        }
        for (&self.generations) |*generation| {
            if (generation.contains(jti)) return error.AuthFailed;
        }
        try self.generations[self.current].put(allocator, jti, {});
    }

    pub fn deinit(self: *ReplayGuard, allocator: Allocator) void {
        for (&self.generations) |*generation| generation.deinit(allocator);
    }
};

/// Largest accepted `/auth/ticket` body; the only body is `{"anonymousSubject":...}`.
pub const max_ticket_body_bytes: usize = 4 * 1024;

/// Lives from handleAuthTicket until either the last body chunk is answered
/// or the request aborts. uWS `end()` always completes the write and clears
/// `onAborted`, and it never calls `onData` after the last chunk or an abort,
/// so each of those two paths frees the context exactly once.
pub const RequestContext = struct {
    allocator: Allocator,
    exchange: *TicketExchange,
    res: *c.uws_res_t,
    ssl: bool,
    body: std.ArrayListUnmanaged(u8),
    auth_header: ?[]const u8,
    /// The allowed request Origin, echoed in CORS headers; null without one.
    origin: ?[]const u8 = null,
    /// Set when the body overflows or cannot be buffered; answered on the last chunk.
    failure: ?anyerror = null,
};

fn destroyRequestContext(ctx: *RequestContext) void {
    ctx.body.deinit(ctx.allocator);
    if (ctx.auth_header) |header| ctx.allocator.free(header);
    if (ctx.origin) |origin| ctx.allocator.free(origin);
    ctx.allocator.destroy(ctx);
}

/// Lets a browser on `origin` read the response. Call right after the status.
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

const TicketErrorResponse = struct {
    status: []const u8,
    code: []const u8,
    message: []const u8,
};

fn ticketErrorResponse(err: anyerror) TicketErrorResponse {
    return switch (err) {
        error.PayloadTooLarge => .{
            .status = "413 Payload Too Large",
            .code = "MESSAGE_TOO_LARGE",
            .message = "Request body exceeds 4096 bytes",
        },
        error.OutOfMemory => .{
            .status = "500 Internal Server Error",
            .code = "INTERNAL_ERROR",
            .message = "Internal Server Error",
        },
        error.InvalidMessage => .{
            .status = "400 Bad Request",
            .code = "INVALID_MESSAGE",
            .message = "Identity verification failed",
        },
        error.InvalidAnonymousSubject => .{
            .status = "400 Bad Request",
            .code = "INVALID_MESSAGE",
            .message = "Anonymous subject formatted incorrectly",
        },
        error.AnonymousDisabled => .{
            .status = "401 Unauthorized",
            .code = "AUTH_FAILED",
            .message = "Anonymous authentication is disabled",
        },
        else => .{
            .status = "401 Unauthorized",
            .code = "AUTH_FAILED",
            .message = "Identity verification failed",
        },
    };
}

fn sendTicketError(ctx: *RequestContext, err: anyerror) void {
    const response = ticketErrorResponse(err);
    const ssl: c_int = if (ctx.ssl) 1 else 0;
    c.uws_res_write_status(ssl, ctx.res, response.status.ptr, response.status.len);
    writeCorsHeaders(ssl, ctx.res, ctx.origin);
    c.uws_res_write_header(ssl, ctx.res, "Content-Type", "Content-Type".len, "application/json", "application/json".len);

    var response_buf: [256]u8 = undefined;
    const body = std.fmt.bufPrint(&response_buf, "{{\"code\":\"{s}\",\"message\":\"{s}\"}}", .{ response.code, response.message }) catch |fmt_err| blk: {
        std.log.warn("Failed to format error response: {}", .{fmt_err});
        break :blk "{\"code\":\"AUTH_FAILED\"}";
    };
    c.uws_res_end(ssl, ctx.res, body.ptr, body.len, 0);
}

/// The client went away before the last chunk: no response and no further onData.
fn onAbortedCallback(user_data: ?*anyopaque) callconv(.c) void {
    const ctx: *RequestContext = @ptrCast(@alignCast(user_data orelse return));
    destroyRequestContext(ctx);
}

fn onDataCallback(res: ?*c.uws_res_t, chunk: [*c]const u8, chunk_len: usize, is_last: c_int, user_data: ?*anyopaque) callconv(.c) void {
    _ = res;
    const ctx: *RequestContext = @ptrCast(@alignCast(user_data orelse return));

    // Never respond before the last chunk: uWS keeps delivering the rest of
    // the body, and the context must outlive those callbacks.
    if (ctx.failure == null) {
        if (ctx.body.items.len + chunk_len > max_ticket_body_bytes) {
            ctx.failure = error.PayloadTooLarge;
            ctx.body.clearAndFree(ctx.allocator);
        } else {
            ctx.body.appendSlice(ctx.allocator, chunk[0..chunk_len]) catch |err| {
                std.log.warn("Failed to buffer ticket request body: {}", .{err});
                ctx.failure = err;
            };
        }
    }

    if (is_last == 0) return;

    if (ctx.failure) |err| {
        sendTicketError(ctx, err);
    } else {
        ctx.exchange.handlePostTicketComplete(ctx) catch |err| {
            std.log.warn("Error handling ticket POST: {}", .{err});
            sendTicketError(ctx, err);
        };
    }
    destroyRequestContext(ctx);
}

pub fn handleAuthTicket(res: ?*c.uws_res_t, req: ?*c.uws_req_t, user_data: ?*anyopaque) callconv(.c) void {
    const res_nn = res orelse return;
    const req_nn = req orelse return;
    const ud = user_data orelse return;
    const exchange: *TicketExchange = @ptrCast(@alignCast(ud));
    const allocator = exchange.allocator;
    const ssl_val: c_int = if (exchange.ssl) 1 else 0;

    // Answering without registering onData makes uWS discard the body.
    const origin = originHeader(req_nn);
    if (!exchange.origin_policy.allows(origin)) {
        sendForbiddenOrigin(ssl_val, res_nn);
        return;
    }

    // SAFETY: auth_ptr is written by uws_req_get_header before auth_len is checked
    var auth_ptr: [*c]const u8 = undefined;
    const auth_len = c.uws_req_get_header(@ptrCast(req_nn), "authorization", "authorization".len, &auth_ptr);
    var auth_header_dup: ?[]const u8 = null;
    if (auth_len > 0) {
        auth_header_dup = allocator.dupe(u8, auth_ptr[0..auth_len]) catch {
            c.uws_res_write_status(ssl_val, res_nn, "500 Internal Server Error", "500 Internal Server Error".len);
            c.uws_res_end(ssl_val, res_nn, "Internal Server Error", "Internal Server Error".len, 0);
            return;
        };
    }
    const origin_dup: ?[]const u8 = if (origin) |value| allocator.dupe(u8, value) catch {
        if (auth_header_dup) |hdr| allocator.free(hdr);
        c.uws_res_write_status(ssl_val, res_nn, "500 Internal Server Error", "500 Internal Server Error".len);
        c.uws_res_end(ssl_val, res_nn, "Internal Server Error", "Internal Server Error".len, 0);
        return;
    } else null;

    const ctx = allocator.create(RequestContext) catch {
        if (auth_header_dup) |hdr| allocator.free(hdr);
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
        .body = std.ArrayListUnmanaged(u8).empty,
        .auth_header = auth_header_dup,
        .origin = origin_dup,
    };

    c.uws_res_on_aborted(ssl_val, res_nn, onAbortedCallback, ctx);
    c.uws_res_on_data(ssl_val, res_nn, onDataCallback, ctx);
}

/// CORS preflight for `POST /auth/ticket`. uWS terminates the process if an
/// OPTIONS handler returns without responding, so every path ends the response.
pub fn handleAuthTicketPreflight(res: ?*c.uws_res_t, req: ?*c.uws_req_t, user_data: ?*anyopaque) callconv(.c) void {
    const res_nn = res orelse return;
    // Registered only with a TicketExchange; without it the SSL flag is unknown.
    const exchange: *TicketExchange = @ptrCast(@alignCast(user_data orelse unreachable));
    const ssl_val: c_int = if (exchange.ssl) 1 else 0;

    // Only browsers preflight, and they always send Origin.
    const origin = originHeader(req) orelse return sendForbiddenOrigin(ssl_val, res_nn);
    if (!exchange.origin_policy.allows(origin)) return sendForbiddenOrigin(ssl_val, res_nn);

    c.uws_res_write_status(ssl_val, res_nn, "204 No Content", "204 No Content".len);
    writeCorsHeaders(ssl_val, res_nn, origin);
    c.uws_res_write_header(ssl_val, res_nn, "Access-Control-Allow-Methods", "Access-Control-Allow-Methods".len, "POST", "POST".len);
    // The SDK sends JSON for anonymous tickets and Authorization for JWTs.
    c.uws_res_write_header(ssl_val, res_nn, "Access-Control-Allow-Headers", "Access-Control-Allow-Headers".len, "authorization, content-type", "authorization, content-type".len);
    c.uws_res_write_header(ssl_val, res_nn, "Access-Control-Max-Age", "Access-Control-Max-Age".len, "600", "600".len);
    c.uws_res_end(ssl_val, res_nn, "", 0, 0);
}

fn extractAnonymousSubject(allocator: Allocator, json_body: []const u8) !?[]const u8 {
    const AnonRequest = struct {
        anonymousSubject: ?[]const u8 = null,
    };
    const parsed = std.json.parseFromSlice(AnonRequest, allocator, json_body, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer parsed.deinit();
    const subject = parsed.value.anonymousSubject orelse return null;
    return try allocator.dupe(u8, subject);
}

const TicketSessionJson = struct {
    externalId: ?[]const u8 = null,
    isAnonymous: bool = false,
    tokenExpiresAt: ?i64 = null,
    claims: ?std.json.Value = null,
};

const TicketJson = struct {
    sub: []const u8,
    exp: i64,
    jti: []const u8,
    session: ?TicketSessionJson = null,
};

const TicketParts = struct { payload_b64: []const u8, sig_b64: []const u8 };

fn parseTicketParts(ticket: []const u8) !TicketParts {
    if (!std.mem.startsWith(u8, ticket, "zyc_tk_")) return error.InvalidTicket;
    const raw_ticket = ticket["zyc_tk_".len..];

    var parts_it = std.mem.splitScalar(u8, raw_ticket, '.');
    const payload_b64 = parts_it.next() orelse return error.InvalidTicket;
    const sig_b64 = parts_it.next() orelse return error.InvalidTicket;
    if (parts_it.next() != null) return error.InvalidTicket;

    return .{ .payload_b64 = payload_b64, .sig_b64 = sig_b64 };
}

fn verifyTicketHmac(ticket_secret: []const u8, payload_b64: []const u8, sig_b64: []const u8) !void {
    var computed_sig: [32]u8 = undefined;
    std.crypto.auth.hmac.sha2.HmacSha256.create(&computed_sig, payload_b64, ticket_secret);

    var sig_bytes_stack: [48]u8 = undefined;
    const sig_stripped = base64_utils.stripBase64Padding(sig_b64);
    const sig_len = std.base64.url_safe_no_pad.Decoder.calcSizeForSlice(sig_stripped) catch return error.InvalidBase64;
    if (sig_len != 32) return error.InvalidBase64;
    const sig_bytes = sig_bytes_stack[0..sig_len];
    std.base64.url_safe_no_pad.Decoder.decode(sig_bytes, sig_stripped) catch return error.InvalidBase64;

    if (!std.crypto.timing_safe.eql([32]u8, computed_sig, sig_bytes_stack[0..32].*)) {
        return error.AuthFailed;
    }
}

fn extractClaims(allocator: Allocator, claims_obj: std.json.ObjectMap) !std.StringHashMapUnmanaged(typed.Value) {
    var claims: std.StringHashMapUnmanaged(typed.Value) = .{};
    errdefer {
        var it = claims.iterator();
        while (it.next()) |entry| {
            allocator.free(entry.key_ptr.*);
            entry.value_ptr.deinit(allocator);
        }
        claims.deinit(allocator);
    }

    var claims_it = claims_obj.iterator();
    while (claims_it.next()) |entry| {
        const key = try allocator.dupe(u8, entry.key_ptr.*);
        errdefer allocator.free(key);
        const val = try typed_codec.fromDynamicJson(allocator, entry.value_ptr.*);
        errdefer val.deinit(allocator);

        const gop = try claims.getOrPut(allocator, key);
        if (gop.found_existing) {
            allocator.free(key);
            gop.value_ptr.deinit(allocator);
        }
        gop.value_ptr.* = val;
    }

    return claims;
}
