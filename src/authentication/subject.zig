//! Subject namespaces. An external id carries the source that admitted it:
//! `JwtValidator.validateWithClaims` admits `service:` subjects only from a
//! service token, `google:` subjects only from a Google session token, and
//! rejects all three prefixes on user tokens, at ticket exchange and on
//! `AuthRefresh`; the ticket exchange admits `anon:` subjects only through
//! anonymous auth. `$session.isService` and `$session.isAnonymous` are derived
//! from these prefixes, so those rejections make them trustworthy.

const std = @import("std");

pub const service_prefix = "service:";
/// The client SDK generates anonymous subjects with this prefix.
pub const anonymous_prefix = "anon:";
/// Google session tokens minted by `/auth/google` carry this prefix.
pub const google_prefix = "google:";

pub fn isService(subject: []const u8) bool {
    return std.mem.startsWith(u8, subject, service_prefix);
}

pub fn isAnonymous(subject: []const u8) bool {
    return std.mem.startsWith(u8, subject, anonymous_prefix);
}

pub fn isGoogle(subject: []const u8) bool {
    return std.mem.startsWith(u8, subject, google_prefix);
}

/// A user token may not claim a subject from a reserved namespace.
pub fn isReserved(subject: []const u8) bool {
    return isService(subject) or isAnonymous(subject) or isGoogle(subject);
}
