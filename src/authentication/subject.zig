//! Subject namespaces. An external id carries the source that admitted it:
//! the ticket exchange admits `service:` subjects only through a service token
//! and `anon:` subjects only through anonymous auth, and rejects both prefixes
//! on user tokens. `$session.isService` and `$session.isAnonymous` are derived
//! from these prefixes, so that rejection is what makes them trustworthy.

const std = @import("std");

pub const service_prefix = "service:";
/// The client SDK generates anonymous subjects with this prefix.
pub const anonymous_prefix = "anon:";

pub fn isService(subject: []const u8) bool {
    return std.mem.startsWith(u8, subject, service_prefix);
}

pub fn isAnonymous(subject: []const u8) bool {
    return std.mem.startsWith(u8, subject, anonymous_prefix);
}

/// A user token may not claim a subject from a reserved namespace.
pub fn isReserved(subject: []const u8) bool {
    return isService(subject) or isAnonymous(subject);
}
