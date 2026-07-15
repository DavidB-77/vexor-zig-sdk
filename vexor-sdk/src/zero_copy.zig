//! Zero-copy account views: typed, in-place read/write over `acc.data()`, no
//! copy either direction. The Zig analog of Anchor's `#[account(zero_copy)]`
//! + `AccountLoader<T>` — and the DEFAULT (not opt-in) mode Pinocchio uses
//! for every account.
//!
//! ## Motivation
//!
//! `Account.data()` (`solana-program-sdk-zig/src/account.zig`) already
//! returns a zero-copy slice directly into the input region — the base SDK
//! never copies account data anywhere (unlike Anchor's `Account<T>`, which
//! Borsh-deserializes into an OWNED Rust value on every `try_from`, then
//! re-serializes on drop — a real CU cost this SDK doesn't pay). What was
//! MISSING is a **typed** zero-copy view: `View(T, disc_len)` below closes
//! that gap with a comptime-generated accessor type that reads AND writes
//! directly against `acc.data()`'s bytes.
//!
//! ## Why NOT `@ptrCast`
//!
//! The obvious-looking implementation — `@ptrCast(*T, acc.data()[disc_len..].ptr)`
//! returning `*T` directly — has a real correctness risk on sBPF: the input
//! region's account data is only guaranteed 8-byte aligned at each account's
//! header boundary, NOT aligned to whatever `T` itself might need (e.g. a
//! `T` containing a `u128` field wants 16-byte alignment). A naive `@ptrCast`
//! to a `*T` whose fields need stricter alignment than the input region
//! guarantees is undefined behavior in Zig even though sBPF's ISA tolerates
//! unaligned loads at the hardware level. **`View(T, disc_len)` therefore
//! NEVER pointer-casts** — every field accessor uses `std.mem.readInt`/
//! `std.mem.writeInt` (or `@memcpy` for fixed-array/`PublicKey` fields)
//! against byte OFFSETS computed at comptime, alignment-agnostic by
//! construction.
//!
//! ## Layout: declaration-order-packed, NOT `#[repr(C)]`-compatible
//!
//! Field offsets are computed via `pod_layout.podSizeOf` — the SAME
//! zero-padding, declaration-order convention `borsh.zig` already uses for
//! Borsh structs (Phase E item 3.5's shared refactor). This is a DELIBERATE
//! choice: a program can switch a field between "encode as Borsh args" and
//! "store as a zero-copy account" with the SAME byte layout, no field-order
//! surprises. It does **NOT** generally match a Rust `#[repr(C)]` struct with
//! the same field types — Rust inserts padding for natural alignment (e.g.
//! `u8` then `u64` gets 7 padding bytes under `#[repr(C)]`; this module never
//! does). A `View(T, _)` is therefore wire-compatible with an Anchor
//! `zero_copy` account only when that account's Rust layout happens to have
//! zero implicit padding, or when the Zig struct is hand-designed with
//! explicit padding fields to match one that doesn't.

const std = @import("std");
const sol = @import("solana_program_sdk");
const Account = sol.account.Account;
const pod_layout = @import("pod_layout.zig");

pub const Error = error{
    /// Account data is smaller than the view type's required size
    /// (`disc_len + @sizeOf` the POD layout of `T`).
    AccountTooSmall,
};

/// Reify a zero-copy VIEW type over `T` (a plain Zig struct of fixed-size
/// fields — ints, bool, `PublicKey`, fixed arrays, `enum(u8)`, and nested
/// zero-copy-compatible structs; the same restriction `pod_layout.zig`
/// enforces, shared with `borsh.zig`'s fixed-size Borsh path).
///
/// `disc_len`: bytes of leading discriminator this view skips (0 for none).
/// The view's byte range is `data[disc_len..][0..podSizeOf(T)]`.
pub fn View(comptime T: type, comptime disc_len: usize) type {
    comptime pod_layout.assertPodCompatible(T);
    const payload_len = pod_layout.podSizeOf(T);

    return struct {
        /// The view's OWN payload bytes (already sliced past the
        /// discriminator) — mutations here are mutations of the account.
        bytes: []u8,

        const Self = @This();

        /// The Zig struct describing this view's field layout — exposed so
        /// other modules (the IDL emitter, `token.zig`-style accessor
        /// builders) can introspect it via `@typeInfo(Self.Layout)`.
        pub const Layout = T;
        /// Total bytes this view occupies, INCLUDING the discriminator.
        pub const byte_len = disc_len + payload_len;
        /// Marker for IDL emission (Phase E item 3.4): distinguishes a
        /// zero-copy account type from a Borsh-layout one.
        pub const is_zero_copy = true;

        /// Open a view over `acc`'s data. Errors if the account is smaller
        /// than `byte_len` — never reads/writes out of bounds.
        pub fn open(acc: Account) Error!Self {
            const data = acc.data();
            if (data.len < byte_len) return Error.AccountTooSmall;
            return .{ .bytes = data[disc_len..][0..payload_len] };
        }

        /// Typed field read: computes the field's byte offset at comptime
        /// (declaration-order-packed, see the module doc comment) and reads
        /// it via `std.mem.readInt`/`@memcpy` — never a pointer cast, so this
        /// is alignment-agnostic regardless of what the input region
        /// actually guarantees.
        pub fn get(self: Self, comptime field: std.meta.FieldEnum(T)) FieldType(field) {
            const name = @tagName(field);
            const FT = FieldType(field);
            const off = comptime fieldOffset(T, name);
            return readField(FT, self.bytes[off..][0..comptime pod_layout.podSizeOf(FT)]);
        }

        /// Typed field write: the mirror of `get`. Writes land directly in
        /// `self.bytes`, i.e. directly in the account's data — no copy.
        pub fn set(self: Self, comptime field: std.meta.FieldEnum(T), value: FieldType(field)) void {
            const name = @tagName(field);
            const FT = FieldType(field);
            const off = comptime fieldOffset(T, name);
            writeField(FT, self.bytes[off..][0..comptime pod_layout.podSizeOf(FT)], value);
        }

        /// Escape hatch: the raw payload bytes (past the discriminator), for
        /// CPI account-meta construction or manual access.
        pub fn raw(self: Self) []u8 {
            return self.bytes;
        }

        fn FieldType(comptime field: std.meta.FieldEnum(T)) type {
            return @FieldType(T, @tagName(field));
        }
    };
}

/// Byte offset of `field_name` within `T`'s declaration-order-packed layout
/// (zero padding — see the module doc comment). Shared numbering scheme with
/// `pod_layout.podSizeOf`, so `View`'s layout and `borsh.zig`'s fixed-size
/// Borsh layout of the SAME struct always agree.
fn fieldOffset(comptime T: type, comptime field_name: []const u8) usize {
    comptime {
        var offset: usize = 0;
        for (@typeInfo(T).@"struct".fields) |f| {
            if (std.mem.eql(u8, f.name, field_name)) return offset;
            offset += pod_layout.podSizeOf(f.type);
        }
        @compileError("zero_copy: no field '" ++ field_name ++ "' in " ++ @typeName(T));
    }
}

/// Read one field's worth of bytes into a value of type `FT`. Alignment-
/// agnostic (readInt/memcpy, never a pointer cast) — see the module doc
/// comment's "why not @ptrCast" section.
fn readField(comptime FT: type, bytes: []const u8) FT {
    return switch (@typeInfo(FT)) {
        .int => std.mem.readVarInt(FT, bytes, .little),
        .bool => bytes[0] != 0,
        .@"enum" => |e| blk: {
            if (e.tag_type != u8) @compileError("zero_copy: enum " ++ @typeName(FT) ++ " must have a u8 tag");
            break :blk std.enums.fromInt(FT, bytes[0]) orelse @panic("zero_copy: bad enum tag in account data");
        },
        .array => |a| blk: {
            var out: FT = undefined;
            const el_size = pod_layout.podSizeOf(a.child);
            var i: usize = 0;
            while (i < a.len) : (i += 1) out[i] = readField(a.child, bytes[i * el_size ..][0..el_size]);
            break :blk out;
        },
        .@"struct" => |s| blk: {
            var out: FT = undefined;
            var off: usize = 0;
            inline for (s.fields) |f| {
                const sz = comptime pod_layout.podSizeOf(f.type);
                @field(out, f.name) = readField(f.type, bytes[off..][0..sz]);
                off += sz;
            }
            break :blk out;
        },
        else => @compileError("zero_copy: unsupported field type " ++ @typeName(FT)),
    };
}

/// Write one field's worth of bytes from a value of type `FT`. Mirror of
/// `readField`.
fn writeField(comptime FT: type, bytes: []u8, value: FT) void {
    switch (@typeInfo(FT)) {
        .int => std.mem.writeInt(FT, bytes[0..comptime pod_layout.podSizeOf(FT)], value, .little),
        .bool => bytes[0] = @intFromBool(value),
        .@"enum" => |e| {
            if (e.tag_type != u8) @compileError("zero_copy: enum " ++ @typeName(FT) ++ " must have a u8 tag");
            bytes[0] = @intFromEnum(value);
        },
        .array => |a| {
            const el_size = pod_layout.podSizeOf(a.child);
            var i: usize = 0;
            while (i < a.len) : (i += 1) writeField(a.child, bytes[i * el_size ..][0..el_size], value[i]);
        },
        .@"struct" => |s| {
            var off: usize = 0;
            inline for (s.fields) |f| {
                const sz = comptime pod_layout.podSizeOf(f.type);
                writeField(f.type, bytes[off..][0..sz], @field(value, f.name));
                off += sz;
            }
        },
        else => @compileError("zero_copy: unsupported field type " ++ @typeName(FT)),
    }
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;
const PublicKey = sol.public_key.PublicKey;

/// Build a stand-alone Account backed by a caller-owned [header || payload].
fn DataBacked(comptime N: usize) type {
    return extern struct {
        header: Account.Data,
        payload: [N]u8,

        const Self = @This();

        fn init(id: PublicKey, owner: PublicKey) Self {
            return .{
                .header = .{
                    .duplicate_index = 255,
                    .is_signer = 0,
                    .is_writable = 0,
                    .is_executable = 0,
                    .original_data_len = N,
                    .id = id,
                    .owner_id = owner,
                    .lamports = 0,
                    .data_len = N,
                },
                .payload = [_]u8{0} ** N,
            };
        }

        fn account(self: *Self) Account {
            return Account{ .ptr = &self.header };
        }
    };
}

comptime {
    std.debug.assert(@offsetOf(DataBacked(8), "payload") == Account.DATA_HEADER);
}

const Vault = struct { balance: u64, owner: PublicKey, active: bool };

test "zero_copy: View(T,0) round-trips int/bool/PublicKey fields, no padding" {
    var backing = DataBacked(pod_layout.podSizeOf(Vault)).init(PublicKey.from(.{1} ** 32), PublicKey.from(.{0} ** 32));
    const V = View(Vault, 0);
    const view = try V.open(backing.account());

    view.set(.balance, 0x0102030405060708);
    view.set(.owner, PublicKey.from(.{9} ** 32));
    view.set(.active, true);

    try testing.expectEqual(@as(u64, 0x0102030405060708), view.get(.balance));
    try testing.expect(view.get(.owner).equals(PublicKey.from(.{9} ** 32)));
    try testing.expectEqual(true, view.get(.active));

    // Underlying bytes match a hand-computed no-padding layout: balance(8) +
    // owner(32) + active(1) = 41 bytes, declaration order, zero padding.
    try testing.expectEqual(@as(usize, 41), V.byte_len);
    try testing.expectEqual(@as(u8, 0x08), view.bytes[0]); // balance LE, low byte first
    try testing.expectEqual(@as(u8, 9), view.bytes[8]); // owner starts right after balance (no padding)
    try testing.expectEqual(@as(u8, 1), view.bytes[40]); // active is the very last byte
}

test "zero_copy: View(T,disc_len>0) operates PAST the discriminator and never touches it" {
    const N = comptime 8 + pod_layout.podSizeOf(Vault);
    var backing = DataBacked(N).init(PublicKey.from(.{1} ** 32), PublicKey.from(.{0} ** 32));
    @memcpy(backing.payload[0..8], "VAULTV01");
    const V = View(Vault, 8);
    const view = try V.open(backing.account());

    view.set(.balance, 42);
    // The discriminator bytes must be untouched by the write.
    try testing.expectEqualSlices(u8, "VAULTV01", backing.payload[0..8]);
    try testing.expectEqual(@as(u64, 42), view.get(.balance));
}

test "zero_copy: AccountTooSmall on a data slice shorter than byte_len" {
    var backing = DataBacked(4).init(PublicKey.from(.{1} ** 32), PublicKey.from(.{0} ** 32));
    const V = View(Vault, 0); // needs 41 bytes, account only has 4
    try testing.expectError(Error.AccountTooSmall, V.open(backing.account()));
}

test "zero_copy: fieldOffset agrees with pod_layout.podSizeOf's manual walk (cross-consistency)" {
    // balance is field 0 -> offset 0; owner follows an 8-byte balance -> 8;
    // active follows a 32-byte owner -> 40. Hand-computed via the SAME
    // pod_layout.podSizeOf table borsh.zig's Borsh layout of Vault would use.
    try testing.expectEqual(@as(usize, 0), comptime fieldOffset(Vault, "balance"));
    try testing.expectEqual(@as(usize, 8), comptime fieldOffset(Vault, "owner"));
    try testing.expectEqual(@as(usize, 40), comptime fieldOffset(Vault, "active"));
}

test "zero_copy: mutation through the view is visible via Account.data() directly (genuine zero-copy)" {
    var backing = DataBacked(pod_layout.podSizeOf(Vault)).init(PublicKey.from(.{1} ** 32), PublicKey.from(.{0} ** 32));
    const acc = backing.account();
    const view = try View(Vault, 0).open(acc);
    view.set(.balance, 0xAABBCCDDEEFF0011);
    // Read the SAME bytes back through Account.data() — no view involved —
    // proving there is no hidden intermediate buffer.
    const raw = acc.data();
    try testing.expectEqual(@as(u8, 0x11), raw[0]);
    try testing.expectEqual(@as(u8, 0xAA), raw[7]);
}

const WideAligned = struct { flag: u8, big: u128 };

test "zero_copy: a field needing stricter alignment than the raw region still round-trips (readInt/writeInt, not @ptrCast)" {
    // `big: u128` wants 16-byte alignment; the byte-offset accessor path
    // (readVarInt/writeInt) is alignment-agnostic, unlike a pointer cast,
    // which is exactly why View() never pointer-casts (module doc comment).
    var backing = DataBacked(pod_layout.podSizeOf(WideAligned)).init(PublicKey.from(.{1} ** 32), PublicKey.from(.{0} ** 32));
    const view = try View(WideAligned, 0).open(backing.account());
    view.set(.flag, 1);
    view.set(.big, std.math.maxInt(u128));
    try testing.expectEqual(@as(u8, 1), view.get(.flag));
    try testing.expectEqual(@as(u128, std.math.maxInt(u128)), view.get(.big));
}

const Nested = struct { header: struct { a: u8, b: u16 }, tail: u32 };

test "zero_copy: nested struct fields round-trip in declaration order" {
    var backing = DataBacked(pod_layout.podSizeOf(Nested)).init(PublicKey.from(.{1} ** 32), PublicKey.from(.{0} ** 32));
    const view = try View(Nested, 0).open(backing.account());
    view.set(.header, .{ .a = 5, .b = 300 });
    view.set(.tail, 99999);
    const h = view.get(.header);
    try testing.expectEqual(@as(u8, 5), h.a);
    try testing.expectEqual(@as(u16, 300), h.b);
    try testing.expectEqual(@as(u32, 99999), view.get(.tail));
}
