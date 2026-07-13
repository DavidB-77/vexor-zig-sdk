//! Minimal, comptime-driven Borsh (de)serialization.
//!
//! Borsh is Solana's canonical binary encoding. This implementation is
//! generated entirely from the Zig type via `@typeInfo` at compile time — the
//! Zig analog of a derive macro — and deliberately avoids `std.fmt`/bigint
//! paths so it stays inside sBPF's stack budget.
//!
//! Supported field types (sufficient for instruction data + simple account
//! layouts): unsigned/signed integers (little-endian), bool (1 byte),
//! `enum` (encoded as its tag integer), fixed-length arrays, and structs of
//! the above (recursively). Vec/Option/String are intentionally out of scope
//! for Phase B (they require the heap allocator and length prefixes) and are
//! flagged as Phase-C work.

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
        .@"enum" => |e| @divExact(@typeInfo(e.tag_type).int.bits, 8),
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
            const Tag = e.tag_type;
            const tag = try readValue(Tag, bytes, offset);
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
        .@"enum" => |e| try writeValue(e.tag_type, @intFromEnum(value), buf, offset),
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

test "borsh: struct roundtrip" {
    const Ix = struct {
        tag: u8,
        amount: u64,
        flag: bool,
    };
    const original: Ix = .{ .tag = 1, .amount = 1_000_000, .flag = true };
    var buf: [sizeOf(Ix)]u8 = undefined;
    const bytes = try serialize(Ix, original, &buf);
    try std.testing.expectEqual(@as(usize, 10), bytes.len); // 1 + 8 + 1
    const decoded = try deserialize(Ix, bytes);
    try std.testing.expectEqual(original.tag, decoded.tag);
    try std.testing.expectEqual(original.amount, decoded.amount);
    try std.testing.expectEqual(original.flag, decoded.flag);
}

test "borsh: enum discriminant" {
    const Kind = enum(u32) { init, increment, decrement };
    var buf: [4]u8 = undefined;
    const bytes = try serialize(Kind, .increment, &buf);
    try std.testing.expectEqualSlices(u8, &.{ 1, 0, 0, 0 }, bytes);
    try std.testing.expectEqual(Kind.increment, try deserialize(Kind, bytes));
}

test "borsh: truncated input errors" {
    try std.testing.expectError(Error.BorshTruncated, deserialize(u64, &.{ 1, 2, 3 }));
}

test "borsh: bad enum tag errors" {
    const Kind = enum(u8) { a, b };
    try std.testing.expectError(Error.BorshBadEnumTag, deserialize(Kind, &.{9}));
}
