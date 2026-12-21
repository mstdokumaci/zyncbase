const std = @import("std");

const http_client = @import("../http_client.zig");
const json_read = @import("../json/read.zig");
const typed_codec = @import("../typed/codec.zig");
const typed = @import("../typed/types.zig");
const uws_timer = @import("../uws_timer.zig");
const base64_utils = @import("base64_utils.zig");
const subjects = @import("subject.zig");
const c = @import("../uwebsockets_wrapper.zig").c;

const Allocator = std.mem.Allocator;

/// Maps JWT RSA/PSS algorithm names to their OpenSSL hash digest names.
const rsa_hash_alg = std.StaticStringMap([:0]const u8).initComptime(.{
    .{ "RS256", "SHA256" }, .{ "PS256", "SHA256" },
    .{ "RS384", "SHA384" }, .{ "PS384", "SHA384" },
    .{ "RS512", "SHA512" }, .{ "PS512", "SHA512" },
});

/// Maps JWK EC curve names to their OpenSSL curve (group) names.
const ec_curve_name = std.StaticStringMap([:0]const u8).initComptime(.{
    .{ "P-256", "P-256" },
    .{ "P-384", "P-384" },
    .{ "P-521", "P-521" },
});

pub const Jwk = struct {
    kty: []const u8,
    kid: []const u8,
    alg: ?[]const u8 = null,
    n: ?[]const u8 = null,
    e: ?[]const u8 = null,
    crv: ?[]const u8 = null,
    x: ?[]const u8 = null,
    y: ?[]const u8 = null,
    /// Cached OpenSSL EVP_PKEY* built once when the JWKS is populated.
    /// Owned by the original Jwk in the cache; clones share it via
    /// reference counting (openssl_pkey_up_ref / openssl_pkey_free).
    pkey: ?*anyopaque = null,

    pub fn clone(self: Jwk, allocator: Allocator) !Jwk {
        var cloned = try cloneJwkStrings(allocator, self);
        errdefer cloned.deinit(allocator);

        if (self.pkey) |p| {
            if (c.openssl_pkey_up_ref(p) != 1) return error.PkeyRefFailed;
            cloned.pkey = p;
        }

        return cloned;
    }

    pub fn deinit(self: Jwk, allocator: Allocator) void {
        allocator.free(self.kty);
        allocator.free(self.kid);
        if (self.alg) |a| allocator.free(a);
        if (self.n) |n| allocator.free(n);
        if (self.e) |e| allocator.free(e);
        if (self.crv) |crv_v| allocator.free(crv_v);
        if (self.x) |x| allocator.free(x);
        if (self.y) |y| allocator.free(y);
        if (self.pkey) |p| c.openssl_pkey_free(p);
    }

    /// Builds and caches the EVP_PKEY from the raw JWK components (eager init).
    /// No-op if already built or if the key type does not need one (e.g. oct).
    pub fn buildPkey(self: *Jwk, allocator: Allocator) !void {
        if (self.pkey != null) return;

        if (std.mem.eql(u8, self.kty, "RSA")) {
            const n_b64 = self.n orelse return error.InvalidJwk;
            const e_b64 = self.e orelse return error.InvalidJwk;

            const n_bytes = try base64_utils.urlDecodeAlloc(allocator, n_b64);
            defer allocator.free(n_bytes);
            const e_bytes = try base64_utils.urlDecodeAlloc(allocator, e_b64);
            defer allocator.free(e_bytes);

            const pkey = c.openssl_build_rsa_pkey(
                n_bytes.ptr,
                n_bytes.len,
                e_bytes.ptr,
                e_bytes.len,
            );
            if (pkey == null) return error.PkeyBuildFailed;
            self.pkey = pkey;
        } else if (std.mem.eql(u8, self.kty, "EC")) {
            const crv = self.crv orelse return error.InvalidJwk;
            const x_b64 = self.x orelse return error.InvalidJwk;
            const y_b64 = self.y orelse return error.InvalidJwk;

            const curve_name: [:0]const u8 = ec_curve_name.get(crv) orelse return error.UnsupportedCurve;

            const x_bytes = try base64_utils.urlDecodeAlloc(allocator, x_b64);
            defer allocator.free(x_bytes);
            const y_bytes = try base64_utils.urlDecodeAlloc(allocator, y_b64);
            defer allocator.free(y_bytes);

            const pkey = c.openssl_build_ec_pkey(
                curve_name,
                x_bytes.ptr,
                x_bytes.len,
                y_bytes.ptr,
                y_bytes.len,
            );
            if (pkey == null) return error.PkeyBuildFailed;
            self.pkey = pkey;
        } else if (std.mem.eql(u8, self.kty, "oct")) {
            return;
        } else {
            return error.UnsupportedKeyType;
        }
    }
};

fn dupeOptionalBytes(allocator: Allocator, value: ?[]const u8) !?[]const u8 {
    return if (value) |bytes| try allocator.dupe(u8, bytes) else null;
}

fn freeOptionalBytes(allocator: Allocator, value: ?[]const u8) void {
    if (value) |bytes| allocator.free(bytes);
}

fn cloneJwkStrings(allocator: Allocator, source: Jwk) !Jwk {
    const kty = try allocator.dupe(u8, source.kty);
    errdefer allocator.free(kty);
    const kid = try allocator.dupe(u8, source.kid);
    errdefer allocator.free(kid);
    const alg = try dupeOptionalBytes(allocator, source.alg);
    errdefer freeOptionalBytes(allocator, alg);
    const n = try dupeOptionalBytes(allocator, source.n);
    errdefer freeOptionalBytes(allocator, n);
    const e = try dupeOptionalBytes(allocator, source.e);
    errdefer freeOptionalBytes(allocator, e);
    const crv = try dupeOptionalBytes(allocator, source.crv);
    errdefer freeOptionalBytes(allocator, crv);
    const x = try dupeOptionalBytes(allocator, source.x);
    errdefer freeOptionalBytes(allocator, x);
    const y = try dupeOptionalBytes(allocator, source.y);
    errdefer freeOptionalBytes(allocator, y);

    return .{
        .kty = kty,
        .kid = kid,
        .alg = alg,
        .n = n,
        .e = e,
        .crv = crv,
        .x = x,
        .y = y,
    };
}

pub const JwksState = struct {
    keys: []Jwk,

    pub fn deinit(self: JwksState, allocator: Allocator) void {
        for (self.keys) |key| {
            key.deinit(allocator);
        }
        allocator.free(self.keys);
    }
};

/// Timer tick for JWKS refresh. An unknown `kid` requests an out-of-cycle
/// fetch, so key rotation is picked up within one tick.
const jwks_tick_interval_ms: c_int = 60_000;
/// Maximum time between fetches when no token requests one.
const jwks_max_key_age_ms: i64 = 6 * 60 * 60 * 1000;
/// 5-minute hard timeout for JWKS HTTP fetches so the ephemeral thread always exits.
const jwks_fetch_timeout_ms: u64 = 5 * 60 * 1000;

pub const Jwks = struct {
    io: std.Io,
    allocator: Allocator,
    jwks_url: ?[]const u8 = null,
    state: ?JwksState = null,
    mutex: std.Io.Mutex = .init,
    timer: ?*c.struct_us_timer_t = null,
    timer_thread_id: ?std.Thread.Id = null,
    refresh_thread: ?std.Thread = null,
    stop_refresh: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// Set by validation when a token names an unknown `kid`; consumed by the
    /// next timer tick.
    refresh_requested: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// False while a fetch thread is running. Checked without joining.
    fetch_done: std.atomic.Value(bool) = std.atomic.Value(bool).init(true),
    /// Loop-0 only: when the last fetch started.
    last_fetch_ms: i64 = 0,

    pub fn init(io: std.Io, allocator: Allocator, jwks_url: ?[]const u8) !Jwks {
        return Jwks{
            .io = io,
            .allocator = allocator,
            .jwks_url = if (jwks_url) |url| try allocator.dupe(u8, url) else null,
        };
    }

    pub fn deinit(self: *Jwks) void {
        self.stopRefreshTimer();
        if (self.state) |s| {
            s.deinit(self.allocator);
            self.state = null;
        }
        if (self.jwks_url) |url| self.allocator.free(url);
    }

    /// Blocking JWKS fetch at startup. Returns error on failure — the server
    /// should not start without valid keys.
    pub fn loadJwks(self: *Jwks) !void {
        const url = self.jwks_url orelse return;
        const keys = try fetchJwks(self.io, self.allocator, url);
        const new_state = JwksState{ .keys = keys };
        if (self.state) |old| {
            old.deinit(self.allocator);
        }
        self.state = new_state;
    }

    /// Start the background refresh timer. The loop-0 timer fires once a
    /// minute; a fetch runs only when a token requested one or the keys reach
    /// their maximum age.
    pub fn startRefreshTimer(self: *Jwks, loop: *c.struct_us_loop_t) !void {
        if (self.jwks_url == null) return;
        self.last_fetch_ms = std.Io.Clock.awake.now(self.io).toMilliseconds();
        self.timer = try uws_timer.startTimer(Jwks, self, loop, timerCallback, jwks_tick_interval_ms, jwks_tick_interval_ms);
        self.timer_thread_id = std.Thread.getCurrentId();
    }

    /// Signal the refresh timer to stop, close the timer, and join the ephemeral thread.
    /// A started timer must be stopped by its event-loop thread, before run() or
    /// after run() returns, so timerCallback cannot be in flight during deinit.
    pub fn stopRefreshTimer(self: *Jwks) void {
        if (self.timer != null) {
            std.debug.assert(self.timer_thread_id == std.Thread.getCurrentId());
        }
        self.stop_refresh.store(true, .release);
        uws_timer.stopTimer(&self.timer);
        self.timer_thread_id = null;

        self.mutex.lockUncancelable(self.io);
        const thread = self.refresh_thread;
        self.refresh_thread = null;
        self.mutex.unlock(self.io);

        if (thread) |t| t.join();
    }

    /// Returns the JWK matching the given kid, or null if not found.
    pub fn getJwk(self: *Jwks, kid: []const u8) ?Jwk {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const state = self.state orelse return null;
        for (state.keys) |key| {
            if (std.mem.eql(u8, key.kid, kid)) {
                return key.clone(self.allocator) catch return null;
            }
        }
        return null;
    }

    fn timerCallback(t: ?*c.struct_us_timer_t) callconv(.c) void {
        const timer = t orelse return;
        const self = uws_timer.extractPtr(Jwks, timer);

        // Reap a finished fetch. Never join a running one: it can take up to
        // the HTTP timeout and this runs on the reactor.
        self.mutex.lockUncancelable(self.io);
        const thread = self.refresh_thread;
        const finished = self.fetch_done.load(.acquire);
        if (thread != null and finished) self.refresh_thread = null;
        self.mutex.unlock(self.io);

        if (thread) |previous| {
            if (!finished) return;
            previous.join();
        }

        if (self.stop_refresh.load(.acquire)) return;

        const now = std.Io.Clock.awake.now(self.io).toMilliseconds();
        const requested = self.refresh_requested.swap(false, .acq_rel);
        if (!requested and now - self.last_fetch_ms < jwks_max_key_age_ms) return;

        self.fetch_done.store(false, .release);
        const spawned = std.Thread.spawn(.{}, fetchAndRefresh, .{self}) catch |err| {
            self.fetch_done.store(true, .release);
            if (requested) self.refresh_requested.store(true, .release);
            std.log.warn("Failed to spawn JWKS refresh thread: {}", .{err});
            return;
        };

        self.mutex.lockUncancelable(self.io);
        self.refresh_thread = spawned;
        self.mutex.unlock(self.io);
        self.last_fetch_ms = now;
    }

    fn fetchAndRefresh(self: *Jwks) void {
        defer self.fetch_done.store(true, .release);
        const url = self.jwks_url orelse return;
        const keys = fetchJwks(self.io, self.allocator, url) catch |err| {
            std.log.warn("JWKS refresh failed: {}", .{err});
            return;
        };

        const new_state = JwksState{ .keys = keys };
        self.mutex.lockUncancelable(self.io);
        var old = self.state;
        self.state = new_state;
        self.mutex.unlock(self.io);

        if (old) |*o| o.deinit(self.allocator);
    }
};

/// JWK representation used purely for JSON (de)serialization). The live `Jwk`
/// struct carries an opaque `pkey` pointer that cannot be parsed from JSON,
/// so the wire format is read into this type and converted.
const JwkWire = struct {
    kty: []const u8,
    kid: []const u8,
    alg: ?[]const u8 = null,
    n: ?[]const u8 = null,
    e: ?[]const u8 = null,
    crv: ?[]const u8 = null,
    x: ?[]const u8 = null,
    y: ?[]const u8 = null,
};

fn fetchJwks(io: std.Io, allocator: Allocator, url_str: []const u8) ![]Jwk {
    var response = try http_client.get(io, allocator, url_str, .{
        .timeout_ms = jwks_fetch_timeout_ms,
        .max_body_bytes = 1024 * 1024,
        .follow_redirects = true,
    });
    defer response.deinit(allocator);

    if (response.status != .ok) return error.HttpFetchFailed;
    if (response.body.len == 0) return error.EmptyBody;

    return parseJwks(allocator, response.body) catch |err| {
        if (err == error.ReservedJwksKid) {
            std.log.err("JWKS at {s} has a key with a reserved kid (\"{s}\" or \"{s}\")", .{ url_str, service_kid, google_kid });
        }
        return err;
    };
}

/// Parses a JWKS document. Startup and every refresh go through here, so a
/// key with a reserved kid is refused the same way at both.
pub fn parseJwks(allocator: Allocator, body: []const u8) ![]Jwk {
    const parsed = try std.json.parseFromSlice(
        struct { keys: []JwkWire },
        allocator,
        body,
        .{ .ignore_unknown_fields = true },
    );
    defer parsed.deinit();

    var list = std.ArrayList(Jwk).empty;
    errdefer {
        for (list.items) |jwk| jwk.deinit(allocator);
        list.deinit(allocator);
    }
    for (parsed.value.keys) |key| {
        // Tokens with reserved kids never reach the JWKS, so such a key
        // could never verify anything.
        if (std.mem.eql(u8, key.kid, service_kid) or std.mem.eql(u8, key.kid, google_kid)) return error.ReservedJwksKid;
        var jwk = try (Jwk{
            .kty = key.kty,
            .kid = key.kid,
            .alg = key.alg,
            .n = key.n,
            .e = key.e,
            .crv = key.crv,
            .x = key.x,
            .y = key.y,
        }).clone(allocator);
        errdefer jwk.deinit(allocator);
        try jwk.buildPkey(allocator);
        try list.append(allocator, jwk);
    }
    return list.toOwnedSlice(allocator);
}

/// Header `kid` of tokens the app backend signs with the service secret. It
/// selects the service verifier before anything else is checked; every other
/// token goes through the Google or user verifier.
pub const service_kid = "zyncbase-service";
/// Header `kid` of Google session tokens minted by `/auth/google`.
pub const google_kid = "zyncbase-google";
/// The only algorithm service and Google session tokens may use; both ends are ZyncBase code.
const service_algorithm = "HS256";
const google_algorithm = "HS256";

pub const VerifiedGoogleIdentity = struct {
    sub: []const u8,
    email: ?[]const u8 = null,
    hd: ?[]const u8 = null,
    name: ?[]const u8 = null,
    picture: ?[]const u8 = null,

    pub fn deinit(self: *VerifiedGoogleIdentity, allocator: Allocator) void {
        allocator.free(self.sub);
        if (self.email) |v| allocator.free(v);
        if (self.hd) |v| allocator.free(v);
        if (self.name) |v| allocator.free(v);
        if (self.picture) |v| allocator.free(v);
    }
};

/// Verifies a Google OIDC `id_token` (RS256) strictly against the cached Google JWKS.
pub fn verifyGoogleIdToken(
    io: std.Io,
    allocator: Allocator,
    jwks: *Jwks,
    client_id: []const u8,
    id_token: []const u8,
) !VerifiedGoogleIdentity {
    var decoded = try splitToken(allocator, id_token);
    defer decoded.deinit(allocator);

    if (!std.mem.eql(u8, decoded.header_alg, "RS256")) return error.AlgorithmMismatch;
    const kid = decoded.header_kid orelse return error.KidMissing;
    if (std.mem.eql(u8, kid, service_kid) or std.mem.eql(u8, kid, google_kid)) {
        return error.ReservedJwksKid;
    }

    const jwk = jwks.getJwk(kid) orelse {
        jwks.refresh_requested.store(true, .release);
        return error.KeyNotFound;
    };
    defer jwk.deinit(jwks.allocator);

    if (!try verifyAsymmetricSignature("RS256", jwk, decoded.msg, decoded.sig_bytes)) {
        return error.AuthFailed;
    }

    const now = std.Io.Clock.real.now(io).toSeconds();
    if (!validateTimeClaims(decoded.payload, now)) return error.TokenExpired;

    const obj = decoded.payload.object;
    const iss = (try json_read.getString(null, obj, "iss")) orelse return error.IssuerMismatch;
    if (!std.mem.eql(u8, iss, "https://accounts.google.com") and !std.mem.eql(u8, iss, "accounts.google.com")) {
        return error.IssuerMismatch;
    }

    if (!validateAudience(decoded.payload, client_id)) return error.AudienceMismatch;

    const raw_sub = (try json_read.getString(null, obj, "sub")) orelse return error.SubjectClaimMissing;
    if (std.mem.trim(u8, raw_sub, " \t\r\n").len == 0 or raw_sub.len > 255) {
        return error.InvalidSubject;
    }
    for (raw_sub) |ch| {
        if (ch < 0x20 or ch == 0x7f) return error.InvalidSubject;
    }

    var email_opt: ?[]const u8 = null;
    if (obj.get("email")) |email_val| {
        if (email_val != .null) {
            if (email_val != .string or std.mem.trim(u8, email_val.string, " \t\r\n").len == 0) {
                return error.InvalidEmail;
            }
            const verified_val = obj.get("email_verified") orelse return error.UnverifiedEmail;
            if (verified_val != .bool or !verified_val.bool) return error.UnverifiedEmail;
            email_opt = email_val.string;
        }
    }

    const hd_opt = try json_read.getString(null, obj, "hd");
    const name_opt = try json_read.getString(null, obj, "name");
    const picture_opt = try json_read.getString(null, obj, "picture");

    const sub = try allocator.dupe(u8, raw_sub);
    errdefer allocator.free(sub);
    const email = try dupeOptionalBytes(allocator, email_opt);
    errdefer freeOptionalBytes(allocator, email);
    const hd = try dupeOptionalBytes(allocator, hd_opt);
    errdefer freeOptionalBytes(allocator, hd);
    const name = try dupeOptionalBytes(allocator, name_opt);
    errdefer freeOptionalBytes(allocator, name);
    const picture = try dupeOptionalBytes(allocator, picture_opt);
    errdefer freeOptionalBytes(allocator, picture);

    return .{
        .sub = sub,
        .email = email,
        .hd = hd,
        .name = name,
        .picture = picture,
    };
}

pub const JwtValidationConfig = struct {
    secret: ?[]const u8 = null,
    algorithm: []const u8 = "HS256",
    issuer: ?[]const u8 = null,
    audience: ?[]const u8 = null,
    subject_claim: []const u8 = "sub",
    jwks: ?*Jwks = null,
    /// Verifies tokens carrying `service_kid`. Null disables service tokens.
    service_secret: ?[]const u8 = null,
    /// Verifies tokens carrying `google_kid`. Null disables Google session tokens.
    google_secret: ?[]const u8 = null,
};

pub const JwtValidator = struct {
    io: std.Io,
    config: JwtValidationConfig,

    pub fn init(io: std.Io, config: JwtValidationConfig) JwtValidator {
        return .{ .io = io, .config = config };
    }

    pub const ValidatedToken = struct {
        subject: []const u8,
        expires_at: i64,
        claims: std.StringHashMapUnmanaged(typed.Value) = .{},

        pub fn deinit(self: *ValidatedToken, allocator: Allocator) void {
            allocator.free(self.subject);
            var it = self.claims.iterator();
            while (it.next()) |entry| {
                allocator.free(entry.key_ptr.*);
                entry.value_ptr.deinit(allocator);
            }
            self.claims.deinit(allocator);
        }
    };

    pub fn validateWithClaims(
        self: JwtValidator,
        allocator: Allocator,
        token: []const u8,
        claims_mapping: std.StringHashMapUnmanaged([]const u8),
    ) !ValidatedToken {
        var decoded = try splitToken(allocator, token);
        defer decoded.deinit(allocator);

        // The kid only picks the verifier; each verifier pins its own
        // algorithm and key, so a forged kid cannot weaken a check.
        const service = if (decoded.header_kid) |kid| std.mem.eql(u8, kid, service_kid) else false;
        const google = if (!service) (if (decoded.header_kid) |kid| std.mem.eql(u8, kid, google_kid) else false) else false;
        if (service) {
            try verifyServiceSignature(self.config, decoded);
        } else if (google) {
            try verifyGoogleSignature(self.config, decoded);
        } else {
            try verifyTokenSignature(self.config, decoded);
        }
        try validateStandardClaims(self.io, self.config, decoded.payload, service or google);

        const subject_claim = if (service or google) "sub" else self.config.subject_claim;
        const sub = (try json_read.getString(null, decoded.payload.object, subject_claim)) orelse return error.SubjectClaimMissing;
        if (service) {
            if (!subjects.isService(sub) or sub.len == subjects.service_prefix.len) return error.InvalidSubject;
        } else if (google) {
            if (!subjects.isGoogle(sub) or sub.len == subjects.google_prefix.len) return error.InvalidSubject;
        } else if (std.mem.trim(u8, sub, " \t\r\n").len == 0 or subjects.isReserved(sub)) {
            return error.InvalidSubject;
        }
        var claims = if (service)
            try extractServiceClaims(allocator, decoded.payload, claims_mapping)
        else
            try extractClaimsFromPayload(allocator, decoded.payload, claims_mapping);
        errdefer {
            var it = claims.iterator();
            while (it.next()) |entry| {
                allocator.free(entry.key_ptr.*);
                entry.value_ptr.deinit(allocator);
            }
            claims.deinit(allocator);
        }

        return ValidatedToken{
            .subject = try allocator.dupe(u8, sub),
            .expires_at = extractExp(decoded.payload),
            .claims = claims,
        };
    }
};

const DecodedToken = struct {
    msg: []const u8,
    header_alg: []const u8,
    header_kid: ?[]const u8,
    payload: std.json.Value,
    sig_bytes: []const u8,
    _header_bytes: []u8,
    _payload_bytes: []u8,
    _header_parsed: std.json.Parsed(Header),
    _payload_parsed: std.json.Parsed(std.json.Value),

    fn deinit(self: *DecodedToken, allocator: Allocator) void {
        self._payload_parsed.deinit();
        self._header_parsed.deinit();
        allocator.free(self.sig_bytes);
        allocator.free(self._payload_bytes);
        allocator.free(self._header_bytes);
    }
};

const Header = struct {
    alg: []const u8,
    kid: ?[]const u8 = null,
};

fn splitToken(allocator: Allocator, token: []const u8) !DecodedToken {
    var parts_it = std.mem.splitScalar(u8, token, '.');
    const header_b64 = parts_it.next() orelse return error.InvalidToken;
    const payload_b64 = parts_it.next() orelse return error.InvalidToken;
    const sig_b64 = parts_it.next() orelse return error.InvalidToken;
    if (parts_it.next() != null) return error.InvalidToken;

    const msg = token[0..(header_b64.len + 1 + payload_b64.len)];

    const header_bytes = try base64_utils.urlDecodeAlloc(allocator, header_b64);
    errdefer allocator.free(header_bytes);

    const payload_bytes = try base64_utils.urlDecodeAlloc(allocator, payload_b64);
    errdefer allocator.free(payload_bytes);

    const sig_bytes = try base64_utils.urlDecodeAlloc(allocator, sig_b64);
    errdefer allocator.free(sig_bytes);

    const header_parsed = try std.json.parseFromSlice(Header, allocator, header_bytes, .{ .ignore_unknown_fields = true });
    errdefer header_parsed.deinit();

    const payload_parsed = try std.json.parseFromSlice(std.json.Value, allocator, payload_bytes, .{});
    errdefer payload_parsed.deinit();

    if (payload_parsed.value != .object) return error.InvalidToken;

    return .{
        .msg = msg,
        .header_alg = header_parsed.value.alg,
        .header_kid = header_parsed.value.kid,
        .payload = payload_parsed.value,
        .sig_bytes = sig_bytes,
        ._header_bytes = header_bytes,
        ._payload_bytes = payload_bytes,
        ._header_parsed = header_parsed,
        ._payload_parsed = payload_parsed,
    };
}

fn verifyTokenSignature(
    config: JwtValidationConfig,
    decoded: DecodedToken,
) !void {
    if (!std.mem.eql(u8, decoded.header_alg, config.algorithm)) {
        return error.AlgorithmMismatch;
    }

    if (std.mem.startsWith(u8, decoded.header_alg, "HS")) {
        const secret = config.secret orelse return error.SecretMissing;
        if (!try verifyHmacSignature(decoded.header_alg, secret, decoded.msg, decoded.sig_bytes)) {
            return error.AuthFailed;
        }
    } else {
        const kid = decoded.header_kid orelse return error.KidMissing;
        const jwks = config.jwks orelse return error.JwksNotConfigured;
        const jwk = jwks.getJwk(kid) orelse {
            jwks.refresh_requested.store(true, .release);
            return error.KeyNotFound;
        };
        defer jwk.deinit(jwks.allocator);

        if (!try verifyAsymmetricSignature(decoded.header_alg, jwk, decoded.msg, decoded.sig_bytes)) {
            return error.AuthFailed;
        }
    }
}

fn verifyServiceSignature(config: JwtValidationConfig, decoded: DecodedToken) !void {
    const secret = config.service_secret orelse return error.ServiceTokensDisabled;
    if (!std.mem.eql(u8, decoded.header_alg, service_algorithm)) return error.AlgorithmMismatch;
    if (!try verifyHmacSignature(service_algorithm, secret, decoded.msg, decoded.sig_bytes)) {
        return error.AuthFailed;
    }
}

fn verifyGoogleSignature(config: JwtValidationConfig, decoded: DecodedToken) !void {
    const secret = config.google_secret orelse return error.GoogleTokensDisabled;
    if (!std.mem.eql(u8, decoded.header_alg, google_algorithm)) return error.AlgorithmMismatch;
    if (!try verifyHmacSignature(google_algorithm, secret, decoded.msg, decoded.sig_bytes)) {
        return error.AuthFailed;
    }
}

const HmacVariant = struct {
    name: []const u8,
    T: type,
    len: usize,
};

const hmac_variants = [_]HmacVariant{
    .{ .name = "HS256", .T = std.crypto.auth.hmac.sha2.HmacSha256, .len = 32 },
    .{ .name = "HS384", .T = std.crypto.auth.hmac.sha2.HmacSha384, .len = 48 },
    .{ .name = "HS512", .T = std.crypto.auth.hmac.sha2.HmacSha512, .len = 64 },
};

fn verifyHmacSignature(alg: []const u8, secret: []const u8, msg: []const u8, sig_bytes: []const u8) !bool {
    inline for (hmac_variants) |v| {
        if (std.mem.eql(u8, alg, v.name)) {
            if (sig_bytes.len != v.len) return false;
            var computed: [v.len]u8 = undefined;
            v.T.create(&computed, msg, secret);
            return std.crypto.timing_safe.eql([v.len]u8, computed, sig_bytes[0..v.len].*);
        }
    }
    return error.UnsupportedAlgorithm;
}

fn validateStandardClaims(io: std.Io, config: JwtValidationConfig, payload: std.json.Value, service: bool) !void {
    const now = std.Io.Clock.real.now(io).toSeconds();

    if (!validateTimeClaims(payload, now)) {
        return error.TokenExpired;
    }

    // The configured issuer and audience describe the IdP's user tokens.
    if (service) return;

    if (config.issuer) |expected_iss| {
        const iss = (try json_read.getString(null, payload.object, "iss")) orelse return error.IssuerMismatch;
        if (!std.mem.eql(u8, iss, expected_iss)) return error.IssuerMismatch;
    }

    if (config.audience) |expected_aud| {
        if (!validateAudience(payload, expected_aud)) return error.AudienceMismatch;
    }
}

fn extractClaimsFromPayload(
    allocator: Allocator,
    payload: std.json.Value,
    claims_mapping: std.StringHashMapUnmanaged([]const u8),
) !std.StringHashMapUnmanaged(typed.Value) {
    var claims: std.StringHashMapUnmanaged(typed.Value) = .{};
    errdefer {
        var it = claims.iterator();
        while (it.next()) |entry| {
            allocator.free(entry.key_ptr.*);
            entry.value_ptr.deinit(allocator);
        }
        claims.deinit(allocator);
    }

    if (payload != .object) return claims;
    const obj = payload.object;

    var mapping_it = claims_mapping.iterator();
    while (mapping_it.next()) |entry| {
        const claim_value = obj.get(entry.key_ptr.*) orelse continue;
        try putClaim(allocator, &claims, entry.value_ptr.*, claim_value);
    }

    return claims;
}

/// Service tokens carry `$session` names directly, so the backend never has to
/// imitate the IdP's claim names. Only names the mapping declares are projected.
fn extractServiceClaims(
    allocator: Allocator,
    payload: std.json.Value,
    claims_mapping: std.StringHashMapUnmanaged([]const u8),
) !std.StringHashMapUnmanaged(typed.Value) {
    var claims: std.StringHashMapUnmanaged(typed.Value) = .{};
    errdefer {
        var it = claims.iterator();
        while (it.next()) |entry| {
            allocator.free(entry.key_ptr.*);
            entry.value_ptr.deinit(allocator);
        }
        claims.deinit(allocator);
    }

    if (payload != .object) return claims;
    const obj = payload.object;

    var mapping_it = claims_mapping.iterator();
    while (mapping_it.next()) |entry| {
        const session_var_name = entry.value_ptr.*;
        if (obj.get(session_var_name)) |claim_value| {
            try putClaim(allocator, &claims, session_var_name, claim_value);
        }
        // The IdP's claim name is the easy mistake; it would be dropped silently.
        const jwt_claim_name = entry.key_ptr.*;
        if (obj.contains(jwt_claim_name) and !isSessionName(claims_mapping, jwt_claim_name)) {
            std.log.warn("service token claim \"{s}\" was ignored; service tokens use $session names, so send it as \"{s}\"", .{ jwt_claim_name, session_var_name });
        }
    }

    return claims;
}

fn isSessionName(claims_mapping: std.StringHashMapUnmanaged([]const u8), name: []const u8) bool {
    var names_it = claims_mapping.valueIterator();
    while (names_it.next()) |session_var_name| {
        if (std.mem.eql(u8, session_var_name.*, name)) return true;
    }
    return false;
}

fn putClaim(
    allocator: Allocator,
    claims: *std.StringHashMapUnmanaged(typed.Value),
    session_var_name: []const u8,
    claim_value: std.json.Value,
) !void {
    const typed_val = try typed_codec.fromDynamicJson(allocator, claim_value);
    errdefer typed_val.deinit(allocator);

    const key = try allocator.dupe(u8, session_var_name);
    errdefer allocator.free(key);

    const gop = try claims.getOrPut(allocator, key);
    if (gop.found_existing) {
        allocator.free(key);
        gop.value_ptr.deinit(allocator);
    }
    gop.value_ptr.* = typed_val;
}

fn extractExp(payload: std.json.Value) i64 {
    if (payload != .object) return 0;
    if (payload.object.get("exp")) |exp_val| {
        return switch (exp_val) {
            .integer => exp_val.integer,
            .float => |f| floatToI64(f) orelse 0,
            else => 0,
        };
    }
    return 0;
}

fn validateAudience(payload: std.json.Value, expected_aud: []const u8) bool {
    if (payload != .object) return false;
    const obj = payload.object;
    const aud_val = obj.get("aud") orelse return false;
    switch (aud_val) {
        .string => |s| return std.mem.eql(u8, s, expected_aud),
        .array => |arr| {
            for (arr.items) |item| {
                if (item == .string and std.mem.eql(u8, item.string, expected_aud)) {
                    return true;
                }
            }
            return false;
        },
        else => return false,
    }
}

const min_i64_as_f64: f64 = @floatFromInt(std.math.minInt(i64));
const max_i64_as_f64: f64 = @floatFromInt(std.math.maxInt(i64));

fn floatToI64(f: f64) ?i64 {
    if (std.math.isNan(f) or std.math.isInf(f) or f < min_i64_as_f64 or f > max_i64_as_f64)
        return null;
    return @intFromFloat(f);
}

fn validateTimeClaims(payload: std.json.Value, current_time: i64) bool {
    if (payload != .object) return false;
    const obj = payload.object;

    if (obj.get("exp")) |exp_val| {
        const exp = switch (exp_val) {
            .integer => exp_val.integer,
            .float => floatToI64(exp_val.float) orelse return false,
            else => return false,
        };
        if (current_time >= exp) return false;
    } else {
        return false;
    }

    if (obj.get("nbf")) |nbf_val| {
        const nbf = switch (nbf_val) {
            .integer => nbf_val.integer,
            .float => floatToI64(nbf_val.float) orelse return false,
            else => return false,
        };
        if (current_time < nbf) return false;
    }

    return true;
}

fn verifyAsymmetricSignature(
    alg: []const u8,
    jwk: Jwk,
    msg: []const u8,
    sig: []const u8,
) !bool {
    const pkey = jwk.pkey orelse return error.PkeyNotCached;

    if (std.mem.startsWith(u8, alg, "RS")) {
        const hash_alg: [:0]const u8 = rsa_hash_alg.get(alg) orelse return error.UnsupportedAlgorithm;
        const verified = c.openssl_verify_rsa_with_key(
            pkey,
            hash_alg,
            msg.ptr,
            msg.len,
            sig.ptr,
            sig.len,
        );
        return verified != 0;
    } else if (std.mem.startsWith(u8, alg, "PS")) {
        const hash_alg: [:0]const u8 = rsa_hash_alg.get(alg) orelse return error.UnsupportedAlgorithm;
        const verified = c.openssl_verify_rsa_pss_with_key(
            pkey,
            hash_alg,
            msg.ptr,
            msg.len,
            sig.ptr,
            sig.len,
        );
        return verified != 0;
    } else if (std.mem.startsWith(u8, alg, "ES")) {
        if (sig.len % 2 != 0) return false;
        const half_len = sig.len / 2;
        const crv = jwk.crv orelse return error.InvalidJwk;
        const curve_name: [:0]const u8 = ec_curve_name.get(crv) orelse return error.UnsupportedCurve;

        const verified = c.openssl_verify_ec_with_key(
            pkey,
            curve_name,
            msg.ptr,
            msg.len,
            sig.ptr,
            half_len,
            sig.ptr + half_len,
            half_len,
        );
        return verified != 0;
    } else {
        return error.UnsupportedAlgorithm;
    }
}
