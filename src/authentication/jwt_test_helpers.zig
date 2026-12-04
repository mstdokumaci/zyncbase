const std = @import("std");

const json_write = @import("../json/write.zig");
const base64_utils = @import("base64_utils.zig");

const Allocator = std.mem.Allocator;

/// A string-valued JWT claim for test tokens.
pub const Claim = struct {
    name: []const u8,
    value: []const u8,
};

/// Header of the service tokens `@zyncbase/backend` signs.
pub const service_header = "{\"alg\":\"HS256\",\"typ\":\"JWT\",\"kid\":\"zyncbase-service\"}";

/// Build an HS256 JWT. `extra_claims` are appended to the payload as strings.
pub fn createHmacJwt(
    allocator: Allocator,
    secret: []const u8,
    sub: []const u8,
    exp: i64,
    iss: ?[]const u8,
    aud: ?[]const u8,
    extra_claims: []const Claim,
) ![]const u8 {
    return createJwtWithHeader(allocator, "{\"alg\":\"HS256\",\"typ\":\"JWT\"}", secret, sub, exp, iss, aud, extra_claims);
}

/// Like `createHmacJwt` with a caller-chosen header. The signature is always
/// HMAC-SHA256, whatever `alg` the header claims.
pub fn createJwtWithHeader(
    allocator: Allocator,
    header_json: []const u8,
    secret: []const u8,
    sub: []const u8,
    exp: i64,
    iss: ?[]const u8,
    aud: ?[]const u8,
    extra_claims: []const Claim,
) ![]const u8 {
    // 1. Header
    const header_b64 = try base64_utils.urlEncodeAlloc(allocator, header_json);
    defer allocator.free(header_b64);

    // 2. Payload
    var payload_buf = std.ArrayListUnmanaged(u8).empty;
    defer payload_buf.deinit(allocator);
    var w = json_write.Writer{ .buf = &payload_buf, .allocator = allocator };
    try w.beginObject();
    try w.field("sub", sub);
    try w.intField("exp", exp);
    if (iss) |i| {
        try w.field("iss", i);
    }
    if (aud) |a| {
        try w.field("aud", a);
    }
    for (extra_claims) |claim| {
        try w.field(claim.name, claim.value);
    }
    try w.endObject();
    const payload_b64 = try base64_utils.urlEncodeAlloc(allocator, payload_buf.items);
    defer allocator.free(payload_b64);

    // 3. MSG
    const msg = try std.fmt.allocPrint(allocator, "{s}.{s}", .{ header_b64, payload_b64 });
    defer allocator.free(msg);

    // 4. Sign
    var sig_bytes: [32]u8 = undefined;
    std.crypto.auth.hmac.sha2.HmacSha256.create(&sig_bytes, msg, secret);
    const sig_b64 = try base64_utils.urlEncodeAlloc(allocator, &sig_bytes);
    defer allocator.free(sig_b64);

    return try std.fmt.allocPrint(allocator, "{s}.{s}.{s}", .{ header_b64, payload_b64, sig_b64 });
}
