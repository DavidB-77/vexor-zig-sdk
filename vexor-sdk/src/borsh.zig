//! Minimal, comptime-driven Borsh (de)serialization.
//!
//! Borsh is Solana's canonical binary encoding. This implementation is
//! generated entirely from the Zig type via `@typeInfo` at compile time — the
//! Zig analog of a derive macro — and deliberately avoids `std.fmt`/bigint
//! paths so it stays inside sBPF's stack budget.
//!
//! Supported field types (sufficient for instruction data + simple account
//! layouts): unsigned/signed integers (little-endian), bool (1 byte),
//! `enum(u8)` (encoded as EXACTLY 1 byte — see below), fixed-length arrays,
//! and structs of the above (recursively). Vec/Option/String are intentionally
//! out of scope for Phase B (they require the heap allocator and length
//! prefixes) and are flagged as Phase-C work.
//!
//! **Enum width (framework-study MUST-FIX 5b):** the Borsh spec — and borsh-rs,
//! hence Anchor — serializes an enum as a **1-byte ordinal ALWAYS**, regardless
//! of variant count. An earlier revision of this file encoded the Zig tag-type
//! width (`enum(u32)` → 4 bytes), which is NOT Borsh. The fix chosen here is a
//! `@compileError` on any Borsh-position enum whose tag type is not `u8`: an
//! `enum(u8)` encodes as the single tag byte (spec-conformant), and any wider
//! tag is rejected LOUDLY at compile time instead of silently mis-encoding.

const std = @import("std");

pub const Error = error{
    /// Input buffer ran out before the type was fully decoded.
    BorshTruncated,
    /// Enum tag byte did not match any variant.
    BorshBadEnumTag,
};

/// Compile-time size in bytes of the Borsh encoding of `T` (fixed-size types
/// only). Triggers a `@compileError` for unsupported/variable-size types.
pub fn sizeOf(comptime T: type) usize {
    return switch (@typeInfo(T)) {
        .int => |i| @divExact(i.bits, 8),
        .bool => 1,
        // Borsh enum = 1-byte ordinal ALWAYS; only enum(u8) is representable.
        .@"enum" => |e| if (e.tag_type == u8) 1 else @compileError(
            "borsh: enum " ++ @typeName(T) ++ " must have a u8 tag (Borsh encodes enums as a 1-byte ordinal)",
        ),
        .array => |a| a.len * sizeOf(a.child),
        .@"struct" => |s| blk: {
            var total: usize = 0;
            inline for (s.fields) |f| total += sizeOf(f.type);
            break :blk total;
        },
        else => @compileError("borsh: unsupported type " ++ @typeName(T)),
    };
}

/// Deserialize a value of type `T` from the front of `bytes`. Returns the
/// decoded value; use `deserializeCounted` if you also need the byte count.
pub fn deserialize(comptime T: type, bytes: []const u8) Error!T {
    var offset: usize = 0;
    return readValue(T, bytes, &offset);
}

/// Like `deserialize`, but also returns the number of bytes consumed.
pub fn deserializeCounted(comptime T: type, bytes: []const u8) Error!struct { value: T, consumed: usize } {
    var offset: usize = 0;
    const v = try readValue(T, bytes, &offset);
    return .{ .value = v, .consumed = offset };
}

fn readValue(comptime T: type, bytes: []const u8, offset: *usize) Error!T {
    switch (@typeInfo(T)) {
        .int => {
            const n = sizeOf(T);
            if (offset.* + n > bytes.len) return Error.BorshTruncated;
            const raw = std.mem.readVarInt(T, bytes[offset.* .. offset.* + n], .little);
            offset.* += n;
            return raw;
        },
        .bool => {
            if (offset.* + 1 > bytes.len) return Error.BorshTruncated;
            const b = bytes[offset.*];
            offset.* += 1;
            return b != 0;
        },
        .@"enum" => |e| {
            if (e.tag_type != u8) @compileError(
                "borsh: enum " ++ @typeName(T) ++ " must have a u8 tag (Borsh encodes enums as a 1-byte ordinal)",
            );
            const tag = try readValue(u8, bytes, offset);
            return std.enums.fromInt(T, tag) orelse Error.BorshBadEnumTag;
        },
        .array => |a| {
            var out: T = undefined;
            var i: usize = 0;
            while (i < a.len) : (i += 1) out[i] = try readValue(a.child, bytes, offset);
            return out;
        },
        .@"struct" => |s| {
            var out: T = undefined;
            inline for (s.fields) |f| {
                @field(out, f.name) = try readValue(f.type, bytes, offset);
            }
            return out;
        },
        else => @compileError("borsh: unsupported type " ++ @typeName(T)),
    }
}

/// Serialize `value` into `buf` (must be at least `sizeOf(T)` bytes for
/// fixed-size `T`). Returns the written slice.
pub fn serialize(comptime T: type, value: T, buf: []u8) Error![]const u8 {
    var offset: usize = 0;
    try writeValue(T, value, buf, &offset);
    return buf[0..offset];
}

fn writeValue(comptime T: type, value: T, buf: []u8, offset: *usize) Error!void {
    switch (@typeInfo(T)) {
        .int => {
            const n = comptime sizeOf(T);
            if (offset.* + n > buf.len) return Error.BorshTruncated;
            std.mem.writeInt(T, buf[offset.*..][0..n], value, .little);
            offset.* += n;
        },
        .bool => {
            if (offset.* + 1 > buf.len) return Error.BorshTruncated;
            buf[offset.*] = @intFromBool(value);
            offset.* += 1;
        },
        .@"enum" => |e| {
            if (e.tag_type != u8) @compileError(
                "borsh: enum " ++ @typeName(T) ++ " must have a u8 tag (Borsh encodes enums as a 1-byte ordinal)",
            );
            try writeValue(u8, @intFromEnum(value), buf, offset);
        },
        .array => |a| {
            var i: usize = 0;
            while (i < a.len) : (i += 1) try writeValue(a.child, value[i], buf, offset);
        },
        .@"struct" => |s| {
            inline for (s.fields) |f| try writeValue(f.type, @field(value, f.name), buf, offset);
        },
        else => @compileError("borsh: unsupported type " ++ @typeName(T)),
    }
}

const testing = std.testing;

/// Serialize `v` into a stack buffer then decode it back, asserting identity.
fn roundtrip(comptime T: type, v: T) !T {
    var buf: [sizeOf(T)]u8 = undefined;
    const bytes = try serialize(T, v, &buf);
    try testing.expectEqual(@as(usize, sizeOf(T)), bytes.len);
    return deserialize(T, bytes);
}

// --- sizeOf ----------------------------------------------------------------

test "borsh: sizeOf of every supported fixed type" {
    try testing.expectEqual(@as(usize, 1), sizeOf(u8));
    try testing.expectEqual(@as(usize, 2), sizeOf(u16));
    try testing.expectEqual(@as(usize, 4), sizeOf(u32));
    try testing.expectEqual(@as(usize, 8), sizeOf(u64));
    try testing.expectEqual(@as(usize, 16), sizeOf(u128));
    try testing.expectEqual(@as(usize, 8), sizeOf(i64));
    try testing.expectEqual(@as(usize, 1), sizeOf(bool));
    try testing.expectEqual(@as(usize, 1), sizeOf(enum(u8) { a, b })); // Borsh enum = 1 byte ALWAYS
    try testing.expectEqual(@as(usize, 12), sizeOf([3]u32));
    try testing.expectEqual(@as(usize, 10), sizeOf(struct { a: u8, b: u64, c: bool }));
}

// --- unsigned integers (little-endian) -------------------------------------

test "borsh: unsigned integer round-trips at every width" {
    try testing.expectEqual(@as(u8, 0xAB), try roundtrip(u8, 0xAB));
    try testing.expectEqual(@as(u16, 0xBEEF), try roundtrip(u16, 0xBEEF));
    try testing.expectEqual(@as(u32, 0xDEADBEEF), try roundtrip(u32, 0xDEADBEEF));
    try testing.expectEqual(@as(u64, std.math.maxInt(u64)), try roundtrip(u64, std.math.maxInt(u64)));
    try testing.expectEqual(@as(u128, std.math.maxInt(u128)), try roundtrip(u128, std.math.maxInt(u128)));
    try testing.expectEqual(@as(u64, 0), try roundtrip(u64, 0));
}

test "borsh: unsigned integers are encoded little-endian" {
    var buf: [4]u8 = undefined;
    try testing.expectEqualSlices(u8, &.{ 0xEF, 0xBE, 0xAD, 0xDE }, try serialize(u32, 0xDEADBEEF, &buf));
    var b8: [8]u8 = undefined;
    try testing.expectEqualSlices(u8, &.{ 0x40, 0x42, 0x0f, 0, 0, 0, 0, 0 }, try serialize(u64, 1_000_000, &b8));
}

// --- signed integers (two's-complement, negatives) -------------------------

test "borsh: signed integer round-trips including negatives" {
    try testing.expectEqual(@as(i8, -1), try roundtrip(i8, -1));
    try testing.expectEqual(@as(i8, std.math.minInt(i8)), try roundtrip(i8, std.math.minInt(i8)));
    try testing.expectEqual(@as(i16, -12345), try roundtrip(i16, -12345));
    try testing.expectEqual(@as(i32, -2_000_000_000), try roundtrip(i32, -2_000_000_000));
    try testing.expectEqual(@as(i64, std.math.minInt(i64)), try roundtrip(i64, std.math.minInt(i64)));
    try testing.expectEqual(@as(i128, -1), try roundtrip(i128, -1));
}

test "borsh: negative int is two's-complement little-endian" {
    var buf: [4]u8 = undefined;
    // i32(-1) = 0xFFFFFFFF
    try testing.expectEqualSlices(u8, &.{ 0xFF, 0xFF, 0xFF, 0xFF }, try serialize(i32, -1, &buf));
}

// --- bool ------------------------------------------------------------------

test "borsh: bool round-trips and encodes as a single byte" {
    try testing.expectEqual(true, try roundtrip(bool, true));
    try testing.expectEqual(false, try roundtrip(bool, false));
    var buf: [1]u8 = undefined;
    try testing.expectEqualSlices(u8, &.{1}, try serialize(bool, true, &buf));
    try testing.expectEqualSlices(u8, &.{0}, try serialize(bool, false, &buf));
}

// --- enum ------------------------------------------------------------------

// MUST-FIX 5b regression test: a Borsh enum is ALWAYS exactly 1 byte on the
// wire (the spec's u8 ordinal). enum(u32) — which an earlier revision encoded
// as 4 bytes — is now a compile error, so it cannot appear in a Borsh position.
test "borsh: enum encodes as EXACTLY one byte (Borsh 1-byte ordinal)" {
    const Kind = enum(u8) { init, increment, decrement };
    try testing.expectEqual(@as(usize, 1), sizeOf(Kind));
    var buf: [1]u8 = undefined;
    const bytes = try serialize(Kind, .increment, &buf);
    try testing.expectEqual(@as(usize, 1), bytes.len);
    try testing.expectEqualSlices(u8, &.{1}, bytes);
    try testing.expectEqual(Kind.increment, try deserialize(Kind, bytes));
}

test "borsh: enum discriminant (u8 tag)" {
    const Tag = enum(u8) { a = 0, b = 1, c = 2 };
    try testing.expectEqual(Tag.c, try roundtrip(Tag, .c));
    var buf: [1]u8 = undefined;
    try testing.expectEqualSlices(u8, &.{2}, try serialize(Tag, .c, &buf));
}

test "borsh: enum inside a struct occupies exactly one byte" {
    const Ix = struct { kind: enum(u8) { a, b }, amount: u64 };
    try testing.expectEqual(@as(usize, 9), sizeOf(Ix)); // 1 + 8, NOT 4 + 8
    var buf: [9]u8 = undefined;
    const bytes = try serialize(Ix, .{ .kind = .b, .amount = 2 }, &buf);
    try testing.expectEqual(@as(u8, 1), bytes[0]);
    try testing.expectEqual(@as(u8, 2), bytes[1]); // amount LE starts at byte 1
}

// --- fixed-length arrays ---------------------------------------------------

test "borsh: fixed array of bytes round-trips" {
    const arr = [_]u8{ 1, 2, 3, 4, 5 };
    try testing.expectEqual(arr, try roundtrip([5]u8, arr));
}

test "borsh: fixed array of wider ints round-trips and packs contiguously" {
    const arr = [_]u32{ 0x11111111, 0x22222222, 0x33333333 };
    try testing.expectEqual(arr, try roundtrip([3]u32, arr));
    var buf: [12]u8 = undefined;
    const bytes = try serialize([3]u32, arr, &buf);
    try testing.expectEqual(@as(usize, 12), bytes.len);
    try testing.expectEqual(@as(u8, 0x11), bytes[0]);
    try testing.expectEqual(@as(u8, 0x33), bytes[8]);
}

// --- structs (flat + nested) -----------------------------------------------

test "borsh: struct round-trip" {
    const Ix = struct { tag: u8, amount: u64, flag: bool };
    const original: Ix = .{ .tag = 1, .amount = 1_000_000, .flag = true };
    var buf: [sizeOf(Ix)]u8 = undefined;
    const bytes = try serialize(Ix, original, &buf);
    try testing.expectEqual(@as(usize, 10), bytes.len); // 1 + 8 + 1
    const decoded = try deserialize(Ix, bytes);
    try testing.expectEqual(original.tag, decoded.tag);
    try testing.expectEqual(original.amount, decoded.amount);
    try testing.expectEqual(original.flag, decoded.flag);
}

test "borsh: nested struct round-trips field-order-preserving" {
    const Inner = struct { x: u16, y: i32 };
    const Outer = struct { kind: enum(u8) { a, b }, inner: Inner, tail: [2]u8 };
    const original: Outer = .{ .kind = .b, .inner = .{ .x = 0xABCD, .y = -7 }, .tail = .{ 9, 8 } };
    const decoded = try roundtrip(Outer, original);
    try testing.expectEqual(original.kind, decoded.kind);
    try testing.expectEqual(original.inner.x, decoded.inner.x);
    try testing.expectEqual(original.inner.y, decoded.inner.y);
    try testing.expectEqual(original.tail, decoded.tail);
}

test "borsh: deserializeCounted reports consumed bytes" {
    const Ix = struct { a: u8, b: u32 };
    var buf: [5]u8 = undefined;
    const bytes = try serialize(Ix, .{ .a = 1, .b = 2 }, &buf);
    const r = try deserializeCounted(Ix, bytes);
    try testing.expectEqual(@as(usize, 5), r.consumed);
    try testing.expectEqual(@as(u32, 2), r.value.b);
}

// --- malformed / truncated input -------------------------------------------

test "borsh: truncated integer errors" {
    try testing.expectError(Error.BorshTruncated, deserialize(u64, &.{ 1, 2, 3 }));
    try testing.expectError(Error.BorshTruncated, deserialize(u128, &.{ 1, 2, 3, 4, 5, 6, 7, 8 }));
}

test "borsh: truncated array / struct errors" {
    try testing.expectError(Error.BorshTruncated, deserialize([4]u32, &.{ 1, 2, 3 }));
    const Ix = struct { a: u32, b: u64 };
    try testing.expectError(Error.BorshTruncated, deserialize(Ix, &.{ 1, 2, 3, 4, 5 }));
}

test "borsh: empty input for a non-empty type errors" {
    try testing.expectError(Error.BorshTruncated, deserialize(u8, &.{}));
    try testing.expectError(Error.BorshTruncated, deserialize(bool, &.{}));
}

test "borsh: bad enum tag errors" {
    const Kind = enum(u8) { a, b };
    try testing.expectError(Error.BorshBadEnumTag, deserialize(Kind, &.{9}));
}

test "borsh: serialize into an undersized buffer errors cleanly" {
    var small: [3]u8 = undefined;
    try testing.expectError(Error.BorshTruncated, serialize(u64, 1, &small));
}

// --- documented Phase-C gaps -----------------------------------------------
//
// Vec / Option / String (heap-backed, length-prefixed) are intentionally NOT
// implemented in Phase B — `sizeOf`/`readValue`/`writeValue` raise a
// `@compileError` for any non-fixed-size type, so a program that reaches for
// one fails at COMPILE time (loud) rather than mis-encoding at runtime (silent).
// This is verified by construction: the supported set above is exhaustive for
// the type kinds the switch statements handle (int/bool/enum/array/struct).
