const std = @import("std");

/// Longest Origin header value accepted; real origins are far shorter.
pub const max_origin_len: usize = 256;

/// Decides which browser origins may open a WebSocket or request a ticket.
pub const OriginPolicy = struct {
    /// Exact origins, already lowercased by the config loader.
    allowed: []const []const u8,
    /// Also allow http(s) origins on localhost, 127.0.0.1 and [::1], any port.
    allow_localhost: bool,

    /// A missing header is allowed: non-browser clients do not send one, and a
    /// browser always does on the requests this guards.
    pub fn allows(self: *const OriginPolicy, origin: ?[]const u8) bool {
        const value = origin orelse return true;
        if (value.len > max_origin_len) return false;
        if (self.allow_localhost and isLocalhost(value)) return true;
        for (self.allowed) |allowed| {
            if (std.ascii.eqlIgnoreCase(allowed, value)) return true;
        }
        return false;
    }
};

/// True for `http(s)://host[:port]` with a non-empty host, no path, query,
/// fragment, userinfo or wildcard. Config entries must have this shape.
pub fn isValidOrigin(origin: []const u8) bool {
    if (origin.len > max_origin_len) return false;
    const authority = stripScheme(origin) orelse return false;
    const host = hostOf(authority) orelse return false;
    const ipv6 = host.len > 2 and host[0] == '[';
    const name = if (ipv6) host[1 .. host.len - 1] else host;
    if (name.len == 0) return false;
    if (ipv6) {
        _ = std.Io.net.IpAddress.parseIp6(name, 0) catch return false;
        return true;
    }
    for (name) |char| switch (char) {
        'a'...'z', 'A'...'Z', '0'...'9', '-', '.' => {},
        else => return false,
    };
    return true;
}

fn isLocalhost(origin: []const u8) bool {
    const authority = stripScheme(origin) orelse return false;
    const host = hostOf(authority) orelse return false;
    return std.ascii.eqlIgnoreCase(host, "localhost") or
        std.mem.eql(u8, host, "127.0.0.1") or
        std.mem.eql(u8, host, "[::1]");
}

fn stripScheme(origin: []const u8) ?[]const u8 {
    for ([_][]const u8{ "http://", "https://" }) |scheme| {
        if (origin.len > scheme.len and std.ascii.eqlIgnoreCase(origin[0..scheme.len], scheme)) {
            return origin[scheme.len..];
        }
    }
    return null;
}

/// The host of `host[:port]`, or null when the port is not a number in
/// 0-65535. An IPv6 host keeps its brackets.
fn hostOf(authority: []const u8) ?[]const u8 {
    const host_end = if (std.mem.startsWith(u8, authority, "["))
        (std.mem.indexOfScalar(u8, authority, ']') orelse return null) + 1
    else
        std.mem.indexOfScalar(u8, authority, ':') orelse authority.len;
    const host = authority[0..host_end];
    const rest = authority[host_end..];
    if (rest.len == 0) return host;
    if (rest[0] != ':' or rest.len < 2 or rest.len > 6) return null;
    for (rest[1..]) |char| {
        if (!std.ascii.isDigit(char)) return null;
    }
    _ = std.fmt.parseInt(u16, rest[1..], 10) catch return null;
    return host;
}
