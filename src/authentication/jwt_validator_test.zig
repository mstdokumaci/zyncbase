const std = @import("std");

const jwt_test_helpers = @import("jwt_test_helpers.zig");
const jwt_validator = @import("jwt_validator.zig");

const Allocator = std.mem.Allocator;
const testing = std.testing;
const createHmacJwt = jwt_test_helpers.createHmacJwt;
const createJwtWithHeader = jwt_test_helpers.createJwtWithHeader;
const service_header = jwt_test_helpers.service_header;
const Jwk = jwt_validator.Jwk;
const Jwks = jwt_validator.Jwks;
const JwtValidator = jwt_validator.JwtValidator;

/// Test-only helper to populate Jwks keys, inlined from Jwks
/// to keep test accommodations out of the production codebase.
fn setKeys(jwks: *Jwks, keys: []Jwk) !void {
    for (keys) |*key| {
        try key.buildPkey(jwks.allocator);
    }
    jwks.state = jwt_validator.JwksState{ .keys = keys };
}

/// Test-only: wraps validateWithClaims with an empty claims mapping,
/// extracting just the subject — equivalent to the deleted `validate` method.
fn validateSubject(validator: JwtValidator, allocator: Allocator, token: []const u8) ![]const u8 {
    var result = try validator.validateWithClaims(allocator, token, .{});
    defer result.deinit(allocator);
    return try allocator.dupe(u8, result.subject);
}

test "JwtValidator: valid HS256 signature and claims" {
    const allocator = std.heap.smp_allocator;
    const secret = "super-secret-key-1234567890123456";
    const sub = "user_12345";
    const exp = std.Io.Clock.real.now(testing.io).toSeconds() + 3600;

    const token = try createHmacJwt(allocator, secret, sub, exp, "issuer_xyz", "audience_abc", &.{});
    defer allocator.free(token);

    const validator = JwtValidator.init(testing.io, .{
        .secret = secret,
        .algorithm = "HS256",
        .issuer = "issuer_xyz",
        .audience = "audience_abc",
    });

    const validated_sub = try validateSubject(validator, allocator, token);
    defer allocator.free(validated_sub);

    try testing.expectEqualStrings(sub, validated_sub);
}

test "JwtValidator: expired token" {
    const allocator = std.heap.smp_allocator;
    const secret = "super-secret-key-1234567890123456";
    const sub = "user_12345";
    const exp = std.Io.Clock.real.now(testing.io).toSeconds() - 10; // 10 seconds in the past

    const token = try createHmacJwt(allocator, secret, sub, exp, "issuer_xyz", "audience_abc", &.{});
    defer allocator.free(token);

    const validator = JwtValidator.init(testing.io, .{
        .secret = secret,
        .algorithm = "HS256",
        .issuer = "issuer_xyz",
        .audience = "audience_abc",
    });

    try testing.expectError(error.TokenExpired, validateSubject(validator, allocator, token));
}

test "JwtValidator: secret mismatch fails validation" {
    const allocator = std.heap.smp_allocator;
    const secret = "super-secret-key-1234567890123456";
    const wrong_secret = "wrong-secret-key-1234567890123456";
    const sub = "user_12345";
    const exp = std.Io.Clock.real.now(testing.io).toSeconds() + 3600;

    const token = try createHmacJwt(allocator, secret, sub, exp, "issuer_xyz", "audience_abc", &.{});
    defer allocator.free(token);

    const validator = JwtValidator.init(testing.io, .{
        .secret = wrong_secret,
        .algorithm = "HS256",
        .issuer = "issuer_xyz",
        .audience = "audience_abc",
    });

    try testing.expectError(error.AuthFailed, validateSubject(validator, allocator, token));
}

test "JwtValidator: issuer mismatch fails validation" {
    const allocator = std.heap.smp_allocator;
    const secret = "super-secret-key-1234567890123456";
    const sub = "user_12345";
    const exp = std.Io.Clock.real.now(testing.io).toSeconds() + 3600;

    const token = try createHmacJwt(allocator, secret, sub, exp, "issuer_xyz", "audience_abc", &.{});
    defer allocator.free(token);

    const validator = JwtValidator.init(testing.io, .{
        .secret = secret,
        .algorithm = "HS256",
        .issuer = "issuer_other",
        .audience = "audience_abc",
    });

    try testing.expectError(error.IssuerMismatch, validateSubject(validator, allocator, token));
}

test "JwtValidator: audience mismatch fails validation" {
    const allocator = std.heap.smp_allocator;
    const secret = "super-secret-key-1234567890123456";
    const sub = "user_12345";
    const exp = std.Io.Clock.real.now(testing.io).toSeconds() + 3600;

    const token = try createHmacJwt(allocator, secret, sub, exp, "issuer_xyz", "audience_abc", &.{});
    defer allocator.free(token);

    const validator = JwtValidator.init(testing.io, .{
        .secret = secret,
        .algorithm = "HS256",
        .issuer = "issuer_xyz",
        .audience = "audience_other",
    });

    try testing.expectError(error.AudienceMismatch, validateSubject(validator, allocator, token));
}

const user_secret = "user-secret-key-0123456789abcdef0123";
const service_secret = "service-secret-key-0123456789abcdef";

fn inOneHour() i64 {
    return std.Io.Clock.real.now(testing.io).toSeconds() + 3600;
}

/// A user verifier for an RS256 IdP plus the backend's service secret.
fn idpWithServiceValidator() JwtValidator {
    return JwtValidator.init(testing.io, .{
        .algorithm = "RS256",
        .issuer = "https://idp.example",
        .audience = "app",
        .service_secret = service_secret,
    });
}

fn serviceToken(allocator: Allocator, secret: []const u8, sub: []const u8, exp: i64, claims: []const jwt_test_helpers.Claim) ![]const u8 {
    return createJwtWithHeader(allocator, service_header, secret, sub, exp, null, null, claims);
}

test "JwtValidator: a service token verifies next to an RS256 IdP" {
    const allocator = std.testing.allocator;
    // The IdP names its claim with a URL; the backend uses the $session name.
    const token = try serviceToken(allocator, service_secret, "service:worker", inOneHour(), &.{
        .{ .name = "room", .value = "lobby" },
        .{ .name = "https://app.example/room", .value = "spoofed" },
        .{ .name = "undeclared", .value = "dropped" },
    });
    defer allocator.free(token);

    var mapping: std.StringHashMapUnmanaged([]const u8) = .{};
    defer mapping.deinit(allocator);
    try mapping.put(allocator, "https://app.example/room", "room");

    // No iss or aud: the IdP's issuer and audience do not apply.
    var result = try idpWithServiceValidator().validateWithClaims(allocator, token, mapping);
    defer result.deinit(allocator);

    try testing.expectEqualStrings("service:worker", result.subject);
    try testing.expectEqual(@as(u32, 1), result.claims.count());
    const room = result.claims.get("room") orelse return error.TestExpectedValue;
    try testing.expectEqualStrings("lobby", room.scalar.text);
}

test "JwtValidator: a service token needs the service secret" {
    const allocator = std.testing.allocator;
    const token = try serviceToken(allocator, user_secret, "service:worker", inOneHour(), &.{});
    defer allocator.free(token);
    try testing.expectError(error.AuthFailed, validateSubject(idpWithServiceValidator(), allocator, token));
}

test "JwtValidator: a service token must be HS256" {
    const allocator = std.testing.allocator;
    const header = "{\"alg\":\"HS512\",\"typ\":\"JWT\",\"kid\":\"zyncbase-service\"}";
    const token = try createJwtWithHeader(allocator, header, service_secret, "service:worker", inOneHour(), null, null, &.{});
    defer allocator.free(token);
    try testing.expectError(error.AlgorithmMismatch, validateSubject(idpWithServiceValidator(), allocator, token));
}

test "JwtValidator: service tokens are refused without a service secret" {
    const allocator = std.testing.allocator;
    const token = try serviceToken(allocator, service_secret, "service:worker", inOneHour(), &.{});
    defer allocator.free(token);
    const validator = JwtValidator.init(testing.io, .{ .secret = user_secret });
    try testing.expectError(error.ServiceTokensDisabled, validateSubject(validator, allocator, token));
}

test "JwtValidator: an expired service token fails" {
    const allocator = std.testing.allocator;
    const past = std.Io.Clock.real.now(testing.io).toSeconds() - 10;
    const token = try serviceToken(allocator, service_secret, "service:worker", past, &.{});
    defer allocator.free(token);
    try testing.expectError(error.TokenExpired, validateSubject(idpWithServiceValidator(), allocator, token));
}

test "JwtValidator: a service token needs a service: subject" {
    const allocator = std.testing.allocator;
    for ([_][]const u8{ "worker", "service:", "anon:0123456789abcdef0123456789abcdef" }) |sub| {
        const token = try serviceToken(allocator, service_secret, sub, inOneHour(), &.{});
        defer allocator.free(token);
        try testing.expectError(error.InvalidSubject, validateSubject(idpWithServiceValidator(), allocator, token));
    }
}

test "JwtValidator: a service token stripped of its kid takes the user path" {
    const allocator = std.testing.allocator;
    const token = try createHmacJwt(allocator, service_secret, "service:worker", inOneHour(), null, null, &.{});
    defer allocator.free(token);

    // An RS256 user verifier refuses the HS256 header.
    try testing.expectError(error.AlgorithmMismatch, validateSubject(idpWithServiceValidator(), allocator, token));

    // An app that signs its own HS256 user tokens checks a different secret.
    const own_issuer = JwtValidator.init(testing.io, .{ .secret = user_secret, .service_secret = service_secret });
    try testing.expectError(error.AuthFailed, validateSubject(own_issuer, allocator, token));

    // Defense in depth for a kid-less token only: config load rejects equal
    // secrets, because with them a token carrying the service kid would pass.
    const same_secret = JwtValidator.init(testing.io, .{ .secret = service_secret, .service_secret = service_secret });
    try testing.expectError(error.InvalidSubject, validateSubject(same_secret, allocator, token));
}

test "JwtValidator: user tokens cannot claim reserved subjects" {
    const allocator = std.testing.allocator;
    const validator = JwtValidator.init(testing.io, .{ .secret = user_secret });
    for ([_][]const u8{ "service:worker", "anon:0123456789abcdef0123456789abcdef", "google:12345" }) |sub| {
        const token = try createHmacJwt(allocator, user_secret, sub, inOneHour(), null, null, &.{});
        defer allocator.free(token);
        try testing.expectError(error.InvalidSubject, validateSubject(validator, allocator, token));
    }
}

test "JwtValidator: google session token routes independently and projects mapped claims" {
    const allocator = std.testing.allocator;
    const google_secret = "google-secret-key-0123456789abcdef01";
    const google_header = "{\"alg\":\"HS256\",\"typ\":\"JWT\",\"kid\":\"zyncbase-google\"}";

    const validator = JwtValidator.init(testing.io, .{
        .algorithm = "RS256",
        .issuer = "https://idp.example",
        .audience = "app",
        .service_secret = service_secret,
        .google_secret = google_secret,
    });

    const token = try createJwtWithHeader(allocator, google_header, google_secret, "google:10769", inOneHour(), null, null, &.{
        .{ .name = "email", .value = "alice@example.com" },
        .{ .name = "hd", .value = "example.com" },
        .{ .name = "ignored", .value = "dropped" },
    });
    defer allocator.free(token);

    var mapping: std.StringHashMapUnmanaged([]const u8) = .{};
    defer mapping.deinit(allocator);
    try mapping.put(allocator, "email", "userEmail");
    try mapping.put(allocator, "hd", "hd");

    var result = try validator.validateWithClaims(allocator, token, mapping);
    defer result.deinit(allocator);
    try testing.expectEqualStrings("google:10769", result.subject);
    try testing.expectEqual(@as(u32, 2), result.claims.count());
    try testing.expectEqualStrings("alice@example.com", result.claims.get("userEmail").?.scalar.text);
    try testing.expectEqualStrings("example.com", result.claims.get("hd").?.scalar.text);

    // Wrong secret, wrong alg, disabled secret, and missing suffix all fail.
    const bad_secret = try createJwtWithHeader(allocator, google_header, user_secret, "google:10769", inOneHour(), null, null, &.{});
    defer allocator.free(bad_secret);
    try testing.expectError(error.AuthFailed, validateSubject(validator, allocator, bad_secret));

    const bad_alg_header = "{\"alg\":\"HS512\",\"typ\":\"JWT\",\"kid\":\"zyncbase-google\"}";
    const bad_alg = try createJwtWithHeader(allocator, bad_alg_header, google_secret, "google:10769", inOneHour(), null, null, &.{});
    defer allocator.free(bad_alg);
    try testing.expectError(error.AlgorithmMismatch, validateSubject(validator, allocator, bad_alg));

    const disabled = JwtValidator.init(testing.io, .{ .secret = user_secret });
    try testing.expectError(error.GoogleTokensDisabled, validateSubject(disabled, allocator, token));

    for ([_][]const u8{ "10769", "google:", "service:worker" }) |sub| {
        const bad_sub = try createJwtWithHeader(allocator, google_header, google_secret, sub, inOneHour(), null, null, &.{});
        defer allocator.free(bad_sub);
        try testing.expectError(error.InvalidSubject, validateSubject(validator, allocator, bad_sub));
    }
}

test "JwtValidator: user token with empty or whitespace-only subject is rejected" {
    const allocator = std.testing.allocator;
    const validator = JwtValidator.init(testing.io, .{ .secret = user_secret });
    for ([_][]const u8{ "", " ", " \t " }) |sub| {
        const token = try createHmacJwt(allocator, user_secret, sub, inOneHour(), null, null, &.{});
        defer allocator.free(token);
        try testing.expectError(error.InvalidSubject, validateSubject(validator, allocator, token));
    }
}

test "parseJwks refuses a key with the reserved service kid" {
    // std.testing.allocator also proves the keys parsed before it are freed.
    const allocator = std.testing.allocator;
    const n_b64 = "2SJJNHh5kweKQwpXL796HER09fDVdeKAn6VO9pI9JGpv_WCM4KUxfuPyoJUlMNKsNj5QQCuOvJ4lrNwNRr5wPK2wPDsYRZSwhhr3ocUNAFgXf9YeBxSRoax9WHjPSTK6ai-lPWykj_gTl0AbOcw9bgY1ZOlh6DEVu_uPUkUOo7NXLkd5kIxakCWaf4MAl0qAs4bNmnPM78Nn5PdoF8UJ-vbEZ2sYu_PYp3q-GsdIfCxLLV8F3Xj5lQLR6nfIoz1L8tHPuPSh08B_rFuDdDhtcfsW0fPF_CyYelTydwTyVD_CzZpM0vgTLr8Uuxd8f7rqEdSp3h0IzR0cNGp4jcKHHw";
    const idp_key = "{\"kty\":\"RSA\",\"kid\":\"key1\",\"n\":\"" ++ n_b64 ++ "\",\"e\":\"AQAB\"}";
    const reserved_key = "{\"kty\":\"RSA\",\"kid\":\"" ++ jwt_validator.service_kid ++ "\",\"n\":\"" ++ n_b64 ++ "\",\"e\":\"AQAB\"}";
    const reserved_google_key = "{\"kty\":\"RSA\",\"kid\":\"" ++ jwt_validator.google_kid ++ "\",\"n\":\"" ++ n_b64 ++ "\",\"e\":\"AQAB\"}";

    const keys = try jwt_validator.parseJwks(allocator, "{\"keys\":[" ++ idp_key ++ "]}");
    defer {
        for (keys) |jwk| jwk.deinit(allocator);
        allocator.free(keys);
    }
    try testing.expectEqual(@as(usize, 1), keys.len);

    // Startup and refresh both parse through here, so a rotation that adds either
    // reserved kid is refused like a bad key set at boot.
    const reserved = "{\"keys\":[" ++ idp_key ++ "," ++ reserved_key ++ "]}";
    try testing.expectError(error.ReservedJwksKid, jwt_validator.parseJwks(allocator, reserved));

    const reserved_google = "{\"keys\":[" ++ idp_key ++ "," ++ reserved_google_key ++ "]}";
    try testing.expectError(error.ReservedJwksKid, jwt_validator.parseJwks(allocator, reserved_google));
}

test "Jwks: getJwk looks up populated keys" {
    const allocator = std.heap.smp_allocator;

    var jwks = try Jwks.init(testing.io, allocator, "https://example.com/.well-known/jwks.json");
    defer jwks.deinit();

    // Valid RSA modulus/exponent so setKeys can eagerly build the EVP_PKEY.
    const n_b64 = "2SJJNHh5kweKQwpXL796HER09fDVdeKAn6VO9pI9JGpv_WCM4KUxfuPyoJUlMNKsNj5QQCuOvJ4lrNwNRr5wPK2wPDsYRZSwhhr3ocUNAFgXf9YeBxSRoax9WHjPSTK6ai-lPWykj_gTl0AbOcw9bgY1ZOlh6DEVu_uPUkUOo7NXLkd5kIxakCWaf4MAl0qAs4bNmnPM78Nn5PdoF8UJ-vbEZ2sYu_PYp3q-GsdIfCxLLV8F3Xj5lQLR6nfIoz1L8tHPuPSh08B_rFuDdDhtcfsW0fPF_CyYelTydwTyVD_CzZpM0vgTLr8Uuxd8f7rqEdSp3h0IzR0cNGp4jcKHHw";
    const e_b64 = "AQAB";

    var keys = try allocator.alloc(Jwk, 1);
    keys[0] = Jwk{
        .kty = try allocator.dupe(u8, "RSA"),
        .kid = try allocator.dupe(u8, "key_1"),
        .n = try allocator.dupe(u8, n_b64),
        .e = try allocator.dupe(u8, e_b64),
    };
    try setKeys(&jwks, keys);

    // Retrieve valid key
    const retrieved = jwks.getJwk("key_1") orelse {
        @panic("expected to find key_1");
    };
    defer retrieved.deinit(allocator);

    try testing.expectEqualStrings("RSA", retrieved.kty);
    try testing.expectEqualStrings("key_1", retrieved.kid);
    try testing.expectEqualStrings(n_b64, retrieved.n.?);
    try testing.expectEqualStrings(e_b64, retrieved.e.?);

    // Key not found returns null.
    try testing.expectEqual(jwks.getJwk("key_2"), null);
}

test "JwtValidator: verify RS256 and PS256 tokens" {
    const allocator = std.heap.smp_allocator;

    var jwks = try Jwks.init(testing.io, allocator, "https://example.com/.well-known/jwks.json");
    defer jwks.deinit();

    // Populate the JWK we generated
    var keys = try allocator.alloc(Jwk, 1);
    keys[0] = Jwk{
        .kty = try allocator.dupe(u8, "RSA"),
        .kid = try allocator.dupe(u8, "key1"),
        .n = try allocator.dupe(u8, "2SJJNHh5kweKQwpXL796HER09fDVdeKAn6VO9pI9JGpv_WCM4KUxfuPyoJUlMNKsNj5QQCuOvJ4lrNwNRr5wPK2wPDsYRZSwhhr3ocUNAFgXf9YeBxSRoax9WHjPSTK6ai-lPWykj_gTl0AbOcw9bgY1ZOlh6DEVu_uPUkUOo7NXLkd5kIxakCWaf4MAl0qAs4bNmnPM78Nn5PdoF8UJ-vbEZ2sYu_PYp3q-GsdIfCxLLV8F3Xj5lQLR6nfIoz1L8tHPuPSh08B_rFuDdDhtcfsW0fPF_CyYelTydwTyVD_CzZpM0vgTLr8Uuxd8f7rqEdSp3h0IzR0cNGp4jcKHHw"),
        .e = try allocator.dupe(u8, "AQAB"),
    };
    try setKeys(&jwks, keys);

    const token_rs = "eyJhbGciOiJSUzI1NiIsInR5cCI6IkpXVCIsImtpZCI6ImtleTEifQ.eyJzdWIiOiJ1c2VyXzEyMzQ1IiwiaXNzIjoiaXNzdWVyX3h5eiIsImF1ZCI6ImF1ZGllbmNlX2FiYyIsImV4cCI6NDAwMDAwMDAwMH0.Rs_fn7LadvhYdkjEiowVbslQybN1DjW7tVzY4teRQzgqClPjcfyAvI30_QgnMOHfQAcy5dXITWw2pv4mnc9vFVIpmO3wLqIsmyHS_IZ563QS0s7ZMnsHECeTeQaXIFhz8Q1xZeKkJ5zXuTi8zTdMpOS_UTObd_RXKP5g8dZQXOaU5xEijixLaGAkxwST1aqWj0C6SjJNleGFgi_s3csUfyW41jBUV6qigt17tM7FzYt9kz-jjJArLiZEgGQLlf8w036UUPWphPBPJjBHc7qOhZLC_YVPeyYAXyRb0BwNSNGfHhzLMqxaYs0QtYTBrEgU0tRIkqYjYNICxyU9LXhCZg";

    const token_ps = "eyJhbGciOiJQUzI1NiIsInR5cCI6IkpXVCIsImtpZCI6ImtleTEifQ.eyJzdWIiOiJ1c2VyXzEyMzQ1IiwiaXNzIjoiaXNzdWVyX3h5eiIsImF1ZCI6ImF1ZGllbmNlX2FiYyIsImV4cCI6NDAwMDAwMDAwMH0.zvwY0WtlGBc7s9XLsKoH9U126wGRUCHg_oxyHa9UfcBvxtaDp2Od8Yur2FE46ufa6am19TTowpq103t0BcxvghXH-YHbtqL3eJjCEk1g1ETlvfhDyfbwL9QmOKoTeRMnKj3DoyL9hVendps0ZqLWYIyVLkgSwu4T63Ru5tAuew0be-C185DHx-dna9aRBKTbd-oM5aef-_lJUB4ObatspVSB5z52T_fJI0K1wvKS8L3h0d0-lcjKoUOLVy4Bka4mV9NWWHy-EYUZmBheZ2b8kaKfqmYUKsK19tMgHZJ4tbZF861pHF_UVLU40iBDqLfhqP6_siDsr_wneU9URrS55Q";

    // 1. Verify RS256 token with RS256 validator
    {
        const validator = JwtValidator.init(testing.io, .{
            .algorithm = "RS256",
            .issuer = "issuer_xyz",
            .audience = "audience_abc",
            .jwks = &jwks,
        });
        const sub = try validateSubject(validator, allocator, token_rs);
        defer allocator.free(sub);
        try testing.expectEqualStrings("user_12345", sub);
    }

    // 2. Verify PS256 token with PS256 validator
    {
        const validator = JwtValidator.init(testing.io, .{
            .algorithm = "PS256",
            .issuer = "issuer_xyz",
            .audience = "audience_abc",
            .jwks = &jwks,
        });
        const sub = try validateSubject(validator, allocator, token_ps);
        defer allocator.free(sub);
        try testing.expectEqualStrings("user_12345", sub);
    }

    // 3. An unknown kid schedules an out-of-cycle JWKS refresh.
    try testing.expectEqual(false, jwks.refresh_requested.load(.acquire));
    const missing_kid_token = "eyJhbGciOiJSUzI1NiIsInR5cCI6IkpXVCIsImtpZCI6Im1pc3NpbmcifQ." ++
        "eyJzdWIiOiJ1c2VyXzEyMzQ1IiwiaXNzIjoiaXNzdWVyX3h5eiIsImF1ZCI6ImF1ZGllbmNlX2FiYyIsImV4cCI6NDAwMDAwMDAwMH0." ++
        "Rs_fn7LadvhYdkjEiowVbslQybN1DjW7tVzY4teRQzgqClPjcfyAvI30_QgnMOHfQAcy5dXITWw2pv4mnc9vFVIpmO3wLqIsmyHS_IZ563QS0s7ZMnsHECeTeQaXIFhz8Q1xZeKkJ5zXuTi8zTdMpOS_UTObd_RXKP5g8dZQXOaU5xEijixLaGAkxwST1aqWj0C6SjJNleGFgi_s3csUfyW41jBUV6qigt17tM7FzYt9kz-jjJArLiZEgGQLlf8w036UUPWphPBPJjBHc7qOhZLC_YVPeyYAXyRb0BwNSNGfHhzLMqxaYs0QtYTBrEgU0tRIkqYjYNICxyU9LXhCZg";
    {
        const validator = JwtValidator.init(testing.io, .{
            .algorithm = "RS256",
            .issuer = "issuer_xyz",
            .audience = "audience_abc",
            .jwks = &jwks,
        });
        try testing.expectError(error.KeyNotFound, validateSubject(validator, allocator, missing_kid_token));
    }
    try testing.expectEqual(true, jwks.refresh_requested.load(.acquire));
}
