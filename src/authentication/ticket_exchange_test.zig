const std = @import("std");

const typed = @import("../typed/types.zig");
const ticket_exchange = @import("ticket_exchange.zig");
const OriginPolicy = @import("origin_policy.zig").OriginPolicy;

const testing = std.testing;
const ReplayGuard = ticket_exchange.ReplayGuard;
const TicketExchange = ticket_exchange.TicketExchange;

const empty_claims: std.StringHashMapUnmanaged(typed.Value) = .{};
const empty_claims_mapping: std.StringHashMapUnmanaged([]const u8) = .{};
const any_origin: OriginPolicy = .{ .allowed = &.{}, .allow_localhost = true };

test "TicketExchange: generate and verify ticket" {
    const allocator = std.testing.allocator;

    const exchange = try TicketExchange.init(
        testing.io,
        allocator,
        "test-ticket-signing-secret-key-32b",
        60,
        null,
        false,
        null,
        false,
        &empty_claims_mapping,
        &any_origin,
    );
    defer exchange.deinit();

    const subject = "user_alice";
    const token_expiry = std.Io.Clock.real.now(testing.io).toSeconds() + 3600;
    const ticket = try exchange.generateTicket(allocator, subject, false, token_expiry, &empty_claims);
    defer allocator.free(ticket);

    var verified_session = try exchange.verifyTicket(allocator, ticket);
    defer verified_session.deinit(allocator);

    try testing.expectEqualStrings(subject, verified_session.external_id);
    try testing.expect(!verified_session.is_anonymous);
    try testing.expectEqual(token_expiry, verified_session.token_expires_at);

    try testing.expectError(error.AuthFailed, exchange.verifyTicket(allocator, ticket));
}

test "TicketExchange: verify ticket round-trips session claims" {
    const allocator = std.testing.allocator;

    const exchange = try TicketExchange.init(
        testing.io,
        allocator,
        "test-ticket-signing-secret-key-32b",
        60,
        null,
        false,
        null,
        false,
        &empty_claims_mapping,
        &any_origin,
    );
    defer exchange.deinit();

    var claims: std.StringHashMapUnmanaged(typed.Value) = .{};
    defer claims.deinit(allocator);
    try claims.put(allocator, "role", .{ .scalar = .{ .text = "player" } });

    const subject = "user:we\\ird \"quoted\"";
    const token_expiry = std.Io.Clock.real.now(testing.io).toSeconds() + 3600;
    const ticket = try exchange.generateTicket(allocator, subject, false, token_expiry, &claims);
    defer allocator.free(ticket);

    var verified_session = try exchange.verifyTicket(allocator, ticket);
    defer verified_session.deinit(allocator);

    try testing.expectEqualStrings(subject, verified_session.external_id);
    const role = verified_session.claims.get("role") orelse return error.TestExpectedValue;
    try testing.expectEqualStrings("player", role.scalar.text);

    try testing.expectError(error.AuthFailed, exchange.verifyTicket(allocator, ticket));
}

test "TicketExchange: expired ticket verification fails" {
    const allocator = std.testing.allocator;

    const exchange = try TicketExchange.init(
        testing.io,
        allocator,
        "test-ticket-signing-secret-key-32b",
        0, // ttl_seconds = 0
        null,
        false,
        null,
        false,
        &empty_claims_mapping,
        &any_origin,
    );
    defer exchange.deinit();

    const subject = "user_charlie";
    const ticket = try exchange.generateTicket(allocator, subject, false, std.Io.Clock.real.now(testing.io).toSeconds() + 3600, &empty_claims);
    defer allocator.free(ticket);

    try testing.expectError(error.TokenExpired, exchange.verifyTicket(allocator, ticket));
}

test "TicketExchange: validate anonymous subject" {
    const allocator = std.testing.allocator;

    // 1. Anonymous auth enabled
    const exchange_enabled = try TicketExchange.init(
        testing.io,
        allocator,
        "test-ticket-signing-secret-key-32b",
        60,
        null,
        true, // anonymous_enabled = true
        "anon:",
        false,
        &empty_claims_mapping,
        &any_origin,
    );
    defer exchange_enabled.deinit();

    // Valid anonymous subject
    try exchange_enabled.validateAnonymousSubject("anon:0123456789abcdef0123456789abcdef");

    // Invalid anonymous subjects
    try testing.expectError(error.InvalidAnonymousSubject, exchange_enabled.validateAnonymousSubject("anon:0123456789abcdef0123456789abcdeG")); // non-hex character 'G'
    try testing.expectError(error.InvalidAnonymousSubject, exchange_enabled.validateAnonymousSubject("anon:012345")); // too short
    try testing.expectError(error.InvalidAnonymousSubject, exchange_enabled.validateAnonymousSubject("user:0123456789abcdef0123456789abcdef")); // wrong prefix

    // 2. Anonymous auth disabled
    const exchange_disabled = try TicketExchange.init(
        testing.io,
        allocator,
        "test-ticket-signing-secret-key-32b",
        60,
        null,
        false, // anonymous_enabled = false
        "anon:",
        false,
        &empty_claims_mapping,
        &any_origin,
    );
    defer exchange_disabled.deinit();

    try testing.expectError(error.AnonymousDisabled, exchange_disabled.validateAnonymousSubject("anon:0123456789abcdef0123456789abcdef"));
}

fn jtiOf(byte: u8) [16]u8 {
    return @splat(byte);
}

test "ReplayGuard: a redeemed ticket id is refused for at least one lifetime" {
    const allocator = std.testing.allocator;
    var guard: ReplayGuard = .{ .ttl = 60, .rotated_at = 1000 };
    defer guard.deinit(allocator);

    try guard.redeem(allocator, jtiOf(1), 1000);
    try testing.expectError(error.AuthFailed, guard.redeem(allocator, jtiOf(1), 1030));

    // Inserted just before a rotation: still refused right after it.
    try guard.redeem(allocator, jtiOf(2), 1059);
    try testing.expectError(error.AuthFailed, guard.redeem(allocator, jtiOf(2), 1060)); // rotates
    try testing.expectError(error.AuthFailed, guard.redeem(allocator, jtiOf(1), 1061));
    try guard.redeem(allocator, jtiOf(3), 1100);
    try testing.expectError(error.AuthFailed, guard.redeem(allocator, jtiOf(2), 1119));

    // The next rotation clears the generation holding ids from before 1060;
    // those tickets expired at least one lifetime ago. Id 3 survives it.
    try guard.redeem(allocator, jtiOf(1), 1120); // rotates
    try testing.expectError(error.AuthFailed, guard.redeem(allocator, jtiOf(3), 1121));
}

test "ReplayGuard: an idle guard clears both generations after two lifetimes" {
    const allocator = std.testing.allocator;
    var guard: ReplayGuard = .{ .ttl = 60, .rotated_at = 1000 };
    defer guard.deinit(allocator);

    try guard.redeem(allocator, jtiOf(1), 1000);
    try guard.redeem(allocator, jtiOf(2), 1060); // rotates: 1 is in the previous generation
    try testing.expectError(error.AuthFailed, guard.redeem(allocator, jtiOf(1), 1061));

    // Nothing redeemed for two lifetimes since the last rotation.
    try guard.redeem(allocator, jtiOf(1), 1180);
    try guard.redeem(allocator, jtiOf(2), 1181);
    try testing.expectEqual(@as(usize, 2), guard.generations[0].count() + guard.generations[1].count());
}

test "TicketExchange: init rejects a secret shorter than 32 bytes" {
    // std.testing.allocator also proves the early return leaks nothing.
    try testing.expectError(error.TicketSecretTooShort, TicketExchange.init(
        testing.io,
        std.testing.allocator,
        "0123456789abcdef0123456789abcde", // 31 bytes
        60,
        null,
        false,
        null,
        false,
        &empty_claims_mapping,
        &any_origin,
    ));
}

test "TicketExchange: a ticket id that is not 32 hex digits is invalid" {
    const allocator = std.testing.allocator;
    const exchange = try TicketExchange.init(
        testing.io,
        allocator,
        "test-ticket-signing-secret-key-32b",
        60,
        null,
        false,
        null,
        false,
        &empty_claims_mapping,
        &any_origin,
    );
    defer exchange.deinit();

    // A correctly signed ticket whose payload carries a malformed jti.
    const base64_utils = @import("base64_utils.zig");
    const exp = std.Io.Clock.real.now(testing.io).toSeconds() + 60;
    const payload = try std.fmt.allocPrint(allocator, "{{\"sub\":\"u\",\"exp\":{d},\"jti\":\"not-hex\",\"session\":{{\"tokenExpiresAt\":{d}}}}}", .{ exp, exp });
    defer allocator.free(payload);
    const payload_b64 = try base64_utils.urlEncodeAlloc(allocator, payload);
    defer allocator.free(payload_b64);
    var sig: [32]u8 = undefined;
    std.crypto.auth.hmac.sha2.HmacSha256.create(&sig, payload_b64, &exchange.ticket_secret);
    var sig_b64: [43]u8 = undefined;
    _ = std.base64.url_safe_no_pad.Encoder.encode(&sig_b64, &sig);
    const ticket = try std.fmt.allocPrint(allocator, "zyc_tk_{s}.{s}", .{ payload_b64, sig_b64 });
    defer allocator.free(ticket);

    try testing.expectError(error.InvalidTicket, exchange.verifyTicket(allocator, ticket));
}
