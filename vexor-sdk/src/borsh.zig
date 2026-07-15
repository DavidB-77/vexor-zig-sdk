//! Minimal, comptime-driven Borsh (de)serialization.
//!
//! Borsh is Solana's canonical binary encoding. This implementation is
//! generated entirely from the Zig type via `@typeInfo` at compile time — the
//! Zig analog of a derive macro — and deliberately avoids `std.fmt`/bigint
//! paths so it stays inside sBPF's stack budget.
//!
//! Supported field types: unsigned/signed integers (little-endian), bool (1
//! byte), `enum(u8)` (encoded as EXACTLY 1 byte — see below), fixed-length
//! arrays, structs of the above (recursively) — the Phase B/C **fixed-size**
//! surface (`sizeOf`/`serialize`/`deserialize`, unchanged, zero-allocation) —
//! **plus, as of Phase D, variable-length types**: `Vec<T>` (a Zig slice
//! `[]const T`/`[]T`), `String` (`borsh.String`, distinct from a raw `[]u8`
//! Vec so the IDL emits `"string"` not `"bytes"`), and `Option<T>` (Zig's
//! native `?T`), including arbitrary nesting (`?[]const String`, etc.) — via
//! `serializedSize`/`serializeInto`/`serializeAlloc`/`deserializeAlloc` (see
//! "Variable-length Borsh" below).
//!
//! **Enum width (framework-study MUST-FIX 5b):** the Borsh spec — and borsh-rs,
//! hence Anchor — serializes an enum as a **1-byte ordinal ALWAYS**, regardless
//! of variant count. An earlier revision of this file encoded the Zig tag-type
//! width (`enum(u32)` → 4 bytes), which is NOT Borsh. The fix chosen here is a
//! `@compileError` on any Borsh-position enum whose tag type is not `u8`: an
//! `enum(u8)` encodes as the single tag byte (spec-conformant), and any wider
//! tag is rejected LOUDLY at compile time instead of silently mis-encoding.
//!
//! ## Variable-length Borsh (Phase D)
//!
//! Wire format — verified against the Borsh reference spec
//! (`github.com/near/borsh`, `README.md` "Specification" section, re-checked
//! 2026-07-14; the same rules borsh-rs, and hence Anchor, implement):
//!
//!   * **`Vec<T>`** = `u32` little-endian element count, then each element
//!     encoded in sequence (no padding between elements).
//!   * **`String`** = UTF-8 bytes, `u32` LE **byte** length (not char count),
//!     then the raw UTF-8 bytes. Wire-identical to `Vec<u8>` — the only
//!     difference is the UTF-8-validity requirement — which is why this SDK
//!     gives it a distinct nominal type (`borsh.String`) rather than reusing
//!     `[]const u8`: two Zig fields of the same slice type would otherwise be
//!     indistinguishable to the comptime IDL mapper (one must emit `"string"`,
//!     the other `"bytes"`).
//!   * **`Option<T>`** = `u8` tag (`0` = `None`, `1` = `Some`), then `T`'s
//!     encoding iff the tag is 1. Represented as Zig's native `?T` — no
//!     wrapper needed, `@typeInfo(T) == .optional` is exactly this shape.
//!
//! Zig-type mapping this SDK uses (the IDL emitter and any caller relies on
//! it):
//!
//!   | Borsh construct     | Zig type                                        |
//!   |----------------------|-------------------------------------------------|
//!   | `Vec<T>` (`T != u8`) | `[]const T` / `[]T` (any slice)                 |
//!   | `Vec<u8>` / `bytes`  | `[]const u8` / `[]u8` (raw byte slice)          |
//!   | `String`             | `borsh.String` (`struct { bytes: []const u8 }`) |
//!   | `Option<T>`          | `?T` (native Zig optional)                      |
//!
//! ## Allocation story (on-chain buffer-based, matching the repo idiom)
//!
//! `sizeOf`/`serialize`/`deserialize` remain exactly as in Phase B/C: fixed
//! size, **zero allocation**, usable in the hottest dispatch path. They now
//! `@compileError` with a message pointing here if `T` contains ANY
//! variable-length field (previously this fell through to the generic
//! "unsupported type" message) — a program reaching for `Vec`/`Option`/
//! `String` via the fixed API still fails LOUD at compile time, never
//! silently.
//!
//! Variable-length types go through `deserializeAlloc`/`serializeAlloc`/
//! `serializeInto`, which take a `std.mem.Allocator` — but decode is
//! allocation-free wherever it can be:
//!
//!   * `[]const u8` (bytes) and `String` decode as a **zero-copy borrowed
//!     slice into the input buffer** (`bytes[offset..offset+len]`) — exactly
//!     the same idiom as `Account.data()` in the base SDK (an in-region
//!     slice, never copied). No allocator call happens for these, even
//!     though the API requires passing one (uniform signature).
//!   * `?T` where `T` needs no allocation itself costs only the 1-byte tag —
//!     no allocator call.
//!   * `Vec<T>` where `T != u8` is the one case that must allocate: Borsh
//!     decodes structs field-by-field (not by reinterpreting raw bytes — see
//!     `readValue` below), so a fresh `[]T` is `allocator.alloc`'d and filled
//!     element-by-element. On-chain, pass the base SDK's bump allocator
//!     (`sol.allocator.allocator`, a 32 KB fixed region at `0x300000000`) —
//!     see `examples/memo` for the pattern.
//!
//! **Documented limit — decode-error partial allocations.** If decoding fails
//! partway through a `Vec<T>` whose elements themselves allocate (e.g.
//! `Vec<Vec<u8>>`), earlier elements' allocations are NOT individually freed
//! (the bump allocator can only reclaim its single most-recent allocation
//! anyway — see `allocator.zig`'s `FixedBufferAllocator.free`). This is a
//! deliberate, documented trade-off, not an oversight: on-chain, an error
//! return aborts the whole instruction and the VM discards its entire heap
//! region regardless of success or failure, so a "leak" here is free — the
//! memory was never going to outlive the instruction. Host/off-chain callers
//! using a leak-detecting allocator (`std.testing.allocator`) should wrap
//! `deserializeAlloc` calls in a `std.heap.ArenaAllocator` and `deinit()` the
//! arena once, rather than expect per-value `free` — see the tests below.
//!
//! **Bound-checked BEFORE allocating.** A `Vec<T>` length prefix is checked
//! against a comptime-known per-element minimum size (`minEncodedSize`)
//! before any `allocator.alloc` call, so a malicious/corrupt oversized length
//! prefix (e.g. `len = 0xFFFFFFFF` against a 40-byte buffer) is rejected as
//! `BorshTruncated` — never attempted as a giant allocation. The same bound
//! applies to raw `bytes`/`String` (checked directly against the remaining
//! byte count — no allocation involved there at all).

const std = @import("std");
const pod_layout = @import("pod_layout.zig");

pub const Error = error{
    /// Input buffer ran out before the type was fully decoded (also covers an
    /// oversized/corrupt length prefix that would read or allocate past the
    /// end of the input).
    BorshTruncated,
    /// Enum tag byte did not match any variant (also used for an `Option`
    /// tag byte that is neither 0 nor 1 — the spec's only two legal values —
    /// and for a data-enum `union(enum)` tag that doesn't match any variant).
    BorshBadEnumTag,
    /// A `String`'s bytes were not valid UTF-8 (Borsh spec requirement; a raw
    /// `Vec<u8>`/`bytes` field has no such requirement).
    BorshInvalidUtf8,
    /// The allocator backing a `Vec<T>` (`T != u8`) decode/encode ran out of
    /// memory (only reachable via the `*Alloc`/`serializeAlloc` API — the
    /// fixed-size `sizeOf`/`serialize`/`deserialize` path never allocates).
    OutOfMemory,
};

/// A Borsh `String`: `u32` LE byte-length prefix + UTF-8 bytes. A distinct
/// (nominal) Zig type from a raw `Vec<u8>`/`[]const u8` — same wire shape,
/// but the IDL mapper needs to tell them apart (`"string"` vs `"bytes"`), and
/// decode validates UTF-8 for `String` but not for raw bytes. Field-name
/// convention (`bytes`) matches the base SDK's `PublicKey { bytes: [32]u8 }`.
pub const String = struct {
    bytes: []const u8 = &.{},

    pub fn eql(a: String, b: String) bool {
        return std.mem.eql(u8, a.bytes, b.bytes);
    }
};

/// True if `T`'s Borsh encoding has a size that depends only on the type, not
/// the value — i.e. no `Vec`/slice, `Option`, or `String` anywhere in it
/// (including nested). Fixed-size types go through the zero-allocation
/// `sizeOf`/`serialize`/`deserialize` path; anything else needs the
/// `*Alloc`/`serializeInto` family below.
pub fn isFixedSize(comptime T: type) bool {
    if (T == String) return false;
    return switch (@typeInfo(T)) {
        .int, .bool => true,
        .@"enum" => true,
        .array => |a| isFixedSize(a.child),
        .@"struct" => |s| blk: {
            inline for (s.fields) |f| {
                if (!isFixedSize(f.type)) break :blk false;
            }
            break :blk true;
        },
        .optional, .pointer => false,
        else => false, // unsupported kinds are rejected (loudly) elsewhere
    };
}

/// Compile-time size in bytes of the Borsh encoding of `T` (fixed-size types
/// only). Triggers a `@compileError` for unsupported/variable-size types —
/// including `Vec`/`Option`/`String` (need `serializedSize` instead, their
/// size depends on the runtime value) and a data-enum `union(enum)` (Phase E,
/// item 5 — a union's WIRE size depends on which variant is ACTIVE, so unlike
/// every other type here it is not a compile-time constant even though each
/// individual variant IS fixed-size; use `deserializeCounted`/`serialize`'s
/// runtime-determined length instead, or `podSizeOf`-per-variant manually if
/// a fixed buffer sized for the largest variant is needed).
///
/// Delegates the plain fixed-type table (int/bool/enum(u8)/array/struct) to
/// `pod_layout.zig` (shared with `zero_copy.zig`, Phase E item 3.5) so the
/// two modules can never silently diverge on what counts as "fixed-size."
pub fn sizeOf(comptime T: type) usize {
    if (@typeInfo(T) == .@"union") @compileError(
        "borsh: sizeOf() is undefined for data-enum " ++ @typeName(T) ++
            " (variant payloads differ in size) — use deserializeCounted/serialize's " ++
            "returned length instead, and pre-size buffers via the LARGEST variant if " ++
            "a fixed buffer is needed (compute with podSizeOf-per-variant manually)",
    );
    if (comptime !isFixedSize(T)) @compileError(
        "borsh: " ++ @typeName(T) ++ " is variable-size (contains a Vec/slice, Option, or String) " ++
            "— sizeOf/serialize/deserialize only support fixed-size types; " ++
            "use serializedSize/serializeInto/serializeAlloc/deserializeAlloc instead",
    );
    return pod_layout.podSizeOf(T);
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
        .void => return {},
        // Data-enum (Phase E, item 5): tag byte (u8 ordinal) followed
        // immediately by the active variant's own Borsh encoding (nothing for
        // a `void` unit variant). Variable-length variant payloads (Vec/
        // Option/String) are OUT of scope for this first cut — a variant
        // field of one of those types falls through to readValueV's own
        // `.@"union"`-less switch and hits its generic "unsupported type"
        // @compileError instead of being silently mis-encoded.
        .@"union" => |u| {
            checkTaggedU8Union(T, u);
            const Tag = u.tag_type.?;
            const tag_byte = try readValue(u8, bytes, offset);
            const tag = std.enums.fromInt(Tag, tag_byte) orelse return Error.BorshBadEnumTag;
            switch (tag) {
                inline else => |t| {
                    const field_name = @tagName(t);
                    inline for (u.fields) |f| {
                        if (comptime std.mem.eql(u8, f.name, field_name)) {
                            const payload = try readValue(f.type, bytes, offset);
                            return @unionInit(T, f.name, payload);
                        }
                    }
                    unreachable; // every Tag variant has a matching union field by construction
                },
            }
        },
        else => @compileError("borsh: unsupported type " ++ @typeName(T)),
    }
}

/// Shared validation for a Borsh data-enum: the union MUST be tagged
/// (`union(enum) {...}` or `union(SomeEnum) {...}`), and the tag enum MUST
/// have a `u8` backing type (Borsh's discriminant is always exactly 1 byte —
/// the same MUST-FIX 5b rule the plain `enum(u8)` path already enforces).
/// Called from BOTH `readValue` and `writeValue` independently (there is no
/// comptime call ordering that guarantees one runs before the other).
fn checkTaggedU8Union(comptime T: type, comptime u: std.builtin.Type.Union) void {
    if (u.tag_type == null) @compileError(
        "borsh: union " ++ @typeName(T) ++ " must be a TAGGED union (`union(enum) {...}` or " ++
            "`union(SomeEnum) {...}`) to have a Borsh encoding — a bare `union {...}` has no tag",
    );
    if (@typeInfo(u.tag_type.?).@"enum".tag_type != u8) @compileError(
        "borsh: union " ++ @typeName(T) ++ "'s tag enum must have a u8 tag " ++
            "(Borsh data-enum discriminant is always 1 byte) — same rule as a bare enum",
    );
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
            const n = comptime pod_layout.podSizeOf(T);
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
        .void => {},
        // Data-enum (Phase E, item 5): mirror of the readValue case above —
        // `switch (value) { inline else => |payload, tag| ... }` gives BOTH
        // the active payload and its comptime tag from one construct.
        .@"union" => |u| {
            checkTaggedU8Union(T, u);
            switch (value) {
                inline else => |payload, tag| {
                    try writeValue(u8, @intFromEnum(tag), buf, offset);
                    try writeValue(@TypeOf(payload), payload, buf, offset);
                },
            }
        },
        else => @compileError("borsh: unsupported type " ++ @typeName(T)),
    }
}

// ---------------------------------------------------------------------------
// Variable-length Borsh (Phase D): Vec<T> (slices), Option<T> (`?T`), String.
// See the module doc comment ("Variable-length Borsh" / "Allocation story")
// for the wire format and the allocation policy these implement.
// ---------------------------------------------------------------------------

/// Minimum possible Borsh-encoded byte size of ANY value of type `T` — used
/// to reject an absurd (attacker-controlled or corrupt) `Vec<T>` length
/// prefix BEFORE allocating, without needing to know the actual runtime size.
/// E.g. `minEncodedSize(u64) == 8`, so a declared `Vec<u64>` length of 1000
/// against a 40-byte remaining buffer is rejected immediately (1000 * 8 >
/// 40), never handed to the allocator.
fn minEncodedSize(comptime T: type) usize {
    if (T == String) return 4; // empty string: just the u32 length prefix
    return switch (@typeInfo(T)) {
        .int => |i| @divExact(i.bits, 8),
        .bool => 1,
        .@"enum" => 1,
        .array => |a| a.len * minEncodedSize(a.child),
        .@"struct" => |s| blk: {
            var total: usize = 0;
            inline for (s.fields) |f| total += minEncodedSize(f.type);
            break :blk total;
        },
        .optional => 1, // at minimum, just the `None` tag byte
        .pointer => 4, // at minimum, just an empty Vec's length prefix
        else => 0,
    };
}

/// Runtime-computed Borsh-encoded size of `value` — needed for variable-size
/// `T` (the size depends on the value's actual `Vec`/`String` lengths and
/// which `Option` arms are populated, not just the type). For fixed-size `T`
/// this equals `sizeOf(T)`. Use this to size a buffer before `serializeInto`,
/// or let `serializeAlloc` do it for you.
pub fn serializedSize(comptime T: type, value: T) usize {
    if (comptime isFixedSize(T)) return sizeOf(T);
    if (comptime T == String) return 4 + value.bytes.len;
    return switch (@typeInfo(T)) {
        .optional => |o| if (value) |v| 1 + serializedSize(o.child, v) else 1,
        .pointer => |p| blk: {
            if (p.size != .slice) @compileError("borsh: unsupported pointer type " ++ @typeName(T));
            var total: usize = 4; // u32 LE element count
            for (value) |el| total += serializedSize(p.child, el);
            break :blk total;
        },
        .@"struct" => |s| blk: {
            var total: usize = 0;
            inline for (s.fields) |f| total += serializedSize(f.type, @field(value, f.name));
            break :blk total;
        },
        .array => |a| blk: {
            var total: usize = 0;
            for (value) |el| total += serializedSize(a.child, el);
            break :blk total;
        },
        .int, .bool, .@"enum" => sizeOf(T),
        else => @compileError("borsh: unsupported type " ++ @typeName(T)),
    };
}

/// Serialize `value` (any Borsh type — fixed OR variable-length) into `buf`.
/// `buf` must be at least `serializedSize(T, value)` bytes. Returns the
/// written slice. Unlike `deserializeAlloc`, encoding never needs an
/// allocator: the caller already owns `value`, so writing it out is a pure
/// buffer-fill.
pub fn serializeInto(comptime T: type, value: T, buf: []u8) Error![]const u8 {
    var offset: usize = 0;
    try writeValueV(T, value, buf, &offset);
    return buf[0..offset];
}

/// Like `serializeInto`, but allocates the exactly-sized output buffer via
/// `allocator` (sized with `serializedSize` first). Returns owned bytes.
pub fn serializeAlloc(comptime T: type, value: T, allocator: std.mem.Allocator) Error![]u8 {
    const n = serializedSize(T, value);
    const buf = try allocator.alloc(u8, n);
    errdefer allocator.free(buf);
    const written = try serializeInto(T, value, buf);
    std.debug.assert(written.len == n);
    return buf[0..written.len];
}

fn writeBytesWithLen(bytes: []const u8, buf: []u8, offset: *usize) Error!void {
    if (bytes.len > std.math.maxInt(u32)) return Error.BorshTruncated; // cannot represent in a u32 prefix
    try writeValue(u32, @intCast(bytes.len), buf, offset);
    if (offset.* + bytes.len > buf.len) return Error.BorshTruncated;
    @memcpy(buf[offset.* ..][0..bytes.len], bytes);
    offset.* += bytes.len;
}

/// The variable-length-aware sibling of `writeValue`: handles everything
/// `writeValue` does (delegated for `int`/`bool`/`enum`) PLUS `Vec`/slices,
/// `Option`, `String`, and structs/arrays that nest any of those.
fn writeValueV(comptime T: type, value: T, buf: []u8, offset: *usize) Error!void {
    if (comptime T == String) {
        try writeBytesWithLen(value.bytes, buf, offset);
        return;
    }
    switch (@typeInfo(T)) {
        .int, .bool, .@"enum" => try writeValue(T, value, buf, offset),
        .optional => |o| {
            if (value) |v| {
                try writeValueV(u8, 1, buf, offset);
                try writeValueV(o.child, v, buf, offset);
            } else {
                try writeValueV(u8, 0, buf, offset);
            }
        },
        .pointer => |p| {
            if (p.size != .slice) @compileError("borsh: unsupported pointer type " ++ @typeName(T));
            if (p.child == u8) {
                try writeBytesWithLen(value, buf, offset);
            } else {
                if (value.len > std.math.maxInt(u32)) return Error.BorshTruncated;
                try writeValueV(u32, @intCast(value.len), buf, offset);
                for (value) |el| try writeValueV(p.child, el, buf, offset);
            }
        },
        .@"struct" => |s| {
            inline for (s.fields) |f| try writeValueV(f.type, @field(value, f.name), buf, offset);
        },
        .array => |a| {
            for (value) |el| try writeValueV(a.child, el, buf, offset);
        },
        else => @compileError("borsh: unsupported type " ++ @typeName(T)),
    }
}

fn readBytesWithLen(bytes: []const u8, offset: *usize) Error![]const u8 {
    const len: usize = try readValue(u32, bytes, offset);
    if (offset.* > bytes.len or len > bytes.len - offset.*) return Error.BorshTruncated;
    const out = bytes[offset.* .. offset.* + len];
    offset.* += len;
    return out;
}

/// Deserialize any Borsh type `T` (fixed OR variable-length) from the front
/// of `bytes`, using `allocator` for any `Vec<T>` (`T != u8`) it contains.
/// `[]const u8`/`String` decode as zero-copy slices borrowed from `bytes` —
/// no allocation. See the module doc comment for the full allocation policy
/// (including the documented decode-error partial-allocation trade-off).
pub fn deserializeAlloc(comptime T: type, bytes: []const u8, allocator: std.mem.Allocator) Error!T {
    var offset: usize = 0;
    return readValueV(T, bytes, &offset, allocator);
}

/// Like `deserializeAlloc`, but also returns the number of bytes consumed.
pub fn deserializeAllocCounted(
    comptime T: type,
    bytes: []const u8,
    allocator: std.mem.Allocator,
) Error!struct { value: T, consumed: usize } {
    var offset: usize = 0;
    const v = try readValueV(T, bytes, &offset, allocator);
    return .{ .value = v, .consumed = offset };
}

/// The variable-length-aware sibling of `readValue`: handles everything
/// `readValue` does (delegated for `int`/`bool`/`enum`) PLUS `Vec`/slices,
/// `Option`, `String`, and structs/arrays that nest any of those.
fn readValueV(comptime T: type, bytes: []const u8, offset: *usize, allocator: std.mem.Allocator) Error!T {
    if (comptime T == String) {
        const raw = try readBytesWithLen(bytes, offset);
        if (!std.unicode.utf8ValidateSlice(raw)) return Error.BorshInvalidUtf8;
        return .{ .bytes = raw };
    }
    switch (@typeInfo(T)) {
        .int, .bool, .@"enum" => return try readValue(T, bytes, offset),
        .optional => |o| {
            const tag = try readValue(u8, bytes, offset);
            return switch (tag) {
                0 => null,
                1 => try readValueV(o.child, bytes, offset, allocator),
                else => Error.BorshBadEnumTag, // Option tag must be 0 (None) or 1 (Some)
            };
        },
        .pointer => |p| {
            if (p.size != .slice) @compileError("borsh: unsupported pointer type " ++ @typeName(T));
            if (p.child == u8) {
                return try readBytesWithLen(bytes, offset); // zero-copy borrow, no allocation
            }
            const len: usize = try readValue(u32, bytes, offset);
            // Bound-check BEFORE allocating (see minEncodedSize doc comment):
            // reject an oversized/malicious length prefix without ever
            // touching the allocator.
            if (offset.* > bytes.len) return Error.BorshTruncated;
            const remaining = bytes.len - offset.*;
            const min_el = minEncodedSize(p.child);
            if (min_el > 0 and len > remaining / min_el) return Error.BorshTruncated;
            const out = try allocator.alloc(p.child, len);
            var i: usize = 0;
            while (i < len) : (i += 1) out[i] = try readValueV(p.child, bytes, offset, allocator);
            return out;
        },
        .@"struct" => |s| {
            var out: T = undefined;
            inline for (s.fields) |f| {
                @field(out, f.name) = try readValueV(f.type, bytes, offset, allocator);
            }
            return out;
        },
        .array => |a| {
            var out: T = undefined;
            var i: usize = 0;
            while (i < a.len) : (i += 1) out[i] = try readValueV(a.child, bytes, offset, allocator);
            return out;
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

// --- documented Phase-C gap, closed in Phase D ------------------------------
//
// Vec / Option / String were intentionally NOT implemented through Phase C —
// `sizeOf`/`readValue`/`writeValue` (the FIXED-size path) still raise a
// `@compileError` for any variable-size type, so a program that reaches for
// one via the fixed API fails at COMPILE time (loud), never a silent
// mis-encode. Phase D adds the variable-length path below
// (`serializedSize`/`serializeInto`/`serializeAlloc`/`deserializeAlloc`),
// exercised by the KATs and negative tests that follow.

// =============================================================================
// Phase D: variable-length Borsh (Vec/Option/String) — KATs + round-trips +
// negative tests.
//
// KAT provenance: byte vectors below are hand-derived from the Borsh
// reference specification (`github.com/near/borsh`, README.md
// "Specification" section, re-verified via `gh`/WebFetch 2026-07-14 against
// the SAME spec borsh-rs — and therefore Anchor — implements):
//   Vec<T>   = u32 LE element count, then each element's encoding in order.
//   String   = u32 LE UTF-8 byte length, then the raw UTF-8 bytes.
//   Option<T>= u8 tag (0 = None, 1 = Some), then T's encoding iff tag == 1.
// These are the same three rules `ZIG-SDK-FRAMEWORK-COMPATIBILITY-AND-
// DIFFERENTIATION-2026-07-13.md` §1b cites for the client-interop contract.
// =============================================================================

// --- isFixedSize / sizeOf gating --------------------------------------------

test "borsh: isFixedSize is false for Vec/Option/String and true otherwise" {
    try testing.expect(isFixedSize(u64));
    try testing.expect(isFixedSize(struct { a: u8, b: [4]u32 }));
    try testing.expect(!isFixedSize(String));
    try testing.expect(!isFixedSize([]const u8));
    try testing.expect(!isFixedSize([]const u32));
    try testing.expect(!isFixedSize(?u64));
    try testing.expect(!isFixedSize(struct { a: u8, s: String })); // nested
    try testing.expect(!isFixedSize(struct { v: []const u8 })); // nested
}

// --- Vec<T> (T != u8): allocator-backed decode ------------------------------

test "borsh: Vec<u32> KAT — [1,2,3] per the Borsh spec formula" {
    // len=3 (u32 LE) then 3 * u32 LE elements: 01 00 00 00 | 02 00 00 00 | 03 00 00 00
    const want = [_]u8{ 3, 0, 0, 0, 1, 0, 0, 0, 2, 0, 0, 0, 3, 0, 0, 0 };
    const bytes = [_]u32{ 1, 2, 3 };
    var buf: [16]u8 = undefined;
    const out = try serializeInto([]const u32, &bytes, &buf);
    try testing.expectEqualSlices(u8, &want, out);
    try testing.expectEqual(@as(usize, 16), serializedSize([]const u32, &bytes));
}

test "borsh: Vec<u32> round-trips through the allocator path" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const original = [_]u32{ 10, 20, 30, 40 };
    const encoded = try serializeAlloc([]const u32, &original, arena.allocator());
    const decoded = try deserializeAlloc([]const u32, encoded, arena.allocator());
    try testing.expectEqualSlices(u32, &original, decoded);
}

test "borsh: empty Vec<u32> round-trips as just the zero length prefix" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const empty: []const u32 = &.{};
    const encoded = try serializeAlloc([]const u32, empty, arena.allocator());
    try testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0 }, encoded);
    const decoded = try deserializeAlloc([]const u32, encoded, arena.allocator());
    try testing.expectEqual(@as(usize, 0), decoded.len);
}

test "borsh: Vec<struct> (nested fixed-size elements) round-trips" {
    const Point = struct { x: i32, y: i32 };
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const original = [_]Point{ .{ .x = 1, .y = -1 }, .{ .x = 2, .y = -2 } };
    const encoded = try serializeAlloc([]const Point, &original, arena.allocator());
    try testing.expectEqual(@as(usize, 4 + 2 * 8), encoded.len);
    const decoded = try deserializeAlloc([]const Point, encoded, arena.allocator());
    try testing.expectEqual(original[0].x, decoded[0].x);
    try testing.expectEqual(original[1].y, decoded[1].y);
}

// --- Vec<u8> / bytes: zero-copy decode --------------------------------------

test "borsh: Vec<u8> (bytes) KAT and zero-copy decode borrows the input slice" {
    // "AB" as raw bytes: len=2 (u32 LE) + 0x41 0x42
    const want = [_]u8{ 2, 0, 0, 0, 0x41, 0x42 };
    var buf: [6]u8 = undefined;
    const raw = [_]u8{ 0x41, 0x42 };
    const out = try serializeInto([]const u8, &raw, &buf);
    try testing.expectEqualSlices(u8, &want, out);

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const decoded = try deserializeAlloc([]const u8, &want, arena.allocator());
    try testing.expectEqualSlices(u8, &raw, decoded);
    // Zero-copy: the decoded slice points INTO `want`, not a fresh allocation.
    try testing.expectEqual(@intFromPtr(want[4..].ptr), @intFromPtr(decoded.ptr));
}

// --- String ------------------------------------------------------------------

test "borsh: String KAT — \"hi\" per the Borsh spec formula (u32 LE len + UTF-8)" {
    // "hi" = 2 bytes: len=2 (u32 LE) + 0x68 0x69
    const want = [_]u8{ 2, 0, 0, 0, 'h', 'i' };
    var buf: [6]u8 = undefined;
    const s: String = .{ .bytes = "hi" };
    const out = try serializeInto(String, s, &buf);
    try testing.expectEqualSlices(u8, &want, out);
    try testing.expectEqual(@as(usize, 6), serializedSize(String, s));
}

test "borsh: empty String round-trips as just the zero length prefix" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const s: String = .{ .bytes = "" };
    const encoded = try serializeAlloc(String, s, arena.allocator());
    try testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0 }, encoded);
    const decoded = try deserializeAlloc(String, encoded, arena.allocator());
    try testing.expect(decoded.eql(s));
}

test "borsh: String decode is zero-copy (borrows the input slice, no allocator call)" {
    const bytes = [_]u8{ 3, 0, 0, 0, 'f', 'o', 'o' };
    // A failing_allocator would trip an assertion if this path ever allocated.
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const decoded = try deserializeAlloc(String, &bytes, arena.allocator());
    try testing.expectEqualStrings("foo", decoded.bytes);
    try testing.expectEqual(@intFromPtr(bytes[4..].ptr), @intFromPtr(decoded.bytes.ptr));
}

test "borsh: String rejects invalid UTF-8" {
    // len=1 (u32 LE) + 0xFF (not valid UTF-8 on its own).
    const bytes = [_]u8{ 1, 0, 0, 0, 0xFF };
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectError(Error.BorshInvalidUtf8, deserializeAlloc(String, &bytes, arena.allocator()));
}

// --- Option<T> ---------------------------------------------------------------

test "borsh: Option<u64> KAT — None per the Borsh spec formula (0)" {
    var buf: [1]u8 = undefined;
    const none: ?u64 = null;
    const out = try serializeInto(?u64, none, &buf);
    try testing.expectEqualSlices(u8, &.{0}, out);
    try testing.expectEqual(@as(usize, 1), serializedSize(?u64, none));
}

test "borsh: Option<u64> KAT — Some(7) per the Borsh spec formula (1 ++ 7 LE)" {
    var buf: [9]u8 = undefined;
    const some: ?u64 = 7;
    const out = try serializeInto(?u64, some, &buf);
    try testing.expectEqualSlices(u8, &.{ 1, 7, 0, 0, 0, 0, 0, 0, 0 }, out);
    try testing.expectEqual(@as(usize, 9), serializedSize(?u64, some));
}

test "borsh: Option<T> round-trips both arms" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const none: ?u32 = null;
    const enc_none = try serializeAlloc(?u32, none, arena.allocator());
    try testing.expectEqual(@as(?u32, null), try deserializeAlloc(?u32, enc_none, arena.allocator()));

    const some: ?u32 = 42;
    const enc_some = try serializeAlloc(?u32, some, arena.allocator());
    try testing.expectEqual(@as(?u32, 42), try deserializeAlloc(?u32, enc_some, arena.allocator()));
}

test "borsh: Option<T> tag other than 0/1 is a bad-tag error, never silently coerced" {
    const bytes = [_]u8{2};
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectError(Error.BorshBadEnumTag, deserializeAlloc(?u64, &bytes, arena.allocator()));
}

// --- nesting: Vec<String>, Option<Vec<u8>>, Option<String>, struct of all ---

test "borsh: Vec<String> (nesting) round-trips" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const original = [_]String{ .{ .bytes = "a" }, .{ .bytes = "bb" }, .{ .bytes = "" } };
    const encoded = try serializeAlloc([]const String, &original, arena.allocator());
    const decoded = try deserializeAlloc([]const String, encoded, arena.allocator());
    try testing.expectEqual(@as(usize, 3), decoded.len);
    try testing.expectEqualStrings("a", decoded[0].bytes);
    try testing.expectEqualStrings("bb", decoded[1].bytes);
    try testing.expectEqualStrings("", decoded[2].bytes);
}

test "borsh: Option<Vec<u8>> (nesting) round-trips both arms" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const some: ?[]const u8 = "hello";
    const enc = try serializeAlloc(?[]const u8, some, arena.allocator());
    const dec = try deserializeAlloc(?[]const u8, enc, arena.allocator());
    try testing.expectEqualSlices(u8, "hello", dec.?);

    const none: ?[]const u8 = null;
    const enc2 = try serializeAlloc(?[]const u8, none, arena.allocator());
    try testing.expectEqual(@as(usize, 1), enc2.len);
    try testing.expectEqual(@as(?[]const u8, null), try deserializeAlloc(?[]const u8, enc2, arena.allocator()));
}

test "borsh: struct mixing fixed + Vec + Option + String fields round-trips" {
    const Mixed = struct {
        id: u32,
        name: String,
        tags: []const u8,
        scores: []const u32,
        referrer: ?u64,
    };
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const original: Mixed = .{
        .id = 7,
        .name = .{ .bytes = "vexor" },
        .tags = "tag",
        .scores = &.{ 100, 200, 300 },
        .referrer = 999,
    };
    const encoded = try serializeAlloc(Mixed, original, arena.allocator());
    const decoded = try deserializeAlloc(Mixed, encoded, arena.allocator());
    try testing.expectEqual(original.id, decoded.id);
    try testing.expectEqualStrings("vexor", decoded.name.bytes);
    try testing.expectEqualSlices(u8, "tag", decoded.tags);
    try testing.expectEqualSlices(u32, &.{ 100, 200, 300 }, decoded.scores);
    try testing.expectEqual(@as(?u64, 999), decoded.referrer);
}

// --- negative tests: truncated, oversized length prefix, nested truncation -

test "borsh: Vec<u32> truncated mid-element errors" {
    // len=2 declared, but only one full u32 element follows.
    const bytes = [_]u8{ 2, 0, 0, 0, 1, 0, 0, 0 };
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectError(Error.BorshTruncated, deserializeAlloc([]const u32, &bytes, arena.allocator()));
}

test "borsh: Vec<u32> with an oversized length prefix is rejected BEFORE allocating" {
    // len = 0xFFFFFFFF against a 4-byte remaining buffer: minEncodedSize(u32)=4,
    // so this must be rejected by the bound check, never handed to alloc().
    const bytes = [_]u8{ 0xFF, 0xFF, 0xFF, 0xFF, 0, 0, 0, 0 };
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectError(Error.BorshTruncated, deserializeAlloc([]const u32, &bytes, arena.allocator()));
}

test "borsh: bytes/String with an oversized length prefix errors without allocating" {
    // len = 0xFFFFFFFF, zero bytes follow.
    const bytes = [_]u8{ 0xFF, 0xFF, 0xFF, 0xFF };
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectError(Error.BorshTruncated, deserializeAlloc([]const u8, &bytes, arena.allocator()));
    try testing.expectError(Error.BorshTruncated, deserializeAlloc(String, &bytes, arena.allocator()));
}

test "borsh: nested truncation — Vec<String> whose second element's String is truncated" {
    // Vec len=2, first String "a" (len=1,'a'), second String declares len=5 but
    // only 1 byte follows.
    const bytes = [_]u8{
        2, 0, 0, 0, // vec len = 2
        1, 0, 0, 0, 'a', // element 0: String "a"
        5, 0, 0, 0, 'b', // element 1: String claims len=5, only 1 byte present
    };
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectError(Error.BorshTruncated, deserializeAlloc([]const String, &bytes, arena.allocator()));
}

test "borsh: empty input for a String/Vec (missing length prefix) errors" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectError(Error.BorshTruncated, deserializeAlloc(String, &.{}, arena.allocator()));
    try testing.expectError(Error.BorshTruncated, deserializeAlloc([]const u32, &.{}, arena.allocator()));
}

test "borsh: serializeInto into an undersized buffer for a variable type errors cleanly" {
    var small: [2]u8 = undefined;
    const s: String = .{ .bytes = "hello" };
    try testing.expectError(Error.BorshTruncated, serializeInto(String, s, &small));
}

test "borsh: deserializeAllocCounted reports consumed bytes for a variable type" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const bytes = [_]u8{ 2, 0, 0, 0, 'h', 'i', 0xAA, 0xBB }; // String "hi" + 2 trailing bytes
    const r = try deserializeAllocCounted(String, &bytes, arena.allocator());
    try testing.expectEqualStrings("hi", r.value.bytes);
    try testing.expectEqual(@as(usize, 6), r.consumed);
}

test "borsh: sizeOf/serialize/deserialize @compileError-guard variable types (isFixedSize proves it)" {
    // sizeOf(String) etc. would be a COMPILE error (that's the point — see the
    // module doc comment); we can't assert a compile error at runtime, so this
    // test instead pins the invariant sizeOf's guard is built on.
    try testing.expect(!isFixedSize(String));
    try testing.expect(!isFixedSize([]const u8));
    try testing.expect(!isFixedSize(?u32));
}

// =============================================================================
// Phase E, item 5: data-enum Borsh (`union(enum)`). Wire format: a 1-byte tag
// (the variant's 0-based ordinal, same rule as a bare `enum(u8)`) followed
// immediately by the active variant's own Borsh encoding — nothing for a
// `void` unit variant. Scope: variant payloads are FIXED-SIZE only for this
// first cut (a variant containing a Vec/Option/String is a documented
// follow-up, not silently mis-encoded — it hits the generic "unsupported
// type" @compileError in readValueV/writeValueV, which have no `.@"union"`
// case). KAT provenance: hand-derived from the same Borsh spec section
// borsh.zig's enum handling already cites (github.com/near/borsh) — a data
// enum is just "tag then payload," no new external citation needed.
//
// **Zig syntax note:** `union(enum) {...}` (no explicit backing enum) auto-
// generates a tag enum with the SMALLEST integer width that fits the variant
// count (e.g. `u2` for 3 variants) — NOT `u8`. Every test below therefore
// declares its OWN `enum(u8)` and writes `union(Tag) {...}`, exactly the
// `union(SomeEnum)` form `checkTaggedU8Union`'s error message points a caller
// at. This mirrors the identical rule the plain (non-data) `enum(u8)` path
// already enforces one level up (MUST-FIX 5b) — same width rule, one level
// deeper.
// =============================================================================

test "borsh: unit-only data enum round-trips byte-identically to a bare enum(u8)" {
    const Tag = enum(u8) { a, b, c };
    const Cmd = union(Tag) { a: void, b: void, c: void };
    var buf: [1]u8 = undefined;
    const bytes = try serialize(Cmd, .b, &buf);
    try testing.expectEqualSlices(u8, &.{1}, bytes);
    const decoded = try deserialize(Cmd, bytes);
    try testing.expect(decoded == .b);
}

test "borsh: single-payload variant KAT — unit tag [0], payload tag [1, u64 LE]" {
    const Tag = enum(u8) { unit, amount };
    const Op = union(Tag) { unit: void, amount: u64 };
    var buf: [9]u8 = undefined;

    const unit_bytes = try serialize(Op, .unit, &buf);
    try testing.expectEqualSlices(u8, &.{0}, unit_bytes);

    const amount_bytes = try serialize(Op, .{ .amount = 0x0102030405060708 }, &buf);
    try testing.expectEqualSlices(u8, &.{ 1, 0x08, 0x07, 0x06, 0x05, 0x04, 0x03, 0x02, 0x01 }, amount_bytes);

    const decoded = try deserialize(Op, amount_bytes);
    try testing.expectEqual(@as(u64, 0x0102030405060708), decoded.amount);
}

test "borsh: struct-like variant preserves field declaration order" {
    const Tag = enum(u8) { origin, point };
    const Shape = union(Tag) { origin: void, point: struct { x: u8, y: u16 } };
    var buf: [4]u8 = undefined;
    const bytes = try serialize(Shape, .{ .point = .{ .x = 5, .y = 0x0102 } }, &buf);
    // tag(1) + x(1) + y LE(2) = 4 bytes.
    try testing.expectEqualSlices(u8, &.{ 1, 5, 0x02, 0x01 }, bytes);
    const decoded = try deserialize(Shape, bytes);
    try testing.expectEqual(@as(u8, 5), decoded.point.x);
    try testing.expectEqual(@as(u16, 0x0102), decoded.point.y);
}

test "borsh: nested data enum (a union variant whose payload is itself a union) round-trips" {
    const InnerTag = enum(u8) { off, level };
    const Inner = union(InnerTag) { off: void, level: u8 };
    const OuterTag = enum(u8) { nothing, inner };
    const Outer = union(OuterTag) { nothing: void, inner: Inner };
    var buf: [3]u8 = undefined;
    const bytes = try serialize(Outer, .{ .inner = .{ .level = 7 } }, &buf);
    // tag(Outer.inner=1), tag(Inner.level=1), 7 — 3 bytes total.
    try testing.expectEqualSlices(u8, &.{ 1, 1, 7 }, bytes);
    const decoded = try deserialize(Outer, bytes);
    try testing.expectEqual(@as(u8, 7), decoded.inner.level);
}

test "borsh: data-enum bad tag byte errors (mirrors the bare-enum bad-tag KAT)" {
    const Tag = enum(u8) { a, b, c };
    const Kind = union(Tag) { a: void, b: void, c: void };
    try testing.expectError(Error.BorshBadEnumTag, deserialize(Kind, &.{99}));
}

test "borsh: sizeOf() on a data-enum is a @compileError, not a wrong number" {
    // Cannot assert a @compileError at runtime (same mechanics gap noted for
    // isFixedSize above); this test documents and pins the WORKAROUND instead
    // — deserializeCounted's runtime-determined `consumed` length, which is
    // what a caller needing "how many bytes did this decode use" reaches for
    // in place of sizeOf(UnionType).
    const Tag = enum(u8) { unit, amount };
    const Op = union(Tag) { unit: void, amount: u64 };
    var buf: [9]u8 = undefined;
    const bytes = try serialize(Op, .{ .amount = 1 }, &buf);
    const r = try deserializeCounted(Op, bytes);
    try testing.expectEqual(@as(usize, 9), r.consumed);
    // `sizeOf(Op)` itself would fail to compile — verified by inspection (see
    // the module doc comment / sizeOf's `.@"union"` guard above), not by a
    // runtime assertion Zig's test harness has no mechanism to express.
}

// The following two @compileError paths (untagged union, non-u8-tagged
// union) are, per the same mechanics gap, manually verified rather than
// asserted by a runtime test — attempting either as a real KAT would itself
// fail to compile the test file. Left as documentation:
//
//   union { a: u8, b: u16 }        -> "must be a TAGGED union" @compileError
//   union(enum(u32)) { a, b }      -> "tag enum must have a u8 tag" @compileError
//   (Zig disallows `union(enum(u32)) {...}` shorthand outright — the
//   equivalent construction is a NAMED `enum(u32)` used as `union(Tag)`.)
//
// (checkTaggedU8Union above is the single source both readValue and
// writeValue call, so there is exactly one place this is enforced.)
