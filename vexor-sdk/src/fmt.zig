//! Stack-bounded formatting helpers.
//!
//! Phase-A found that `std.fmt`'s generic formatter pulls in `compiler_rt`'s
//! big-integer division routines (`__udivei4`/`__umodei4`, ~16 KB frame) which
//! blow through sBPF's 4096-byte stack limit — any `solana.print("{d}", .{x})`
//! fails to compile. These helpers format integers into a caller-provided fixed
//! buffer using only `u64`/`u128` arithmetic (native sBPF ALU ops), so they are
//! safe to call on-chain and never touch the bigint path.

const std = @import("std");
const log = @import("solana_program_sdk").log;

/// Write the decimal representation of `value` into `buf`, returning the slice
/// of `buf` that was written. `buf` must be at least 20 bytes for a full u64.
pub fn u64ToDec(buf: []u8, value: u64) []const u8 {
    if (value == 0) {
        buf[0] = '0';
        return buf[0..1];
    }
    var tmp: [20]u8 = undefined;
    var i: usize = tmp.len;
    var v = value;
    while (v != 0) {
        i -= 1;
        tmp[i] = '0' + @as(u8, @intCast(v % 10));
        v /= 10;
    }
    const written = tmp.len - i;
    @memcpy(buf[0..written], tmp[i..]);
    return buf[0..written];
}

/// Log a label followed by a decimal u64, e.g. `logKv("counter", 42)` emits
/// "counter=42". Uses only a small fixed stack buffer — sBPF-safe.
pub fn logKv(label: []const u8, value: u64) void {
    var buf: [96]u8 = undefined;
    if (label.len + 21 > buf.len) {
        log.log(label);
        return;
    }
    @memcpy(buf[0..label.len], label);
    buf[label.len] = '=';
    const num = u64ToDec(buf[label.len + 1 ..], value);
    log.log(buf[0 .. label.len + 1 + num.len]);
}

test "u64ToDec: basic values" {
    var buf: [20]u8 = undefined;
    try std.testing.expectEqualStrings("0", u64ToDec(&buf, 0));
    try std.testing.expectEqualStrings("7", u64ToDec(&buf, 7));
    try std.testing.expectEqualStrings("42", u64ToDec(&buf, 42));
    try std.testing.expectEqualStrings("1000000", u64ToDec(&buf, 1_000_000));
    try std.testing.expectEqualStrings("18446744073709551615", u64ToDec(&buf, std.math.maxInt(u64)));
}
