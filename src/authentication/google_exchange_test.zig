const std = @import("std");

const google_exchange = @import("google_exchange.zig");
const jwt_validator = @import("jwt_validator.zig");
const OriginPolicy = @import("origin_policy.zig").OriginPolicy;

const testing = std.testing;
const GoogleExchange = google_exchange.GoogleExchange;
const Jwks = jwt_validator.Jwks;
const JwtValidator = jwt_validator.JwtValidator;
const VerifiedGoogleIdentity = jwt_validator.VerifiedGoogleIdentity;

const any_origin: OriginPolicy = .{ .allowed = &.{}, .allow_localhost = true };

test "GoogleExchange: mintSessionToken uses full secret and round-trips through JwtValidator" {
    const allocator = testing.allocator;
    // Deliberately longer than 32 bytes so truncation to 32 bytes would fail verification.
    const long_secret = "google-session-secret-0123456789abcdef-extra-bytes-that-must-matter";
    const truncated_secret = long_secret[0..32];

    var jwks = try Jwks.init(testing.io, allocator, "https://www.googleapis.com/oauth2/v3/certs");
    defer jwks.deinit();

    const exchange = try GoogleExchange.init(
        testing.io,
        allocator,
        "my-google-client-id.apps.googleusercontent.com",
        long_secret,
        604_800,
        &jwks,
        false,
        &any_origin,
    );
    defer exchange.deinit();

    const identity: VerifiedGoogleIdentity = .{
        .sub = "10769150350006150715113082367",
        .email = "alice@example.com",
        .hd = "example.com",
        .name = "Alice \"Quoted\" \\ Dev\nLine",
        .picture = "https://lh3.googleusercontent.com/a/photo?sz=96",
    };

    var session = try exchange.mintSessionToken(allocator, identity);
    defer session.deinit(allocator);

    const now = std.Io.Clock.real.now(testing.io).toSeconds();
    try testing.expect(session.expires_at >= now + 604_790);

    var mapping: std.StringHashMapUnmanaged([]const u8) = .{};
    defer mapping.deinit(allocator);
    try mapping.put(allocator, "email", "email");
    try mapping.put(allocator, "hd", "hd");
    try mapping.put(allocator, "name", "name");

    const validator = JwtValidator.init(testing.io, .{
        .algorithm = "RS256",
        .issuer = "https://other-idp.example",
        .audience = "other-audience",
        .google_secret = long_secret,
    });

    var validated = try validator.validateWithClaims(allocator, session.token, mapping);
    defer validated.deinit(allocator);

    try testing.expectEqualStrings("google:10769150350006150715113082367", validated.subject);
    try testing.expectEqualStrings("alice@example.com", validated.claims.get("email").?.scalar.text);
    try testing.expectEqualStrings("example.com", validated.claims.get("hd").?.scalar.text);
    try testing.expectEqualStrings("Alice \"Quoted\" \\ Dev\nLine", validated.claims.get("name").?.scalar.text);

    // Truncated secret must fail verification.
    const truncated_validator = JwtValidator.init(testing.io, .{
        .google_secret = truncated_secret,
    });
    try testing.expectError(error.AuthFailed, truncated_validator.validateWithClaims(allocator, session.token, mapping));
}

test "GoogleExchange: rejects short secret on init" {
    const allocator = testing.allocator;
    var jwks = try Jwks.init(testing.io, allocator, "https://www.googleapis.com/oauth2/v3/certs");
    defer jwks.deinit();

    try testing.expectError(
        error.GoogleSecretTooShort,
        GoogleExchange.init(testing.io, allocator, "client-id", "too-short", 3600, &jwks, false, &any_origin),
    );
}

test "GoogleExchange: invalid request bodies return InvalidMessage" {
    const allocator = testing.allocator;
    var jwks = try Jwks.init(testing.io, allocator, "https://www.googleapis.com/oauth2/v3/certs");
    defer jwks.deinit();

    const exchange = try GoogleExchange.init(
        testing.io,
        allocator,
        "client-id",
        "google-session-secret-0123456789abcdef",
        3600,
        &jwks,
        false,
        &any_origin,
    );
    defer exchange.deinit();

    for ([_][]const u8{ "", "not-json", "{}", "{\"idToken\":\"   \"}", "{\"idToken\":123}" }) |body| {
        try testing.expectError(error.InvalidMessage, exchange.exchangeRequestBody(allocator, body));
    }
}

test "GoogleExchange: error response mapping" {
    const too_large = google_exchange.googleErrorResponse(error.PayloadTooLarge);
    try testing.expectEqualStrings("413 Payload Too Large", too_large.status);
    try testing.expectEqualStrings("MESSAGE_TOO_LARGE", too_large.code);

    const bad_msg = google_exchange.googleErrorResponse(error.InvalidMessage);
    try testing.expectEqualStrings("400 Bad Request", bad_msg.status);
    try testing.expectEqualStrings("INVALID_MESSAGE", bad_msg.code);

    const auth_failed = google_exchange.googleErrorResponse(error.UnverifiedEmail);
    try testing.expectEqualStrings("401 Unauthorized", auth_failed.status);
    try testing.expectEqualStrings("AUTH_FAILED", auth_failed.code);
}
