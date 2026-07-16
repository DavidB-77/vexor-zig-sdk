//! Comptime IDL (Interface Description Language) emission — Phase C.
//!
//! The single biggest adoption blocker for any alternative-language Solana SDK
//! is client parity: a JS/TS (`@solana/web3.js` / Solana Kit), Rust, or
//! wallet/explorer client must be able to encode instructions for, and decode
//! accounts of, a program it did not compile. Anchor solves this by emitting a
//! JSON *IDL* from the program's Rust types; Codama then fans that IDL out into
//! typed clients in many languages. A Zig program that cannot emit a compatible
//! IDL is a program nobody can call.
//!
//! This module makes **the program its own IDL**. A program declares one
//! comptime manifest — `pub const program_idl: idl.Idl` — that references the
//! SAME `Args` structs, the SAME `Accounts(schema)` validator types, the SAME
//! discriminator bytes its dispatch checks, and the SAME error table its
//! entrypoint returns. `writeJson` walks that manifest entirely at comptime
//! (`@typeInfo` over the arg structs and the retained `account_schema`) and
//! prints the **Anchor 0.30+ IDL shape** (`metadata.spec = "0.1.0"`) — the
//! interop lingua franca consumed by `@coral-xyz/anchor` (TS), Codama
//! (`@codama/nodes-from-anchor`), and explorers. The legacy pre-0.30 shape is
//! deliberately NOT emitted (dead end, per the framework-compatibility study).
//!
//! ## Discriminator policy (framework-study MUST-FIX #2/#3)
//!
//! In 0.30+ IDLs the discriminator is DATA, not implied — a byte array on every
//! instruction/account, legal at any non-zero length. The one iron rule: **the
//! IDL must publish the ACTUAL bytes the on-chain code checks.** Two modes:
//!
//!   * **Anchor-sighash mode (recommended default for NEW programs):** 8-byte
//!     `sha256("global:<snake_ix_name>")[0..8]` for instructions and
//!     `sha256("account:<TypeIdent>")[0..8]` for accounts — decodable by
//!     unmodified Anchor clients. Use `anchorInstructionDiscriminator(...)` /
//!     `anchorAccountDiscriminator(...)` below for BOTH the dispatch check and
//!     the manifest, so the two cannot diverge.
//!   * **Custom-tag mode (what `examples/counter` + `examples/vault` use):** a
//!     compact selector — the 1-byte `enum(u8)` tag the dispatch switches on,
//!     and/or an explicit ASCII account tag such as `"VAULTV01"`. Legal in
//!     Anchor v1.x itself; modern Anchor TS and Codama both honor the IDL's
//!     explicit bytes (they do NOT recompute a sighash). The trade-off: legacy
//!     tooling that *guesses* the sighash convention cannot decode a custom-tag
//!     program — clients must be generated from THIS IDL.
//!
//! Whatever the mode, declare the discriminator bytes from the same constant
//! the runtime checks (e.g. `&.{@intFromEnum(Tag.increment)}`) — one policy,
//! three consumers (dispatch check, account writer, IDL).

const std = @import("std");

const accounts = @import("accounts.zig");
const errors = @import("errors.zig");
const borsh = @import("borsh.zig");

// The PublicKey type used to detect a `pubkey` IDL type. Imported via the same
// base SDK the rest of vexor-sdk uses.
const sol = @import("solana_program_sdk");
const PublicKey = sol.public_key.PublicKey;

// The nominal `String` type (Phase D) used to detect the IDL `"string"` type,
// distinct from a raw `Vec<u8>`/`[]const u8` (-> `"bytes"`). See borsh.zig's
// module doc comment for why the two need separate Zig types.
const String = borsh.String;

/// Re-exports so a program manifest needs only `vexor.idl.*`.
pub const Seed = accounts.Seed;
pub const ErrorCode = errors.ErrorCode;

// ---------------------------------------------------------------------------
// Anchor-sighash helpers (comptime). Preimage casing rules verified against
// generated Anchor IDLs: instruction = "global:" + snake_case handler name;
// account/event = "account:"/"event:" + type ident VERBATIM (no case change).
// ---------------------------------------------------------------------------

/// `sha256("<namespace>:<name>")[0..8]` at comptime — the Anchor discriminator.
pub fn anchorDiscriminator(comptime namespace: []const u8, comptime name: []const u8) [8]u8 {
    comptime {
        @setEvalBranchQuota(100_000);
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(namespace ++ ":" ++ name, &digest, .{});
        return digest[0..8].*;
    }
}

/// Anchor instruction discriminator: `sha256("global:<snake_name>")[0..8]`.
pub fn anchorInstructionDiscriminator(comptime snake_name: []const u8) [8]u8 {
    return anchorDiscriminator("global", snake_name);
}

/// Anchor account discriminator: `sha256("account:<TypeIdent>")[0..8]`.
pub fn anchorAccountDiscriminator(comptime type_ident: []const u8) [8]u8 {
    return anchorDiscriminator("account", type_ident);
}

/// Anchor event discriminator: `sha256("event:<TypeIdent>")[0..8]`.
pub fn anchorEventDiscriminator(comptime type_ident: []const u8) [8]u8 {
    return anchorDiscriminator("event", type_ident);
}

// ---------------------------------------------------------------------------
// The manifest a program declares. Every field references a REAL dispatch input
// (an args struct, an `Accounts(schema)` type, the dispatch's own discriminator
// bytes, the program id, the entrypoint's error table), so the manifest is a
// description of the program, not a parallel copy.
// ---------------------------------------------------------------------------

/// One instruction of the program.
pub const Instruction = struct {
    /// Client-facing instruction name (snake_case recommended — it is the
    /// sighash preimage name in Anchor mode).
    name: []const u8,
    /// The ACTUAL discriminator bytes the program's dispatch checks — the
    /// 1-byte enum tag (`&.{@intFromEnum(Tag.x)}`), or an 8-byte Anchor sighash
    /// (`&anchorInstructionDiscriminator("x")`). Must be non-empty.
    discriminator: []const u8,
    /// The Borsh args struct for this instruction. Its fields (in order) become
    /// the IDL `args`. Use `struct {}` for a no-arg instruction.
    Args: type,
    /// The `Accounts(schema)` validator type for this instruction. Its retained
    /// `account_schema` supplies the account names, writable/signer flags, AND
    /// the declared PDA seeds — the IDL walks the schema, never a copy.
    Accounts: type,
};

/// One on-chain account type the program owns. Its layout is emitted as a
/// struct node in `types[]`; the `accounts[]` entry carries only
/// `{name, discriminator}` (0.30 shape — layout inline would be legacy).
pub const AccountType = struct {
    /// The IDL type name (e.g. `"CounterState"`).
    name: []const u8,
    /// The Zig struct describing the account's data layout. If the on-chain
    /// data has a leading discriminator, the struct describes the payload
    /// AFTER it; the discriminator bytes are given separately below.
    Layout: type,
    /// The ACTUAL account-type discriminator bytes the program stamps/checks
    /// (e.g. `"VAULTV01"`, or `&anchorAccountDiscriminator("Foo")`), or `null`
    /// for an untagged account (emitted as an empty array — honest, but note
    /// clients then have no type tag to match on).
    discriminator: ?[]const u8 = null,
};

/// An extra named struct type referenced by args/accounts as a `defined` type.
pub const TypeDef = struct {
    name: []const u8,
    Layout: type,
};

/// The whole program manifest — declared by a program as `pub const program_idl`.
pub const Idl = struct {
    /// Program name (snake_case, Anchor-style) — goes in `metadata.name`.
    name: []const u8,
    /// Semantic version string — `metadata.version`.
    version: []const u8 = "0.1.0",
    /// Optional human description — `metadata.description`.
    description: []const u8 = "",
    /// Base58 program id — the top-level `address`.
    address: []const u8,
    instructions: []const Instruction,
    accounts: []const AccountType = &.{},
    /// Additional `defined` struct types referenced by args or account layouts
    /// (each nested struct used must be registered here or as an account).
    types: []const TypeDef = &.{},
    /// The program's custom errors — reference the SAME `program_errors` table
    /// the entrypoint maps return codes from (6000-offset codes).
    errors: []const ErrorCode = &.{},
};

// ---------------------------------------------------------------------------
// Comptime Zig-type -> IDL-type mapping.
//
// Fixed-size: unsigned/signed ints (8..128 bits), bool, PublicKey (->
// "pubkey", lowercase per 0.30), enum(u8) (-> "u8" on the wire), fixed arrays
// (-> {"array":[T,N]}), nested structs (-> {"defined":{"name":"Foo"}}).
//
// Variable-length (Phase D, mirrors borsh.zig's Zig-type mapping and the
// Codama v01-bridge node encodings documented in the framework-compatibility
// study §5b — `sizePrefixTypeNode`+u32-LE for Vec/bytes/string,
// `optionTypeNode`+u8 tag for Option):
//   `[]const T`/`[]T`, T != u8  -> {"vec": <T>}      (borsh.Vec-shaped slice)
//   `[]const u8`/`[]u8`         -> "bytes"           (Borsh Vec<u8>, no UTF-8 requirement)
//   `borsh.String`              -> "string"          (u32 LE byte-len + UTF-8; distinct
//                                                       Zig type from `[]const u8` so the
//                                                       two don't collide on this mapping)
//   `?T`                        -> {"option": <T>}   (u8 tag: 0 = None, 1 = Some)
//
// Any other type raises a `@compileError` naming the type — unsupported types
// are LOUD, never silently skipped.
//
// NOTE on `[N]u8`: it maps to {"array":["u8",N]}, NOT the IDL `"bytes"` type.
// `"bytes"` is a Borsh `Vec<u8>` — 4-byte length prefix + data — whereas a Zig
// `[N]u8` is a FIXED array with NO length prefix (exactly N raw bytes).
// Emitting `"bytes"` would tell a client to length-prefix and corrupt the
// layout, so the array form is the only faithful mapping for a FIXED array;
// `[]const u8` (a slice, not an array) is the one that means `Vec<u8>` and
// gets `"bytes"`.
// ---------------------------------------------------------------------------

/// Write the IDL type token for `T` as a JSON value (a bare string for
/// primitives, or an object for arrays/vec/option/defined types). Nested
/// struct types are referenced by name and must be registered in the
/// manifest's `types` or `accounts` (their layout node in `types[]` is what
/// clients decode with).
fn writeTypeJson(comptime T: type, writer: anytype) !void {
    if (comptime T == PublicKey) {
        try writer.writeAll("\"pubkey\""); // 0.30 renamed publicKey -> pubkey
        return;
    }
    if (comptime T == String) {
        try writer.writeAll("\"string\"");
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
        .@"enum" => |e| {
            // A PAYLOAD-FREE Zig `enum(u8)` (borsh.zig's plain-enum path) is
            // just a 1-byte ordinal on the wire — mapped to bare "u8", not a
            // defined enum-with-variants node. A `union(enum)` DATA-enum
            // (Phase E, item 5 — tag + per-variant payload) is a genuinely
            // different Zig type and is handled by the `.@"union"` case
            // below, which DOES emit a defined enum-with-variants reference.
            if (e.tag_type != u8) @compileError("idl: enum " ++ @typeName(T) ++ " must have a u8 tag (Borsh 1-byte ordinal)");
            try writer.writeAll("\"u8\"");
        },
        .array => |a| {
            // {"array": [<elem>, N]}
            try writer.writeAll("{\"array\":[");
            try writeTypeJson(a.child, writer);
            try writer.print(",{d}]}}", .{a.len});
        },
        .optional => |o| {
            // {"option": <T>} — u8 tag (0 = None, 1 = Some) + T iff Some.
            try writer.writeAll("{\"option\":");
            try writeTypeJson(o.child, writer);
            try writer.writeByte('}');
        },
        .pointer => |p| {
            if (p.size != .slice) @compileError("idl: unsupported pointer type " ++ @typeName(T) ++
                " (only slices map to an IDL type: []const u8 -> \"bytes\", []const T -> {\"vec\":T})");
            if (p.child == u8) {
                // Vec<u8> — 0.30's "bytes" primitive (u32 LE length + raw bytes).
                try writer.writeAll("\"bytes\"");
            } else {
                // {"vec": <T>} — u32 LE element count + T-encoded elements.
                try writer.writeAll("{\"vec\":");
                try writeTypeJson(p.child, writer);
                try writer.writeByte('}');
            }
        },
        .@"struct", .@"union" => {
            // 0.30 defined-type reference shape: {"defined":{"name":"Foo"}}.
            // A `union(enum)` data-enum (Phase E, item 5) is referenced the
            // SAME way a struct is — the actual `{"kind":"enum",...}` node
            // it points at is emitted by `writeTypeDef`/`writeEnumTypeDef`
            // when the manifest registers it under `types`/`accounts`.
            try writer.print("{{\"defined\":{{\"name\":\"{s}\"}}}}", .{shortTypeName(T)});
        },
        else => @compileError("idl: unsupported type " ++ @typeName(T) ++
            " (supported: ints, bool, PublicKey, enum(u8), fixed arrays, nested structs, " ++
            "union(enum) data-enums, []const T slices (vec/bytes), ?T (option), borsh.String)"),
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
// JSON emission — the Anchor 0.30+ shape, exactly:
//   { address, metadata{name,version,spec,description}, instructions[],
//     accounts[], types[], events[], errors[], constants[] }
// Everything is comptime-walked; the writer is the only runtime participant.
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
/// `account_schema` of its `Accounts(schema)` validator — names, the 0.30
/// `writable`/`signer` flags, and the declared `pda.seeds` all come DIRECTLY
/// from the comptime schema the runtime enforces (never a second description).
fn writeInstructionAccounts(comptime ix: Instruction, writer: anytype) !void {
    const schema = ix.Accounts.account_schema;
    try writer.writeByte('[');
    inline for (schema, 0..) |field, i| {
        if (i != 0) try writer.writeByte(',');
        try writer.writeAll("{\"name\":");
        try writeJsonString(field.name, writer);
        try writer.print(",\"writable\":{},\"signer\":{}", .{
            field.constraint.is_writable,
            field.constraint.is_signer,
        });
        // Phase E, item 1.6: prefer the ENFORCED `seeds` constraint over the
        // metadata-only `pda_seeds` when both are present (a schema should
        // not usually declare both, but if it does, the enforced one is the
        // one actually true at runtime) — `pda_seeds` is retained only for
        // schemas that haven't migrated yet.
        const preferred_seeds: ?[]const Seed = if (field.constraint.seeds) |s| s else field.constraint.pda_seeds;
        if (preferred_seeds) |seeds| {
            try writer.writeAll(",\"pda\":{\"seeds\":[");
            inline for (seeds, 0..) |seed, si| {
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
                    // Phase F, gap 1: a runtime-instruction-arg seed. Shape
                    // verified against `coral-xyz/anchor`
                    // `idl/spec/src/lib.rs`'s `IdlSeed::Arg(IdlSeedArg{path})`
                    // -> `{"kind":"arg","path":"<name>"}` (the same struct
                    // Codama's `@codama/nodes-from-anchor` consumes).
                    .arg => |name| {
                        try writer.writeAll("{\"kind\":\"arg\",\"path\":");
                        try writeJsonString(name, writer);
                        try writer.writeByte('}');
                    },
                }
            }
            try writer.writeAll("]}");
        }
        // Phase E, item 1.6: `has_one` -> Anchor's account-level `relations`
        // IDL field (account-level `has_one` linkage), now that the
        // constraint DSL actually enforces it.
        if (field.constraint.has_one) |ho| {
            try writer.writeAll(",\"relations\":[");
            try writeJsonString(ho.target, writer);
            try writer.writeByte(']');
        }
        try writer.writeByte('}');
    }
    try writer.writeByte(']');
}

/// Emit one `types[]` node for `Layout`: a struct node
/// (`{"kind":"struct","fields":[...]}`) for a plain Zig struct, or an enum
/// node (`{"kind":"enum","variants":[...]}`, Phase E item 5) for a Zig
/// `union(enum)` data-enum — see `writeEnumTypeDef`. Anchor's own
/// `IdlTypeDefTy` (`idl/spec/src/lib.rs`, `otter-sec/anchor`, verified this
/// pass) has exactly these two shapes worth supporting here (plus a
/// type-alias kind this SDK doesn't use), so a registered defined type is
/// unambiguously one or the other.
fn writeTypeDef(comptime name: []const u8, comptime Layout: type, writer: anytype) !void {
    switch (@typeInfo(Layout)) {
        .@"struct" => |s| {
            try writer.writeAll("{\"name\":");
            try writeJsonString(name, writer);
            try writer.writeAll(",\"type\":{\"kind\":\"struct\",\"fields\":[");
            inline for (s.fields, 0..) |f, i| {
                if (i != 0) try writer.writeByte(',');
                try writer.writeAll("{\"name\":");
                try writeJsonString(f.name, writer);
                try writer.writeAll(",\"type\":");
                try writeTypeJson(f.type, writer);
                try writer.writeByte('}');
            }
            try writer.writeAll("]}}");
        },
        .@"union" => try writeEnumTypeDef(name, Layout, writer),
        else => @compileError("idl: type layout must be a struct or a tagged union(enum) data-enum, got " ++ @typeName(Layout)),
    }
}

/// Emit one `types[]` enum node (Phase E, item 5 — data-enum Borsh+IDL) for a
/// Zig `union(enum)`/`union(SomeEnum)`. Shape verified this pass against
/// `otter-sec/anchor`'s `idl/spec/src/lib.rs` (`gh`-fetched 2026-07-15) — NOT
/// guessed:
///
///   `IdlTypeDefTy::Enum { variants: Vec<IdlEnumVariant> }`
///     -> {"kind":"enum","variants":[...]}
///   `IdlEnumVariant { name: String, fields: Option<IdlDefinedFields> }`
///     -> {"name":"Foo"} when fields is None (a unit variant — the "fields"
///        key is OMITTED entirely, not an empty array: `#[serde(skip_serializing_if
///        = "is_default")]` on the Rust side)
///   `IdlDefinedFields::Named(Vec<IdlField>)` (struct-like variant, Rust
///     `Foo::Bar { x, y }`) -> a JSON array of {"name","type"} objects, the
///        SAME shape a struct's own `fields[]` already uses.
///   `IdlDefinedFields::Tuple(Vec<IdlType>)` (tuple-style variant, Rust
///     `Foo::Bar(u8, u16)`) -> a BARE JSON array of type tokens, NO
///        {"name":...} wrapper (`#[serde(untagged)]` on `IdlDefinedFields`
///        means the two cases are told apart by array element SHAPE, not a
///        discriminant field) — this SDK only ever emits a SINGLE-element
///        tuple (a Zig union field carries exactly one payload type; a
///        struct-like Rust field maps to a nested Zig struct instead, see
///        below), but the wire shape is a bare array either way.
///
/// A Zig union field's payload type decides which of the three: `void` ->
/// unit variant (no "fields"); a nested `struct` -> Named (each of ITS
/// fields becomes one IdlField); anything else (int/bool/array/pubkey/
/// nested enum or union) -> a single-element Tuple.
///
/// **Variant-name casing — OPERATOR-DECISION, defaulted to VERBATIM.** Anchor
/// keeps the Rust variant ident AS-IS in the IDL (`lang/syn/src/idl/
/// defined.rs`: `let name = variant.ident.to_string();` — no case
/// transform). This SDK follows the identical rule for a Zig union field's
/// name: emitted verbatim, no snake_case->PascalCase conversion — consistent
/// with every OTHER identifier this emitter publishes as-is (arg names,
/// account names, struct field names), and reversible (a future release
/// could add an explicit casing option) if a consuming client turns out to
/// expect PascalCase specifically.
fn writeEnumTypeDef(comptime name: []const u8, comptime UnionT: type, writer: anytype) !void {
    const u = @typeInfo(UnionT).@"union";
    if (u.tag_type == null) @compileError(
        "idl: union " ++ @typeName(UnionT) ++ " must be a TAGGED union (`union(enum) {...}` or " ++
            "`union(SomeEnum) {...}`) to have an IDL enum node",
    );
    try writer.writeAll("{\"name\":");
    try writeJsonString(name, writer);
    try writer.writeAll(",\"type\":{\"kind\":\"enum\",\"variants\":[");
    inline for (u.fields, 0..) |f, i| {
        if (i != 0) try writer.writeByte(',');
        try writer.writeAll("{\"name\":");
        try writeJsonString(f.name, writer);
        if (comptime f.type != void) {
            try writer.writeAll(",\"fields\":[");
            switch (comptime @typeInfo(f.type)) {
                // Struct-like variant: IdlDefinedFields::Named — an array of
                // {"name","type"} IdlFields, one per struct field.
                .@"struct" => |vs| {
                    inline for (vs.fields, 0..) |vf, vi| {
                        if (vi != 0) try writer.writeByte(',');
                        try writer.writeAll("{\"name\":");
                        try writeJsonString(vf.name, writer);
                        try writer.writeAll(",\"type\":");
                        try writeTypeJson(vf.type, writer);
                        try writer.writeByte('}');
                    }
                },
                // Tuple-style single-payload variant: IdlDefinedFields::Tuple
                // — a BARE type token, no name wrapper.
                else => try writeTypeJson(f.type, writer),
            }
            try writer.writeByte(']');
        }
        try writer.writeByte('}');
    }
    try writer.writeAll("]}}");
}

/// Emit the complete Anchor-0.30 IDL JSON for `program` to `writer`.
/// Everything except the byte output is resolved at comptime.
pub fn writeJson(comptime program: Idl, writer: anytype) !void {
    comptime validate(program);

    // address + metadata (spec = "0.1.0" is the 0.30+ marker Codama keys on).
    try writer.writeAll("{\n  \"address\":");
    try writeJsonString(program.address, writer);
    try writer.writeAll(",\n  \"metadata\":{\"name\":");
    try writeJsonString(program.name, writer);
    try writer.writeAll(",\"version\":");
    try writeJsonString(program.version, writer);
    try writer.writeAll(",\"spec\":\"0.1.0\",\"description\":");
    try writeJsonString(program.description, writer);
    try writer.writeByte('}');

    // instructions
    try writer.writeAll(",\n  \"instructions\":[");
    inline for (program.instructions, 0..) |ix, i| {
        if (i != 0) try writer.writeByte(',');
        try writer.writeAll("\n    {\"name\":");
        try writeJsonString(ix.name, writer);
        try writer.writeAll(",\"discriminator\":");
        try writeByteArray(ix.discriminator, writer);
        try writer.writeAll(",\"accounts\":");
        try writeInstructionAccounts(ix, writer);
        try writer.writeAll(",\"args\":");
        try writeArgs(ix.Args, writer);
        try writer.writeByte('}');
    }
    try writer.writeAll("\n  ]");

    // accounts: {name, discriminator} ONLY — layout lives in types[] (0.30).
    try writer.writeAll(",\n  \"accounts\":[");
    inline for (program.accounts, 0..) |at, i| {
        if (i != 0) try writer.writeByte(',');
        try writer.writeAll("\n    {\"name\":");
        try writeJsonString(at.name, writer);
        try writer.writeAll(",\"discriminator\":");
        try writeByteArray(if (at.discriminator) |d| d else &.{}, writer);
        try writer.writeByte('}');
    }
    try writer.writeAll("\n  ]");

    // types: struct nodes for every account layout + extra defined types.
    try writer.writeAll(",\n  \"types\":[");
    comptime var first = true;
    inline for (program.accounts) |at| {
        if (!first) try writer.writeByte(',');
        first = false;
        try writer.writeAll("\n    ");
        try writeTypeDef(at.name, at.Layout, writer);
    }
    inline for (program.types) |td| {
        if (!first) try writer.writeByte(',');
        first = false;
        try writer.writeAll("\n    ");
        try writeTypeDef(td.name, td.Layout, writer);
    }
    try writer.writeAll("\n  ]");

    // events: none yet (self-CPI/return-data event path is Phase C.2).
    try writer.writeAll(",\n  \"events\":[]");

    // errors: the SAME 6000-offset table the entrypoint returns.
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

    // constants: none yet.
    try writer.writeAll(",\n  \"constants\":[]");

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
// Comptime validation — catches manifest mistakes at COMPILE time.
// ---------------------------------------------------------------------------

fn validate(comptime program: Idl) void {
    for (program.instructions) |ix| {
        if (@typeInfo(ix.Args) != .@"struct")
            @compileError("idl: instruction '" ++ ix.name ++ "' Args must be a struct");
        if (!@hasDecl(ix.Accounts, "account_schema"))
            @compileError("idl: instruction '" ++ ix.name ++
                "' Accounts is not an Accounts(schema) type (missing account_schema)");
        // The discriminator is the client's dispatch key — it must exist.
        if (ix.discriminator.len == 0)
            @compileError("idl: instruction '" ++ ix.name ++ "' has an empty discriminator");
        // Every pda_seeds `.account` reference must name a real schema account.
        const schema = ix.Accounts.account_schema;
        for (schema) |f| {
            if (f.constraint.pda_seeds) |seeds| {
                for (seeds) |seed| {
                    switch (seed) {
                        .literal => {},
                        .account => |ref| {
                            var found = false;
                            for (schema) |g| {
                                if (std.mem.eql(u8, g.name, ref)) found = true;
                            }
                            if (!found)
                                @compileError("idl: instruction '" ++ ix.name ++ "' account '" ++
                                    f.name ++ "' pda seed references unknown account '" ++ ref ++ "'");
                        },
                        // A `.arg` seed must name a real field of THIS
                        // instruction's `Args` struct — checked here (unlike
                        // `.account`'s deferred `@field` resolution in
                        // `accounts.zig`, the IDL walker has `ix.Args` on
                        // hand, so it can catch a typo at IDL-emission time).
                        .arg => |ref| {
                            if (!@hasField(ix.Args, ref))
                                @compileError("idl: instruction '" ++ ix.name ++ "' account '" ++
                                    f.name ++ "' pda seed references unknown arg '" ++ ref ++ "'");
                        },
                    }
                }
            }
        }
    }
    // types[] names must be unique across accounts + extra types.
    for (program.accounts, 0..) |a, i| {
        for (program.accounts[i + 1 ..]) |b| {
            if (std.mem.eql(u8, a.name, b.name))
                @compileError("idl: duplicate account type name '" ++ a.name ++ "'");
        }
        for (program.types) |t| {
            if (std.mem.eql(u8, a.name, t.name))
                @compileError("idl: type '" ++ a.name ++ "' declared both as account and extra type");
        }
    }
}

// ---------------------------------------------------------------------------
// Tests — run under `cd vexor-sdk && zig build test` (host, vanilla 0.15.2).
//
// These prove the emitter round-trips through a REAL JSON parser (`std.json`)
// and that the emitted fields match the program's actual dispatch inputs: the
// instruction discriminator == the bytes dispatch checks, account
// writable/signer == the comptime `account_schema` constraints, PDA seeds ==
// the schema's declared seeds, and arg layouts == the Borsh structs.
// ---------------------------------------------------------------------------

const testing = std.testing;

// A representative in-file program exercising every mapped type + the PDA path.
const TestTag = enum(u8) { increment = 0, configure = 3 };
const IncArgs = struct { amount: u64 };
const ConfigureArgs = struct { flag: bool, id: PublicKey, ratio: i32, nonce: u16 };
const TestState = struct { count: u64, owner: PublicKey };

const IncAccounts = accounts.Accounts(&.{
    .{ .name = "authority", .constraint = .{ .is_signer = true } },
    .{ .name = "state", .constraint = .{
        .is_writable = true,
        .pda_seeds = &.{ .{ .literal = "state" }, .{ .account = "authority" } },
    } },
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
            .discriminator = &.{@intFromEnum(TestTag.increment)},
            .Args = IncArgs,
            .Accounts = IncAccounts,
        },
        .{
            .name = "configure",
            .discriminator = &.{@intFromEnum(TestTag.configure)},
            .Args = ConfigureArgs,
            .Accounts = ConfigAccounts,
        },
    },
    .accounts = &.{
        .{ .name = "TestState", .Layout = TestState, .discriminator = null },
    },
    .errors = &.{
        .{ .code = 6000, .name = "BadTag", .msg = "instruction tag out of range" },
    },
};

test "idl: emits parseable JSON in the Anchor-0.30 shape (spec 0.1.0)" {
    const json = try toOwnedJson(test_idl, testing.allocator);
    defer testing.allocator.free(json);
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, json, .{});
    defer parsed.deinit();
    const root = parsed.value.object;
    try testing.expectEqualStrings("TeST1111111111111111111111111111111111111111", root.get("address").?.string);
    const meta = root.get("metadata").?.object;
    try testing.expectEqualStrings("testprog", meta.get("name").?.string);
    try testing.expectEqualStrings("0.1.0", meta.get("spec").?.string);
    // All 0.30 top-level sections present.
    inline for (.{ "instructions", "accounts", "types", "events", "errors", "constants" }) |k| {
        try testing.expect(root.get(k).? == .array);
    }
    // No legacy top-level keys.
    try testing.expect(root.get("name") == null);
    try testing.expect(root.get("version") == null);
}

test "idl: instruction discriminator == the real dispatch tag bytes" {
    const json = try toOwnedJson(test_idl, testing.allocator);
    defer testing.allocator.free(json);
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, json, .{});
    defer parsed.deinit();
    const ixs = parsed.value.object.get("instructions").?.array;
    // increment (tag 0)
    try testing.expectEqualStrings("increment", ixs.items[0].object.get("name").?.string);
    const disc0 = ixs.items[0].object.get("discriminator").?.array;
    try testing.expectEqual(@as(usize, 1), disc0.items.len);
    try testing.expectEqual(@as(i64, @intFromEnum(TestTag.increment)), disc0.items[0].integer);
    // configure (tag 3, NOT positional)
    const disc1 = ixs.items[1].object.get("discriminator").?.array;
    try testing.expectEqual(@as(i64, @intFromEnum(TestTag.configure)), disc1.items[0].integer);
}

test "idl: account writable/signer == the comptime schema constraints (0.30 keys)" {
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
        try testing.expectEqual(field.constraint.is_signer, jacc.get("signer").?.bool);
        try testing.expectEqual(field.constraint.is_writable, jacc.get("writable").?.bool);
        // Legacy keys must NOT be present.
        try testing.expect(jacc.get("isSigner") == null);
        try testing.expect(jacc.get("isMut") == null);
    }
}

test "idl: arg names/types == the Borsh struct fields (incl. pubkey lowercase)" {
    const json = try toOwnedJson(test_idl, testing.allocator);
    defer testing.allocator.free(json);
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, json, .{});
    defer parsed.deinit();
    // increment: one u64 arg.
    const args0 = parsed.value.object.get("instructions").?.array.items[0].object.get("args").?.array;
    try testing.expectEqualStrings("amount", args0.items[0].object.get("name").?.string);
    try testing.expectEqualStrings("u64", args0.items[0].object.get("type").?.string);
    // configure: bool, pubkey, i32, u16 — the full primitive mapping.
    const args1 = parsed.value.object.get("instructions").?.array.items[1].object.get("args").?.array;
    try testing.expectEqualStrings("bool", args1.items[0].object.get("type").?.string);
    try testing.expectEqualStrings("pubkey", args1.items[1].object.get("type").?.string); // 0.30: lowercase
    try testing.expectEqualStrings("i32", args1.items[2].object.get("type").?.string);
    try testing.expectEqualStrings("u16", args1.items[3].object.get("type").?.string);
}

test "idl: PDA seeds come from the account_schema (const + account kinds)" {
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

test "idl: enforced `seeds` is preferred over metadata-only `pda_seeds` when both are set" {
    const P: Idl = .{
        .name = "seedpref",
        .address = "SdP11111111111111111111111111111111111111111",
        .instructions = &.{.{
            .name = "go",
            .discriminator = &.{0},
            .Args = struct {},
            .Accounts = accounts.Accounts(&.{.{ .name = "state", .constraint = .{
                .pda_seeds = &.{.{ .literal = "old" }},
                .seeds = &.{.{ .literal = "new" }},
            } } }),
        }},
    };
    const json = try toOwnedJson(P, testing.allocator);
    defer testing.allocator.free(json);
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, json, .{});
    defer parsed.deinit();
    const seeds = parsed.value.object.get("instructions").?.array.items[0].object.get("accounts").?.array.items[0].object.get("pda").?.object.get("seeds").?.array;
    // "new" = [110,101,119], NOT "old" = [111,108,100].
    try testing.expectEqual(@as(i64, 'n'), seeds.items[0].object.get("value").?.array.items[0].integer);
}

// Phase F, gap 1: a `.arg` seed emits Anchor's `IdlSeed::Arg` shape —
// `{"kind":"arg","path":"<name>"}` — GITHUB-FIRST verified against
// `coral-xyz/anchor` `idl/spec/src/lib.rs`'s `IdlSeedArg{ path: String }`
// (the same struct Codama's `@codama/nodes-from-anchor` consumes), NOT
// assumed from memory.
test "idl: seeds .arg emits Anchor's {\"kind\":\"arg\",\"path\":...} shape" {
    const P: Idl = .{
        .name = "argseed",
        .address = "ArgSd111111111111111111111111111111111111111",
        .instructions = &.{.{
            .name = "go",
            .discriminator = &.{0},
            .Args = struct { epoch: u64 },
            .Accounts = accounts.Accounts(&.{.{ .name = "journal", .constraint = .{
                .seeds = &.{ .{ .literal = "journal" }, .{ .arg = "epoch" } },
            } } }),
        }},
    };
    const json = try toOwnedJson(P, testing.allocator);
    defer testing.allocator.free(json);
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, json, .{});
    defer parsed.deinit();
    const seeds = parsed.value.object.get("instructions").?.array.items[0].object.get("accounts").?.array.items[0].object.get("pda").?.object.get("seeds").?.array;
    try testing.expectEqualStrings("const", seeds.items[0].object.get("kind").?.string);
    try testing.expectEqualStrings("arg", seeds.items[1].object.get("kind").?.string);
    try testing.expectEqualStrings("epoch", seeds.items[1].object.get("path").?.string);
    // No stray "value"/"account" keys on an arg-kind seed node.
    try testing.expect(seeds.items[1].object.get("value") == null);
    try testing.expect(seeds.items[1].object.get("account") == null);
}

test "idl: has_one emits Anchor's account-level \"relations\" field" {
    const P: Idl = .{
        .name = "rel",
        .address = "Rel1111111111111111111111111111111111111111",
        .instructions = &.{.{
            .name = "go",
            .discriminator = &.{0},
            .Args = struct {},
            .Accounts = accounts.Accounts(&.{
                .{ .name = "authority", .constraint = .{} },
                .{ .name = "vault", .constraint = .{ .has_one = .{ .target = "authority", .data_offset = 0 } } },
            }),
        }},
    };
    const json = try toOwnedJson(P, testing.allocator);
    defer testing.allocator.free(json);
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, json, .{});
    defer parsed.deinit();
    const accts = parsed.value.object.get("instructions").?.array.items[0].object.get("accounts").?.array;
    try testing.expect(accts.items[0].object.get("relations") == null); // authority itself has no has_one
    const relations = accts.items[1].object.get("relations").?.array;
    try testing.expectEqualStrings("authority", relations.items[0].string);
}

test "idl: accounts[] carry only {name,discriminator}; layout is a types[] node" {
    const json = try toOwnedJson(test_idl, testing.allocator);
    defer testing.allocator.free(json);
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, json, .{});
    defer parsed.deinit();
    const acc = parsed.value.object.get("accounts").?.array.items[0].object;
    try testing.expectEqualStrings("TestState", acc.get("name").?.string);
    try testing.expectEqual(@as(usize, 0), acc.get("discriminator").?.array.items.len);
    try testing.expect(acc.get("type") == null); // layout inline would be legacy
    // The layout lives in types[] under the same name (Codama requires this).
    const t = parsed.value.object.get("types").?.array.items[0].object;
    try testing.expectEqualStrings("TestState", t.get("name").?.string);
    const fields = t.get("type").?.object.get("fields").?.array;
    try testing.expectEqualStrings("count", fields.items[0].object.get("name").?.string);
    try testing.expectEqualStrings("u64", fields.items[0].object.get("type").?.string);
    try testing.expectEqualStrings("pubkey", fields.items[1].object.get("type").?.string);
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

test "idl: errors[] publish the 6000-offset codes verbatim" {
    const json = try toOwnedJson(test_idl, testing.allocator);
    defer testing.allocator.free(json);
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, json, .{});
    defer parsed.deinit();
    const e = parsed.value.object.get("errors").?.array.items[0].object;
    try testing.expectEqual(@as(i64, 6000), e.get("code").?.integer);
    try testing.expectEqualStrings("BadTag", e.get("name").?.string);
}

test "idl: fixed [N]u8 maps to an array type, NOT bytes (unprefixed Borsh layout)" {
    const ArrArgs = struct { seed: [4]u8 };
    const P: Idl = .{
        .name = "arr",
        .address = "Arr11111111111111111111111111111111111111111",
        .instructions = &.{.{
            .name = "go",
            .discriminator = &.{7},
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

test "idl: anchor sighash discriminators match the verified Anchor vectors" {
    // Vectors verified against generated Anchor IDLs (framework study):
    //   sha256("global:initialize")[0..8]  = [175,175,109,31,13,152,155,237]
    //   sha256("account:NewAccount")[0..8] = [176,95,4,118,91,177,125,232]
    const ix = comptime anchorInstructionDiscriminator("initialize");
    try testing.expectEqualSlices(u8, &.{ 175, 175, 109, 31, 13, 152, 155, 237 }, &ix);
    const acct = comptime anchorAccountDiscriminator("NewAccount");
    try testing.expectEqualSlices(u8, &.{ 176, 95, 4, 118, 91, 177, 125, 232 }, &acct);
}

test "idl: shortTypeName strips the module qualifier" {
    try testing.expectEqualStrings("TestState", shortTypeName(TestState));
}

// =============================================================================
// Phase D: IDL type nodes for variable-length Borsh (Vec/Option/String/bytes).
// Mirrors the framework-compatibility study §5b Codama node encodings:
// sizePrefixTypeNode (Vec/bytes/string, u32 LE) and optionTypeNode (u8 tag).
// =============================================================================

const MemoArgs = struct {
    text: String,
    tags: []const u8,
    scores: []const u32,
    referrer: ?PublicKey,
};

const memo_idl: Idl = .{
    .name = "memotest",
    .address = "MeMo1111111111111111111111111111111111111111",
    .instructions = &.{
        .{
            .name = "post_memo",
            .discriminator = &.{0},
            .Args = MemoArgs,
            .Accounts = accounts.Accounts(&.{.{ .name = "authority", .constraint = .{ .is_signer = true } }}),
        },
    },
};

test "idl: String field maps to the bare \"string\" primitive" {
    const json = try toOwnedJson(memo_idl, testing.allocator);
    defer testing.allocator.free(json);
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, json, .{});
    defer parsed.deinit();
    const args = parsed.value.object.get("instructions").?.array.items[0].object.get("args").?.array;
    try testing.expectEqualStrings("text", args.items[0].object.get("name").?.string);
    try testing.expectEqualStrings("string", args.items[0].object.get("type").?.string);
}

test "idl: []const u8 field maps to the bare \"bytes\" primitive (Vec<u8>, not a fixed array)" {
    const json = try toOwnedJson(memo_idl, testing.allocator);
    defer testing.allocator.free(json);
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, json, .{});
    defer parsed.deinit();
    const args = parsed.value.object.get("instructions").?.array.items[0].object.get("args").?.array;
    try testing.expectEqualStrings("tags", args.items[1].object.get("name").?.string);
    try testing.expectEqualStrings("bytes", args.items[1].object.get("type").?.string);
}

test "idl: []const u32 field maps to {\"vec\":\"u32\"}" {
    const json = try toOwnedJson(memo_idl, testing.allocator);
    defer testing.allocator.free(json);
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, json, .{});
    defer parsed.deinit();
    const args = parsed.value.object.get("instructions").?.array.items[0].object.get("args").?.array;
    try testing.expectEqualStrings("scores", args.items[2].object.get("name").?.string);
    const t = args.items[2].object.get("type").?;
    try testing.expect(t == .object);
    try testing.expectEqualStrings("u32", t.object.get("vec").?.string);
}

test "idl: ?PublicKey field maps to {\"option\":\"pubkey\"}" {
    const json = try toOwnedJson(memo_idl, testing.allocator);
    defer testing.allocator.free(json);
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, json, .{});
    defer parsed.deinit();
    const args = parsed.value.object.get("instructions").?.array.items[0].object.get("args").?.array;
    try testing.expectEqualStrings("referrer", args.items[3].object.get("name").?.string);
    const t = args.items[3].object.get("type").?;
    try testing.expect(t == .object);
    try testing.expectEqualStrings("pubkey", t.object.get("option").?.string);
}

test "idl: nested {\"vec\":{\"option\":...}} composes for a Vec<Option<T>>-shaped field" {
    const NestArgs = struct { items: []const ?u32 };
    const P: Idl = .{
        .name = "nest",
        .address = "Nest111111111111111111111111111111111111111",
        .instructions = &.{.{
            .name = "go",
            .discriminator = &.{1},
            .Args = NestArgs,
            .Accounts = accounts.Accounts(&.{}),
        }},
    };
    const json = try toOwnedJson(P, testing.allocator);
    defer testing.allocator.free(json);
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, json, .{});
    defer parsed.deinit();
    const t = parsed.value.object.get("instructions").?.array.items[0].object.get("args").?.array.items[0].object.get("type").?;
    try testing.expect(t == .object);
    const vec_elem = t.object.get("vec").?;
    try testing.expect(vec_elem == .object);
    try testing.expectEqualStrings("u32", vec_elem.object.get("option").?.string);
}

// =============================================================================
// Phase E, item 5: IDL emission for a `union(enum)` data-enum. Shape verified
// against `otter-sec/anchor`'s `idl/spec/src/lib.rs` (this pass, `gh`-fetched
// — see `writeEnumTypeDef`'s doc comment) — variants[] carries {name} for a
// unit variant (NO "fields" key), {name,fields:[{name,type}...]} for a
// struct-like variant, {name,fields:[<bare type>]} for a tuple-style one.
// =============================================================================

const EventTag = enum(u8) { ping, moved, renamed };
const Event = union(EventTag) {
    ping: void,
    moved: struct { x: i32, y: i32 },
    renamed: [8]u8,
};

test "idl: unit variant emits {name} with NO \"fields\" key" {
    const P: Idl = .{
        .name = "ev",
        .address = "Ev1111111111111111111111111111111111111111",
        .instructions = &.{},
        .types = &.{.{ .name = "Event", .Layout = Event }},
    };
    const json = try toOwnedJson(P, testing.allocator);
    defer testing.allocator.free(json);
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, json, .{});
    defer parsed.deinit();
    const t = parsed.value.object.get("types").?.array.items[0].object;
    try testing.expectEqualStrings("Event", t.get("name").?.string);
    try testing.expectEqualStrings("enum", t.get("type").?.object.get("kind").?.string);
    const variants = t.get("type").?.object.get("variants").?.array;
    try testing.expectEqual(@as(usize, 3), variants.items.len);
    try testing.expectEqualStrings("ping", variants.items[0].object.get("name").?.string);
    try testing.expect(variants.items[0].object.get("fields") == null);
}

test "idl: struct-like variant emits Named fields ({name,type} per field, declaration order)" {
    const P: Idl = .{
        .name = "ev",
        .address = "Ev1111111111111111111111111111111111111111",
        .instructions = &.{},
        .types = &.{.{ .name = "Event", .Layout = Event }},
    };
    const json = try toOwnedJson(P, testing.allocator);
    defer testing.allocator.free(json);
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, json, .{});
    defer parsed.deinit();
    const variants = parsed.value.object.get("types").?.array.items[0].object.get("type").?.object.get("variants").?.array;
    const moved = variants.items[1].object;
    try testing.expectEqualStrings("moved", moved.get("name").?.string);
    const fields = moved.get("fields").?.array;
    try testing.expectEqual(@as(usize, 2), fields.items.len);
    try testing.expectEqualStrings("x", fields.items[0].object.get("name").?.string);
    try testing.expectEqualStrings("i32", fields.items[0].object.get("type").?.string);
    try testing.expectEqualStrings("y", fields.items[1].object.get("name").?.string);
    try testing.expectEqualStrings("i32", fields.items[1].object.get("type").?.string);
}

test "idl: tuple-style single-payload variant emits a BARE type token (no name wrapper)" {
    const P: Idl = .{
        .name = "ev",
        .address = "Ev1111111111111111111111111111111111111111",
        .instructions = &.{},
        .types = &.{.{ .name = "Event", .Layout = Event }},
    };
    const json = try toOwnedJson(P, testing.allocator);
    defer testing.allocator.free(json);
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, json, .{});
    defer parsed.deinit();
    const variants = parsed.value.object.get("types").?.array.items[0].object.get("type").?.object.get("variants").?.array;
    const renamed = variants.items[2].object;
    try testing.expectEqualStrings("renamed", renamed.get("name").?.string);
    const fields = renamed.get("fields").?.array;
    try testing.expectEqual(@as(usize, 1), fields.items.len);
    // A single BARE type token — {"array":["u8",8]} — not {"name":...,"type":...}.
    try testing.expect(fields.items[0] == .object);
    try testing.expect(fields.items[0].object.get("name") == null);
    const arr = fields.items[0].object.get("array").?.array;
    try testing.expectEqualStrings("u8", arr.items[0].string);
    try testing.expectEqual(@as(i64, 8), arr.items[1].integer);
}

test "idl: an instruction arg typed as a data-enum references {defined} + a matching types[] enum node" {
    const EnumArgs = struct { event: Event };
    const P: Idl = .{
        .name = "ev",
        .address = "Ev1111111111111111111111111111111111111111",
        .instructions = &.{.{
            .name = "emit",
            .discriminator = &.{0},
            .Args = EnumArgs,
            .Accounts = accounts.Accounts(&.{}),
        }},
        .types = &.{.{ .name = "Event", .Layout = Event }},
    };
    const json = try toOwnedJson(P, testing.allocator);
    defer testing.allocator.free(json);
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, json, .{});
    defer parsed.deinit();
    const arg_type = parsed.value.object.get("instructions").?.array.items[0].object.get("args").?.array.items[0].object.get("type").?;
    try testing.expectEqualStrings("Event", arg_type.object.get("defined").?.object.get("name").?.string);
    const types = parsed.value.object.get("types").?.array;
    try testing.expectEqualStrings("Event", types.items[0].object.get("name").?.string);
    try testing.expectEqualStrings("enum", types.items[0].object.get("type").?.object.get("kind").?.string);
}

test "idl: a bare payload-free enum(u8) still maps to plain \"u8\", NOT an enum-with-variants node" {
    // Distinguishes the OLD plain-enum path (unchanged) from the NEW
    // union(enum) data-enum path (this section) — same wire byte, different
    // IDL shape, because they are different Zig type KINDS.
    const PlainArgs = struct { tag: enum(u8) { a, b } };
    const P: Idl = .{
        .name = "plain",
        .address = "Pl1111111111111111111111111111111111111111",
        .instructions = &.{.{
            .name = "go",
            .discriminator = &.{0},
            .Args = PlainArgs,
            .Accounts = accounts.Accounts(&.{}),
        }},
    };
    const json = try toOwnedJson(P, testing.allocator);
    defer testing.allocator.free(json);
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, json, .{});
    defer parsed.deinit();
    const t = parsed.value.object.get("instructions").?.array.items[0].object.get("args").?.array.items[0].object.get("type").?;
    try testing.expect(t == .string);
    try testing.expectEqualStrings("u8", t.string);
}

test "idl: a Vec<String>-typed account field round-trips through a types[] node" {
    const TagList = struct { tags: []const String };
    const P: Idl = .{
        .name = "taglist",
        .address = "TagL1111111111111111111111111111111111111111",
        .instructions = &.{},
        .accounts = &.{.{ .name = "TagList", .Layout = TagList, .discriminator = null }},
    };
    const json = try toOwnedJson(P, testing.allocator);
    defer testing.allocator.free(json);
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, json, .{});
    defer parsed.deinit();
    const t = parsed.value.object.get("types").?.array.items[0].object;
    try testing.expectEqualStrings("TagList", t.get("name").?.string);
    const field = t.get("type").?.object.get("fields").?.array.items[0].object;
    try testing.expectEqualStrings("tags", field.get("name").?.string);
    const ft = field.get("type").?;
    try testing.expect(ft == .object);
    try testing.expectEqualStrings("string", ft.object.get("vec").?.string);
}
