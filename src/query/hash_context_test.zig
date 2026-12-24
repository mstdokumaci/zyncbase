const std = @import("std");

const typed = @import("../typed/types.zig");
const hash_context = @import("hash_context.zig");

const ScalarValue = typed.ScalarValue;
const Value = typed.Value;

fn hashValue(v: Value) u64 {
    var hasher = std.hash.Wyhash.init(0);
    hash_context.hashValue(&hasher, v);
    return hasher.final();
}

// Without length mixing, the tag byte of the next text/binary scalar (\x03/\x05)
// is indistinguishable from the same byte inside the previous string, so these
// unequal arrays fed identical bytes to the hasher (ready-made collisions).
test "hashValue distinguishes arrays whose bytes collide without lengths" {
    var a_text = [_]ScalarValue{ .{ .text = "a" }, .{ .text = "b" } };
    var b_text = [_]ScalarValue{.{ .text = "a\x03b" }};
    const va: Value = .{ .array = &a_text };
    const vb: Value = .{ .array = &b_text };
    try std.testing.expect(!va.eql(vb));
    try std.testing.expect(hashValue(va) != hashValue(vb));

    // Same array length, still ambiguous without per-scalar lengths.
    var a_same = [_]ScalarValue{ .{ .text = "a\x03b" }, .{ .text = "c" } };
    var b_same = [_]ScalarValue{ .{ .text = "a" }, .{ .text = "b\x03c" } };
    const vsa: Value = .{ .array = &a_same };
    const vsb: Value = .{ .array = &b_same };
    try std.testing.expect(!vsa.eql(vsb));
    try std.testing.expect(hashValue(vsa) != hashValue(vsb));

    var a_bin = [_]ScalarValue{ .{ .binary = "a" }, .{ .binary = "b" } };
    var b_bin = [_]ScalarValue{.{ .binary = "a\x05b" }};
    const vba: Value = .{ .array = &a_bin };
    const vbb: Value = .{ .array = &b_bin };
    try std.testing.expect(!vba.eql(vbb));
    try std.testing.expect(hashValue(vba) != hashValue(vbb));
}
