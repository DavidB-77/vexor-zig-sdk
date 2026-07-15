//! Escrow — Phase E example. Exercises the constraint DSL end-to-end
//! (`has_one`, enforced `seeds`+`bump`, `init`, `close`) in one program, plus
//! a `union(enum)` data-enum instruction arg (item 5), the same way `counter`
//! exercised PDAs/CPI and `memo` exercised variable-length Borsh for their
//! respective phases.
//!
//! Two instructions:
//!   * `make(amount)`   — `escrow` is a PDA `["escrow", maker]`, CREATED via
//!     the `init` constraint (payer = `maker`, space = `borsh.sizeOf
//!     (EscrowState)`, owner = this program). No hand-rolled CreateAccount
//!     CPI in the handler — the schema declares intent, `parse()` does the
//!     rest (Anchor-parity: what used to be `#[account(init, payer=maker,
//!     space=..., seeds=[...], bump)]`).
//!   * `cancel(reason)` — `escrow` is re-derived (enforced `seeds`, catches
//!     substitution) and MUST reference `maker` in its own data (`has_one`,
//!     catches a maker/escrow mismatch attack). The handler calls the
//!     generated `closeAccount` to drain `escrow`'s lamports back to `maker`
//!     and hand the account back to the System Program — explicit, not
//!     automatic (this SDK has no Anchor-style `exit()` hook; see
//!     `accounts.zig`'s module doc comment). `reason` is a data-enum
//!     (`union(ReasonTag)`) purely to exercise item 5's IDL/Borsh path in a
//!     real instruction, not because a real escrow needs it.
//!
//! **Build note:** on-chain compilation needs the 0.16 `solana-zig` fork
//! (this repo's other examples share the same requirement); this file DOES
//! build and its `program_idl` DOES emit under vanilla host Zig 0.15.2 via
//! `zig build idl` (see the root `build.zig`), which is how its `idl.json`
//! fixture below was produced and gated through Codama.

const builtin = @import("builtin");
const std = @import("std");
const vexor = @import("vexor_sdk");
const PublicKey = vexor.PublicKey;
const borsh = vexor.borsh;

const program_id = PublicKey.comptimeFromBase58("Escrow1111111111111111111111111111111111111");

/// On-chain state stored in the escrow PDA account's data (Borsh, no leading
/// discriminator — same minimal-tag convention `vault`/`memo` use).
const EscrowState = struct {
    /// `has_one` target: must equal the `maker` schema account's key.
    maker: PublicKey,
    amount: u64,
};

const Tag = enum(u8) {
    make = 0,
    cancel = 1,
};

/// A `union(enum)` data-enum instruction arg (Phase E, item 5) — carried
/// purely to exercise the new Borsh/IDL data-enum path end to end; a real
/// escrow's `cancel` doesn't need a reason code.
const ReasonTag = enum(u8) { user_requested, expired, other };
const Reason = union(ReasonTag) {
    user_requested: void,
    expired: void,
    other: struct { code: u16 },
};

const MakeArgs = struct { amount: u64 };
const CancelArgs = struct { reason: Reason };

/// `make`: `maker` funds a fresh PDA escrow account via the `init`
/// constraint — seeds `["escrow", maker]`, space = `EscrowState`'s Borsh
/// size, owned by this program. No `system_program` schema entry is needed
/// here beyond what `init` itself requires by name ("system_program",
/// `Init`'s default) — declared explicitly so the IDL/clients see it.
const MakeAccounts = vexor.accounts.Accounts(&.{
    .{ .name = "maker", .constraint = .{ .is_signer = true, .is_writable = true } },
    .{ .name = "escrow", .constraint = .{
        .is_writable = true,
        .seeds = &.{ .{ .literal = "escrow" }, .{ .account = "maker" } },
        .init = .{
            .space = .{ .borsh = EscrowState },
            .payer = "maker",
            .owner = program_id,
        },
    } },
    .{ .name = "system_program", .constraint = .{ .address = vexor.cpi.system_program_id } },
});

/// `cancel`: re-derives `escrow` (enforced `seeds` — substitution guard) AND
/// requires `escrow.maker == maker.key()` (`has_one` — cross-account
/// reference guard, catches a caller passing SOMEONE ELSE's escrow against
/// their own `maker` signature).
const CancelAccounts = vexor.accounts.Accounts(&.{
    .{ .name = "maker", .constraint = .{ .is_signer = true, .is_writable = true } },
    .{ .name = "escrow", .constraint = .{
        .is_writable = true,
        .seeds = &.{ .{ .literal = "escrow" }, .{ .account = "maker" } },
        .has_one = .{ .target = "maker", .data_offset = 0 }, // EscrowState.maker is field 0
    } },
});

pub const program_idl: vexor.idl.Idl = .{
    .name = "escrow",
    .version = "0.1.0",
    .address = "Escrow1111111111111111111111111111111111111",
    .instructions = &.{
        .{
            .name = "make",
            .discriminator = &.{@intFromEnum(Tag.make)},
            .Args = MakeArgs,
            .Accounts = MakeAccounts,
        },
        .{
            .name = "cancel",
            .discriminator = &.{@intFromEnum(Tag.cancel)},
            .Args = CancelArgs,
            .Accounts = CancelAccounts,
        },
    },
    .accounts = &.{
        .{ .name = "EscrowState", .Layout = EscrowState, .discriminator = null },
    },
    .types = &.{
        .{ .name = "Reason", .Layout = Reason },
    },
    .errors = Escrow.program_errors,
};

pub const Escrow = struct {
    pub const program_errors = &[_]vexor.errors.ErrorCode{
        .{ .code = 6000, .name = "MissingInstructionTag", .msg = "instruction data was empty" },
        .{ .code = 6001, .name = "BadInstructionTag", .msg = "unknown instruction discriminant" },
    };

    pub fn process(ctx: *const vexor.Context) !void {
        if (ctx.data.len == 0) return error.MissingInstructionTag;
        const tag = borsh.deserialize(Tag, ctx.data[0..1]) catch return error.BadInstructionTag;
        const payload = ctx.data[1..];
        switch (tag) {
            .make => try make(ctx, payload),
            .cancel => try cancel(ctx, payload),
        }
    }

    fn make(ctx: *const vexor.Context, payload: []const u8) !void {
        const args = try borsh.deserialize(MakeArgs, payload);
        // MakeAccounts declares an enforced `seeds` field (escrow), so
        // parse() returns {bound, bumps} rather than a bare struct — see
        // accounts.zig's `ParseResult`.
        const r = try MakeAccounts.parse(ctx, .{});
        const accts = r.bound;

        // `init` already created + owns `accts.escrow` by the time parse()
        // returns; write the initial state through it directly.
        var state: EscrowState = .{ .maker = accts.maker.id(), .amount = args.amount };
        _ = try borsh.serialize(EscrowState, state, accts.escrow.data());
        _ = &state;

        vexor.fmt.logKv("escrow.amount", args.amount);
    }

    fn cancel(ctx: *const vexor.Context, payload: []const u8) !void {
        const args = try borsh.deserialize(CancelArgs, payload);
        const r = try CancelAccounts.parse(ctx, .{});
        const accts = r.bound;

        // Explicit close (no exit()-time auto-close in this SDK) — drains
        // escrow's lamports to maker and hands escrow back to System.
        try CancelAccounts.closeAccount(&accts, "escrow", "maker");

        switch (args.reason) {
            .user_requested, .expired => {},
            .other => |o| vexor.fmt.logKv("escrow.cancel_code", o.code),
        }
    }
};

fn entrypointImpl(input: [*]u8) callconv(.c) u64 {
    return vexor.entrypoint.run(input, Escrow);
}

comptime {
    // Export the sBPF `entrypoint` ONLY for the on-chain library build — see
    // the counter example for the full rationale (host IDL generation
    // imports this module as an executable, where the export is omitted).
    if (builtin.output_mode == .Lib) {
        @export(&entrypointImpl, .{ .name = "entrypoint" });
    }
}
