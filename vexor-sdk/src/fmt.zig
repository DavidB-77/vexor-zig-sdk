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

/// Write the decimal representation of a SIGNED `value` into `buf` (a leading
/// '-' for negatives), returning the written slice. `buf` must be at least 21
/// bytes for a full i64. Uses only i64/u64 arithmetic — never the bigint path.
pub fn i64ToDec(buf: []u8, value: i64) []const u8 {
    if (value >= 0) return u64ToDec(buf, @intCast(value));
    buf[0] = '-';
    // Negate in u64 space so i64 minInt (whose positive has no i64 form) works.
    const magnitude = ~@as(u64, @bitCast(value)) +% 1;
    const num = u64ToDec(buf[1..], magnitude);
    return buf[0 .. 1 + num.len];
}

/// Format `label=value` into `buf`, returning the written slice. Pure (no I/O,
/// no `std.fmt`), so it is unit-testable AND sBPF-safe. Falls back to just the
/// label if it would not fit.
pub fn kvInto(buf: []u8, label: []const u8, value: u64) []const u8 {
    if (label.len + 21 > buf.len) return label;
    @memcpy(buf[0..label.len], label);
    buf[label.len] = '=';
    const num = u64ToDec(buf[label.len + 1 ..], value);
    return buf[0 .. label.len + 1 + num.len];
}

/// Log a label followed by a decimal u64, e.g. `logKv("counter", 42)` emits
/// "counter=42". Uses only a small fixed stack buffer — sBPF-safe.
pub fn logKv(label: []const u8, value: u64) void {
    var buf: [96]u8 = undefined;
    log.log(kvInto(&buf, label, value));
}

test "u64ToDec: edge values" {
    var buf: [20]u8 = undefined;
    try std.testing.expectEqualStrings("0", u64ToDec(&buf, 0));
    try std.testing.expectEqualStrings("7", u64ToDec(&buf, 7));
    try std.testing.expectEqualStrings("9", u64ToDec(&buf, 9)); // single-digit boundary
    try std.testing.expectEqualStrings("10", u64ToDec(&buf, 10)); // carry boundary
    try std.testing.expectEqualStrings("99", u64ToDec(&buf, 99));
    try std.testing.expectEqualStrings("100", u64ToDec(&buf, 100));
    try std.testing.expectEqualStrings("42", u64ToDec(&buf, 42));
    try std.testing.expectEqualStrings("1000000", u64ToDec(&buf, 1_000_000));
    try std.testing.expectEqualStrings("18446744073709551615", u64ToDec(&buf, std.math.maxInt(u64)));
}

test "u64ToDec: agrees with std.fmt across a range (correctness cross-check)" {
    // std.fmt is fine to use HERE (host test), and pins u64ToDec's correctness;
    // on-chain the SDK never takes this path (that is the whole point of fmt.zig).
    var mine: [20]u8 = undefined;
    var theirs: [20]u8 = undefined;
    var v: u64 = 0;
    while (v < 2000) : (v += 7) {
        const a = u64ToDec(&mine, v);
        const b = try std.fmt.bufPrint(&theirs, "{d}", .{v});
        try std.testing.expectEqualStrings(b, a);
    }
    // and a few large landmarks
    for ([_]u64{ 999_999_999, 1_000_000_000, std.math.maxInt(u32), std.math.maxInt(u64) }) |x| {
        const a = u64ToDec(&mine, x);
        const b = try std.fmt.bufPrint(&theirs, "{d}", .{x});
        try std.testing.expectEqualStrings(b, a);
    }
}

test "i64ToDec: negatives and signed boundaries" {
    var buf: [21]u8 = undefined;
    try std.testing.expectEqualStrings("0", i64ToDec(&buf, 0));
    try std.testing.expectEqualStrings("7", i64ToDec(&buf, 7));
    try std.testing.expectEqualStrings("-1", i64ToDec(&buf, -1));
    try std.testing.expectEqualStrings("-42", i64ToDec(&buf, -42));
    try std.testing.expectEqualStrings("9223372036854775807", i64ToDec(&buf, std.math.maxInt(i64)));
    try std.testing.expectEqualStrings("-9223372036854775808", i64ToDec(&buf, std.math.minInt(i64)));
}

test "kvInto: composes label=value and handles overflow fallback" {
    var buf: [96]u8 = undefined;
    try std.testing.expectEqualStrings("counter=42", kvInto(&buf, "counter", 42));
    try std.testing.expectEqualStrings("x=18446744073709551615", kvInto(&buf, "x", std.math.maxInt(u64)));
    // Label alone larger than the buffer minus number budget → label fallback.
    var tiny: [8]u8 = undefined;
    try std.testing.expectEqualStrings("toolong", kvInto(&tiny, "toolong", 5));
}
