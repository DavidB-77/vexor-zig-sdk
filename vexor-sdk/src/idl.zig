//! Comptime IDL (Interface Description Language) emission — Phase C.
//!
//! The single biggest adoption blocker for any alternative-language Solana SDK
//! is client parity: a JS/TS (`@solana/web3.js`), Rust, or wallet/explorer
//! client must be able to encode instructions for, and decode accounts of, a
//! program it did not compile. Anchor solves this by emitting a JSON *IDL* from
//! the program's Rust types; Codama then fans that IDL out into typed clients in
//! many languages. A Zig program that cannot emit a compatible IDL is a program
//! nobody can call.
//!
//! This module makes **the program its own IDL**. A program declares one
//! comptime manifest — `pub const program_idl: idl.Idl` — that references the
//! SAME `Args` structs, the SAME `Accounts(schema)` validator types, and the
//! SAME program id its dispatch already uses. `writeJson` then walks that
//! manifest entirely at comptime (`@typeInfo` over the arg structs and the
//! retained `account_schema`) and prints an Anchor/Codama-consumable JSON IDL.
//! Because every field is derived from the real dispatch inputs, the IDL cannot
//! silently drift from behavior — and a validation pass (see `tools/idlgen.zig`
//! and the tests below) cross-checks the emitted bytes against those inputs.
//!
//! ## Discriminator convention (an HONEST deviation from Anchor)
//!
//! Anchor derives 8-byte discriminators by hashing: `sha256("global:<ix>")[0..8]`
//! for instructions and `sha256("account:<Type>")[0..8]` for accounts. The
//! vexor-sdk does NOT use those. Its real, on-the-wire conventions are:
//!
//!   * **instruction discriminator = a 1-byte `enum(u8)` tag** (the `Tag` value
//!     the program's `switch` dispatches on — e.g. `increment = 0`). This is the
//!     first byte of the instruction data, followed by the Borsh-encoded args.
//!   * **account discriminator = an explicit ASCII tag** carried in the account
//!     data prefix (e.g. `"VAULTV01"`), enforced by the `discriminator` account
//!     constraint — NOT a hash. Programs whose account type has no such tag
//!     (e.g. `counter`) emit an empty discriminator.
//!
//! The emitted IDL reports the REAL discriminator bytes in a `discriminator`
//! array (Anchor-0.30 style), so a Codama or hand-rolled client that reads the
//! array encodes correctly. An Anchor client that ASSUMES sha256 discriminators
//! would mis-encode against a vexor-sdk program — this is a deliberate, documented
//! divergence, surfaced in the IDL `metadata` block rather than hidden.

const std = @import("std");

/// Re-export so the manifest's `Accounts:` field type is unambiguous at the call
/// site: it is the type returned by `accounts.Accounts(schema)`.
const accounts = @import("accounts.zig");

// The PublicKey type used to detect a `publicKey` IDL type. Imported lazily via
// the same base SDK the rest of vexor-sdk uses.
const sol = @import("solana_program_sdk");
const PublicKey = sol.public_key.PublicKey;

// ---------------------------------------------------------------------------
// The manifest a program declares. Every field references a REAL dispatch input
// (an args struct, an `Accounts(schema)` type, an enum tag value, the program
// id), so the manifest is a description of the program, not a parallel copy.
// ---------------------------------------------------------------------------

/// One PDA seed element for an account whose address is a program-derived
/// address. Mirrors what the program passes to `pda.deriveAndVerify` so a client
/// (or Codama) can reproduce the derivation.
pub const Seed = union(enum) {
    /// A constant byte string (e.g. the literal `"counter"`).
    literal: []const u8,
    /// The 32-byte key of another account in the SAME instruction, by name
    /// (e.g. `"authority"`). Codama's `account` seed kind.
    account: []const u8,
};

/// Optional PDA annotation attaching seeds to a named account of an instruction.
/// The `Accounts(schema)` validator only knows signer/writable/owner; the PDA
/// derivation lives in the handler body, so it is declared here to make the IDL
/// self-sufficient for a client that wants to auto-derive the address.
pub const AccountPda = struct {
    /// The instruction account this PDA describes (must match a schema name).
    account: []const u8,
    /// The ordered seeds, exactly as the handler derives them.
    seeds: []const Seed,
};

/// One instruction of the program.
pub const Instruction = struct {
    /// Client-facing instruction name (camelCase recommended, Anchor-style).
    name: []const u8,
    /// The 1-byte enum tag the program's dispatch matches on. This IS the
    /// instruction discriminator under the vexor-sdk convention.
    discriminant: u8,
    /// The Borsh args struct for this instruction. Its fields (in order) become
    /// the IDL `args`. Use `struct {}` for a no-arg instruction.
    Args: type,
    /// The `Accounts(schema)` validator type for this instruction. Its retained
    /// `account_schema` supplies the account names + isSigner/isMut.
    Accounts: type,
    /// Optional PDA seed annotations for accounts derived by the handler.
    pdas: []const AccountPda = &.{},
};

/// One on-chain account type the program owns.
pub const AccountType = struct {
    /// The IDL type name (e.g. `"CounterState"`).
    name: []const u8,
    /// The Zig struct describing the account's data layout. Its fields become
    /// the IDL type fields. If the layout has a leading discriminator, the
    /// struct should describe the payload AFTER the discriminator, and the
    /// discriminator bytes are given separately below.
    Layout: type,
    /// The explicit account-type discriminator bytes (e.g. `"VAULTV01"`), or
    /// `null` for a program (like `counter`) whose account carries no tag.
    discriminator: ?[]const u8 = null,
};

/// One custom program error, mirroring Anchor's `errors` array.
pub const ErrorCode = struct {
    code: u32,
    name: []const u8,
    msg: []const u8 = "",
};

/// The whole program manifest — declared by a program as `pub const program_idl`.
pub const Idl = struct {
    /// Program name (lowercase, Anchor-style).
    name: []const u8,
    /// Semantic version string.
    version: []const u8 = "0.1.0",
    /// Base58 program id (the address a client sends the instruction to).
    address: []const u8,
    instructions: []const Instruction,
    accounts: []const AccountType = &.{},
    errors: []const ErrorCode = &.{},
};

// ---------------------------------------------------------------------------
// Comptime Zig-type -> IDL-type mapping.
//
// Supported (sufficient for the SDK's Borsh surface): unsigned/signed ints
// (u8..u128 / i8..i128), bool, PublicKey (-> "publicKey"), fixed arrays
// (-> {"array":[elem, N]}), and nested structs (-> {"defined":"Name"}). Any
// other type raises a `@compileError` naming the type — unsupported types are
// LOUD, never silently skipped.
//
// NOTE on `[N]u8`: it maps to {"array":["u8",N]}, NOT the Anchor `"bytes"` type.
// `"bytes"` is a Borsh `Vec<u8>` — 4-byte length prefix + data — whereas a Zig
// `[N]u8` is a FIXED array with NO length prefix (exactly N raw bytes). Emitting
// `"bytes"` would tell a client to length-prefix and corrupt the layout, so the
// array form is the only faithful mapping. This is documented in README Phase C.
// ---------------------------------------------------------------------------

/// True if `T` is the base SDK `PublicKey` (a 32-byte key -> IDL "publicKey").
fn isPublicKey(comptime T: type) bool {
    return T == PublicKey;
}

/// Write the IDL type token for `T` as a JSON value (a bare string for
/// primitives, or an object for arrays/defined types). Nested struct types are
/// referenced by name; the caller is responsible for having registered them in
/// the `types` array (see `collectDefined`).
fn writeTypeJson(comptime T: type, writer: anytype) !void {
    if (comptime isPublicKey(T)) {
        try writer.writeAll("\"publicKey\"");
        return;
    }
    switch (@typeInfo(T)) {
        .int => |i| {
            const signed = i.signedness == .signed;
            switch (i.bits) {
                8, 16, 32, 64, 128 => try writer.print("\"{s}{d}\"", .{ if (signed) "i" else "u", i.bits }),
                else => @compileError("idl: unsupported integer width " ++ @typeName(T) ++
                    " (only 8/16/32/64/128-bit ints map to an IDL type)"),
            }
        },
        .bool => try writer.writeAll("\"bool\""),
        .array => |a| {
            // {"array": [<elem>, N]}
            try writer.writeAll("{\"array\":[");
            try writeTypeJson(a.child, writer);
            try writer.print(",{d}]}}", .{a.len});
        },
        .@"struct" => {
            // A nested struct is referenced as a defined type by its short name.
            try writer.print("{{\"defined\":\"{s}\"}}", .{shortTypeName(T)});
        },
        else => @compileError("idl: unsupported type " ++ @typeName(T) ++
            " (supported: ints, bool, PublicKey, fixed arrays, nested structs)"),
    }
}

/// The last path component of `@typeName` — Zig fully-qualifies nested types
/// (e.g. `main.CounterState`); the IDL wants the bare `CounterState`.
fn shortTypeName(comptime T: type) []const u8 {
    const full = @typeName(T);
    var start: usize = 0;
    for (full, 0..) |c, i| {
        if (c == '.') start = i + 1;
    }
    return full[start..];
}

// ---------------------------------------------------------------------------
// JSON emission. Everything is comptime-walked; the writer is the only runtime
// participant. The shape is classic-Anchor-compatible (instructions[].accounts
// = {name,isMut,isSigner}, args = {name,type}, accounts[].type = struct fields)
// with additive Anchor-0.30 `discriminator` arrays and a `metadata` block.
// ---------------------------------------------------------------------------

/// Emit a JSON string literal for `s` with the minimal required escaping.
fn writeJsonString(s: []const u8, writer: anytype) !void {
    try writer.writeByte('"');
    for (s) |c| {
        switch (c) {
            '"' => try writer.writeAll("\\\""),
            '\\' => try writer.writeAll("\\\\"),
            '\n' => try writer.writeAll("\\n"),
            '\r' => try writer.writeAll("\\r"),
            '\t' => try writer.writeAll("\\t"),
            else => try writer.writeByte(c),
        }
    }
    try writer.writeByte('"');
}

/// Emit a JSON array of byte values (e.g. `[86,65,85,76,...]`).
fn writeByteArray(bytes: []const u8, writer: anytype) !void {
    try writer.writeByte('[');
    for (bytes, 0..) |b, i| {
        if (i != 0) try writer.writeByte(',');
        try writer.print("{d}", .{b});
    }
    try writer.writeByte(']');
}

/// Emit the `args` array for an instruction from its `Args` struct fields.
fn writeArgs(comptime Args: type, writer: anytype) !void {
    try writer.writeByte('[');
    const info = @typeInfo(Args);
    if (info != .@"struct") @compileError("idl: instruction Args must be a struct, got " ++ @typeName(Args));
    inline for (info.@"struct".fields, 0..) |f, i| {
        if (i != 0) try writer.writeByte(',');
        try writer.writeAll("{\"name\":");
        try writeJsonString(f.name, writer);
        try writer.writeAll(",\"type\":");
        try writeTypeJson(f.type, writer);
        try writer.writeByte('}');
    }
    try writer.writeByte(']');
}

/// Emit the `accounts` array for an instruction from the retained
/// `account_schema` of its `Accounts(schema)` validator — this is where the
/// IDL's signer/writable metadata comes DIRECTLY from the comptime-enforced
/// constraints, guaranteeing IDL/behavior agreement.
fn writeInstructionAccounts(comptime ix: Instruction, writer: anytype) !void {
    const schema = ix.Accounts.account_schema;
    try writer.writeByte('[');
    inline for (schema, 0..) |field, i| {
        if (i != 0) try writer.writeByte(',');
        try writer.writeAll("{\"name\":");
        try writeJsonString(field.name, writer);
        try writer.print(",\"isMut\":{},\"isSigner\":{}", .{
            field.constraint.is_writable,
            field.constraint.is_signer,
        });
        // Attach a PDA descriptor if the manifest declared seeds for this account.
        inline for (ix.pdas) |p| {
            if (comptime std.mem.eql(u8, p.account, field.name)) {
                try writer.writeAll(",\"pda\":{\"seeds\":[");
                inline for (p.seeds, 0..) |seed, si| {
                    if (si != 0) try writer.writeByte(',');
                    switch (seed) {
                        .literal => |lit| {
                            try writer.writeAll("{\"kind\":\"const\",\"value\":");
                            try writeByteArray(lit, writer);
                            try writer.writeByte('}');
                        },
                        .account => |name| {
                            try writer.writeAll("{\"kind\":\"account\",\"path\":");
                            try writeJsonString(name, writer);
                            try writer.writeByte('}');
                        },
                    }
                }
                try writer.writeAll("]}");
            }
        }
        try writer.writeByte('}');
    }
    try writer.writeByte(']');
}

/// Emit one `accounts[]` entry (a program account type + its layout fields).
fn writeAccountType(comptime at: AccountType, writer: anytype) !void {
    try writer.writeAll("{\"name\":");
    try writeJsonString(at.name, writer);
    try writer.writeAll(",\"discriminator\":");
    try writeByteArray(if (at.discriminator) |d| d else &.{}, writer);
    try writer.writeAll(",\"type\":{\"kind\":\"struct\",\"fields\":[");
    const info = @typeInfo(at.Layout);
    if (info != .@"struct") @compileError("idl: account Layout must be a struct, got " ++ @typeName(at.Layout));
    inline for (info.@"struct".fields, 0..) |f, i| {
        if (i != 0) try writer.writeByte(',');
        try writer.writeAll("{\"name\":");
        try writeJsonString(f.name, writer);
        try writer.writeAll(",\"type\":");
        try writeTypeJson(f.type, writer);
        try writer.writeByte('}');
    }
    try writer.writeAll("]}}");
}

/// Emit the complete IDL JSON for `program` to `writer`. Everything except the
/// byte output is resolved at comptime.
pub fn writeJson(comptime program: Idl, writer: anytype) !void {
    comptime validate(program);

    try writer.writeAll("{\n  \"version\":");
    try writeJsonString(program.version, writer);
    try writer.writeAll(",\n  \"name\":");
    try writeJsonString(program.name, writer);
    try writer.writeAll(",\n  \"address\":");
    try writeJsonString(program.address, writer);

    // metadata: honest provenance + discriminator convention (non-Anchor).
    try writer.writeAll(",\n  \"metadata\":{\"origin\":\"vexor-sdk\"," ++
        "\"spec\":\"anchor-compatible+0.30-discriminators\"," ++
        "\"instructionDiscriminator\":\"u8-enum-tag\"," ++
        "\"accountDiscriminator\":\"explicit-ascii-tag\"}");

    // instructions
    try writer.writeAll(",\n  \"instructions\":[");
    inline for (program.instructions, 0..) |ix, i| {
        if (i != 0) try writer.writeByte(',');
        try writer.writeAll("\n    {\"name\":");
        try writeJsonString(ix.name, writer);
        // Anchor-0.30-style discriminator array = the single tag byte.
        try writer.print(",\"discriminant\":{{\"type\":\"u8\",\"value\":{d}}},\"discriminator\":[{d}]", .{ ix.discriminant, ix.discriminant });
        try writer.writeAll(",\"accounts\":");
        try writeInstructionAccounts(ix, writer);
        try writer.writeAll(",\"args\":");
        try writeArgs(ix.Args, writer);
        try writer.writeByte('}');
    }
    try writer.writeAll("\n  ]");

    // accounts
    try writer.writeAll(",\n  \"accounts\":[");
    inline for (program.accounts, 0..) |at, i| {
        if (i != 0) try writer.writeByte(',');
        try writer.writeAll("\n    ");
        try writeAccountType(at, writer);
    }
    try writer.writeAll("\n  ]");

    // errors
    try writer.writeAll(",\n  \"errors\":[");
    inline for (program.errors, 0..) |e, i| {
        if (i != 0) try writer.writeByte(',');
        try writer.print("\n    {{\"code\":{d},\"name\":", .{e.code});
        try writeJsonString(e.name, writer);
        try writer.writeAll(",\"msg\":");
        try writeJsonString(e.msg, writer);
        try writer.writeByte('}');
    }
    try writer.writeAll("\n  ]");

    try writer.writeAll("\n}\n");
}

/// Serialize the IDL into a caller-provided allocator, returning owned bytes.
pub fn toOwnedJson(comptime program: Idl, allocator: std.mem.Allocator) ![]u8 {
    var aw = std.Io.Writer.Allocating.init(allocator);
    defer aw.deinit();
    try writeJson(program, &aw.writer);
    return aw.toOwnedSlice();
}

// ---------------------------------------------------------------------------
// Comptime validation — catches manifest mistakes at COMPILE time (a wrong
// account name in a PDA annotation, an args type that is not a struct, etc.).
// ---------------------------------------------------------------------------

fn validate(comptime program: Idl) void {
    for (program.instructions) |ix| {
        // Args must be a struct.
        if (@typeInfo(ix.Args) != .@"struct")
            @compileError("idl: instruction '" ++ ix.name ++ "' Args must be a struct");
        // The Accounts type must expose account_schema.
        if (!@hasDecl(ix.Accounts, "account_schema"))
            @compileError("idl: instruction '" ++ ix.name ++
                "' Accounts is not an Accounts(schema) type (missing account_schema)");
        // Every PDA annotation must name a real schema account.
        const schema = ix.Accounts.account_schema;
        for (ix.pdas) |p| {
            var found = false;
            for (schema) |f| {
                if (std.mem.eql(u8, f.name, p.account)) found = true;
            }
            if (!found)
                @compileError("idl: instruction '" ++ ix.name ++ "' PDA names unknown account '" ++ p.account ++ "'");
        }
    }
}

// ---------------------------------------------------------------------------
// Tests — run under `cd vexor-sdk && zig build test` (host, vanilla 0.15.2).
//
// These prove the emitter round-trips through a REAL JSON parser (`std.json`)
// and that the emitted fields match the program's actual dispatch inputs: the
// instruction discriminator == the enum tag value, account isSigner/isMut ==
// the comptime `account_schema` constraints, and the arg layout == the Borsh
// struct field order/types.
// ---------------------------------------------------------------------------

const testing = std.testing;

// A representative in-file program exercising every mapped type + the PDA path.
const TestTag = enum(u8) { increment = 0, configure = 3 };
const IncArgs = struct { amount: u64 };
const ConfigureArgs = struct { flag: bool, id: PublicKey, ratio: i32, nonce: u16 };
const TestState = struct { count: u64, owner: PublicKey };

const IncAccounts = accounts.Accounts(&.{
    .{ .name = "authority", .constraint = .{ .is_signer = true } },
    .{ .name = "state", .constraint = .{ .is_writable = true } },
});
const ConfigAccounts = accounts.Accounts(&.{
    .{ .name = "authority", .constraint = .{ .is_signer = true, .is_writable = true } },
});

const test_idl: Idl = .{
    .name = "testprog",
    .version = "0.1.0",
    .address = "TeST1111111111111111111111111111111111111111",
    .instructions = &.{
        .{
            .name = "increment",
            .discriminant = @intFromEnum(TestTag.increment),
            .Args = IncArgs,
            .Accounts = IncAccounts,
            .pdas = &.{.{ .account = "state", .seeds = &.{
                .{ .literal = "state" },
                .{ .account = "authority" },
            } }},
        },
        .{
            .name = "configure",
            .discriminant = @intFromEnum(TestTag.configure),
            .Args = ConfigureArgs,
            .Accounts = ConfigAccounts,
        },
    },
    .accounts = &.{
        .{ .name = "TestState", .Layout = TestState, .discriminator = null },
    },
    .errors = &.{
        .{ .code = 0, .name = "BadTag", .msg = "instruction tag out of range" },
    },
};

test "idl: emits parseable JSON" {
    const json = try toOwnedJson(test_idl, testing.allocator);
    defer testing.allocator.free(json);
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, json, .{});
    defer parsed.deinit();
    try testing.expect(parsed.value == .object);
    try testing.expectEqualStrings("testprog", parsed.value.object.get("name").?.string);
    try testing.expectEqualStrings("TeST1111111111111111111111111111111111111111", parsed.value.object.get("address").?.string);
}

test "idl: instruction discriminator == the real enum tag" {
    const json = try toOwnedJson(test_idl, testing.allocator);
    defer testing.allocator.free(json);
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, json, .{});
    defer parsed.deinit();
    const ixs = parsed.value.object.get("instructions").?.array;
    // increment
    try testing.expectEqualStrings("increment", ixs.items[0].object.get("name").?.string);
    const disc0 = ixs.items[0].object.get("discriminator").?.array;
    try testing.expectEqual(@as(i64, @intFromEnum(TestTag.increment)), disc0.items[0].integer);
    // configure (tag 3, NOT positional)
    try testing.expectEqualStrings("configure", ixs.items[1].object.get("name").?.string);
    const disc1 = ixs.items[1].object.get("discriminator").?.array;
    try testing.expectEqual(@as(i64, @intFromEnum(TestTag.configure)), disc1.items[0].integer);
}

test "idl: account isSigner/isMut == the comptime schema constraints" {
    const json = try toOwnedJson(test_idl, testing.allocator);
    defer testing.allocator.free(json);
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, json, .{});
    defer parsed.deinit();
    const ix0accts = parsed.value.object.get("instructions").?.array.items[0].object.get("accounts").?.array;
    // Walk the JSON and the schema in lockstep; every flag must agree.
    const schema = IncAccounts.account_schema;
    inline for (schema, 0..) |field, i| {
        const jacc = ix0accts.items[i].object;
        try testing.expectEqualStrings(field.name, jacc.get("name").?.string);
        try testing.expectEqual(field.constraint.is_signer, jacc.get("isSigner").?.bool);
        try testing.expectEqual(field.constraint.is_writable, jacc.get("isMut").?.bool);
    }
}

test "idl: arg names/types == the Borsh struct fields (incl. every mapped type)" {
    const json = try toOwnedJson(test_idl, testing.allocator);
    defer testing.allocator.free(json);
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, json, .{});
    defer parsed.deinit();
    // increment: one u64 arg.
    const args0 = parsed.value.object.get("instructions").?.array.items[0].object.get("args").?.array;
    try testing.expectEqualStrings("amount", args0.items[0].object.get("name").?.string);
    try testing.expectEqualStrings("u64", args0.items[0].object.get("type").?.string);
    // configure: bool, publicKey, i32, u16 — the full primitive mapping.
    const args1 = parsed.value.object.get("instructions").?.array.items[1].object.get("args").?.array;
    try testing.expectEqualStrings("bool", args1.items[0].object.get("type").?.string);
    try testing.expectEqualStrings("publicKey", args1.items[1].object.get("type").?.string);
    try testing.expectEqualStrings("i32", args1.items[2].object.get("type").?.string);
    try testing.expectEqualStrings("u16", args1.items[3].object.get("type").?.string);
}

test "idl: PDA seeds are emitted for annotated accounts (const + account kinds)" {
    const json = try toOwnedJson(test_idl, testing.allocator);
    defer testing.allocator.free(json);
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, json, .{});
    defer parsed.deinit();
    const state_acct = parsed.value.object.get("instructions").?.array.items[0].object.get("accounts").?.array.items[1].object;
    const seeds = state_acct.get("pda").?.object.get("seeds").?.array;
    try testing.expectEqualStrings("const", seeds.items[0].object.get("kind").?.string);
    // "state" = [115,116,97,116,101]
    try testing.expectEqual(@as(i64, 's'), seeds.items[0].object.get("value").?.array.items[0].integer);
    try testing.expectEqualStrings("account", seeds.items[1].object.get("kind").?.string);
    try testing.expectEqualStrings("authority", seeds.items[1].object.get("path").?.string);
}

test "idl: account type fields map (u64 + publicKey), empty discriminator when untagged" {
    const json = try toOwnedJson(test_idl, testing.allocator);
    defer testing.allocator.free(json);
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, json, .{});
    defer parsed.deinit();
    const acc = parsed.value.object.get("accounts").?.array.items[0].object;
    try testing.expectEqualStrings("TestState", acc.get("name").?.string);
    try testing.expectEqual(@as(usize, 0), acc.get("discriminator").?.array.items.len);
    const fields = acc.get("type").?.object.get("fields").?.array;
    try testing.expectEqualStrings("count", fields.items[0].object.get("name").?.string);
    try testing.expectEqualStrings("u64", fields.items[0].object.get("type").?.string);
    try testing.expectEqualStrings("publicKey", fields.items[1].object.get("type").?.string);
}

test "idl: an explicit ASCII account discriminator is emitted as its real bytes" {
    const Tagged: Idl = .{
        .name = "tagged",
        .address = "Tag11111111111111111111111111111111111111111",
        .instructions = &.{},
        .accounts = &.{.{ .name = "Vault", .Layout = struct { balance: u64 }, .discriminator = "VAULTV01" }},
    };
    const json = try toOwnedJson(Tagged, testing.allocator);
    defer testing.allocator.free(json);
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, json, .{});
    defer parsed.deinit();
    const disc = parsed.value.object.get("accounts").?.array.items[0].object.get("discriminator").?.array;
    try testing.expectEqual(@as(usize, 8), disc.items.len);
    try testing.expectEqual(@as(i64, 'V'), disc.items[0].integer);
    try testing.expectEqual(@as(i64, '0'), disc.items[6].integer);
    try testing.expectEqual(@as(i64, '1'), disc.items[7].integer);
}

test "idl: fixed [N]u8 maps to an array type, NOT bytes (unprefixed Borsh layout)" {
    const ArrArgs = struct { seed: [4]u8 };
    const P: Idl = .{
        .name = "arr",
        .address = "Arr11111111111111111111111111111111111111111",
        .instructions = &.{.{
            .name = "go",
            .discriminant = 0,
            .Args = ArrArgs,
            .Accounts = accounts.Accounts(&.{.{ .name = "a", .constraint = .{} }}),
        }},
    };
    const json = try toOwnedJson(P, testing.allocator);
    defer testing.allocator.free(json);
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, json, .{});
    defer parsed.deinit();
    const t = parsed.value.object.get("instructions").?.array.items[0].object.get("args").?.array.items[0].object.get("type").?;
    // Must be an object {"array":["u8",4]}, never the string "bytes".
    try testing.expect(t == .object);
    const arr = t.object.get("array").?.array;
    try testing.expectEqualStrings("u8", arr.items[0].string);
    try testing.expectEqual(@as(i64, 4), arr.items[1].integer);
}

test "idl: shortTypeName strips the module qualifier" {
    try testing.expectEqualStrings("TestState", shortTypeName(TestState));
}
