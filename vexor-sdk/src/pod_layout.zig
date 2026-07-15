//! Shared "is T a fixed-size, POD-representable type, and how many bytes"
//! logic used by both `borsh.zig` (wire encoding) and `zero_copy.zig`
//! (in-place account views). Factored out here (Phase E, item 3.5) so the two
//! modules can never silently diverge on what counts as fixed-size —
//! previously only `borsh.zig` had this switch, private to that file, and
//! duplicating it in a second module would have been exactly the kind of
//! two-descriptions-of-one-fact drift this SDK's "program IS the IDL"
//! philosophy warns against.
//!
//! Supported: unsigned/signed integers, bool, `enum(u8)` (Borsh's 1-byte
//! ordinal — width-checked, matching `borsh.zig`'s MUST-FIX 5b rule), fixed-
//! length arrays, and structs of the above (recursively, **no padding** —
//! fields are summed in declaration order with zero implicit alignment
//! padding; see `zero_copy.zig`'s module doc for why this deliberately does
//! NOT claim Rust `#[repr(C)]` compatibility). Anything else is a loud
//! `@compileError` naming the offending type, never a silently wrong size.

const std = @import("std");

/// Compile-time byte width of `T`'s POD layout (Borsh-sized, no padding).
/// Triggers a `@compileError` for unsupported/variable-size types (e.g. a
/// data-enum `union(enum)` — those are `borsh.zig`'s own concern, handled via
/// runtime-length-tracking `serialize`/`deserializeCounted`, not this module).
pub fn podSizeOf(comptime T: type) usize {
    return switch (@typeInfo(T)) {
        .int => |i| @divExact(i.bits, 8),
        .bool => 1,
        // Borsh enum = 1-byte ordinal ALWAYS; only enum(u8) is representable.
        .@"enum" => |e| if (e.tag_type == u8) 1 else @compileError(
            "pod_layout: enum " ++ @typeName(T) ++ " must have a u8 tag (Borsh encodes enums as a 1-byte ordinal)",
        ),
        .array => |a| a.len * podSizeOf(a.child),
        .@"struct" => |s| blk: {
            var total: usize = 0;
            inline for (s.fields) |f| total += podSizeOf(f.type);
            break :blk total;
        },
        else => @compileError("pod_layout: unsupported type " ++ @typeName(T)),
    };
}

/// Compile-time assert `T` is POD-compatible (same checks as `podSizeOf`,
/// for a caller that only needs the validation, not the byte count).
pub fn assertPodCompatible(comptime T: type) void {
    _ = podSizeOf(T);
}

const testing = std.testing;

test "pod_layout: podSizeOf matches borsh.zig's historical fixed-type table" {
    try testing.expectEqual(@as(usize, 1), podSizeOf(u8));
    try testing.expectEqual(@as(usize, 2), podSizeOf(u16));
    try testing.expectEqual(@as(usize, 4), podSizeOf(u32));
    try testing.expectEqual(@as(usize, 8), podSizeOf(u64));
    try testing.expectEqual(@as(usize, 16), podSizeOf(u128));
    try testing.expectEqual(@as(usize, 8), podSizeOf(i64));
    try testing.expectEqual(@as(usize, 1), podSizeOf(bool));
    try testing.expectEqual(@as(usize, 1), podSizeOf(enum(u8) { a, b }));
    try testing.expectEqual(@as(usize, 12), podSizeOf([3]u32));
    try testing.expectEqual(@as(usize, 10), podSizeOf(struct { a: u8, b: u64, c: bool }));
}

test "pod_layout: nested struct sums fields with zero implicit padding" {
    const Inner = struct { x: u8, y: u64 };
    const Outer = struct { a: bool, inner: Inner, tail: [2]u8 };
    // a(1) + inner(1+8=9) + tail(2) = 12, NOT a padded 24 a #[repr(C)] layout
    // would produce for the same field types.
    try testing.expectEqual(@as(usize, 12), podSizeOf(Outer));
}
