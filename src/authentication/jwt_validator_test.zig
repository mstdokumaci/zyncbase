const std = @import("std");

const jwt_test_helpers = @import("jwt_test_helpers.zig");
const jwt_validator = @import("jwt_validator.zig");

const Allocator = std.mem.Allocator;
const testing = std.testing;
const createHmacJwt = jwt_test_helpers.createHmacJwt;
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
