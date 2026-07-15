//! Vault — a second real vexor-sdk program with a DIFFERENT constraint set than
//! `counter`, exercising the discriminator guard plus PDA + CPI end to end.
//!
//! What it demonstrates that `counter` does not:
//!   * `discriminator` constraint — the vault account must carry the 8-byte tag
//!     "VAULTV01" (Anchor-style account-type guard against wrong-type /
//!     uninitialized accounts), on top of signer/writable/owner.
//!   * a typed CPI on the `withdraw` path (System-Program transfer).
//!
//! Vault account layout (16 bytes): [8-byte discriminator "VAULTV01"][u64 balance LE].

const builtin = @import("builtin");
const vexor = @import("vexor_sdk");
const PublicKey = vexor.PublicKey;

/// This program's id (placeholder; any 32-byte key works for the .so + VM run).
const program_id = PublicKey.comptimeFromBase58("Vau1t11111111111111111111111111111111111111");

/// The 8-byte account-type discriminator this program stamps on its vault PDA.
const VAULT_DISCRIMINATOR = "VAULTV01";

const Tag = enum(u8) {
    /// Add `amount` to the vault balance. Payload: { amount: u64 }.
    deposit = 0,
    /// Move `amount` lamports authority -> recipient via a System-Program CPI.
    withdraw = 1,
};

const DepositArgs = struct { amount: u64 };
const WithdrawArgs = struct { amount: u64 };

/// `deposit`: authority signs & pays; vault is program-owned, writable, and
/// carries the VAULTV01 discriminator (wrong-type guard). Different constraint
/// set than counter (adds the discriminator check).
const DepositAccounts = vexor.accounts.Accounts(&.{
    .{ .name = "authority", .constraint = .{ .is_signer = true, .is_writable = true } },
    .{
        .name = "vault",
        .constraint = .{
            .is_writable = true,
            .owner = program_id,
            .discriminator = VAULT_DISCRIMINATOR,
            // vault is the PDA ["vault", authority] — declared here so the IDL
            // emits pda.seeds (clients auto-derive); the runtime check remains the
            // deriveAndVerify call in deposit() until Phase D enforces it in parse.
            .pda_seeds = &.{ .{ .literal = "vault" }, .{ .account = "authority" } },
        },
    },
});

/// `withdraw`: authority signs (pays), recipient receives.
const WithdrawAccounts = vexor.accounts.Accounts(&.{
    .{ .name = "authority", .constraint = .{ .is_signer = true, .is_writable = true } },
    .{ .name = "recipient", .constraint = .{ .is_writable = true } },
});

/// IDL manifest (Phase C). Unlike counter, the `vault` account carries an
/// explicit 8-byte ASCII discriminator ("VAULTV01") — emitted verbatim as the
/// account `discriminator` bytes (NOT an Anchor sha256 hash). Single source of
/// truth: references the real `Tag`, `*Args`, `*Accounts`, and PDA seeds.
///
/// The on-chain layout is [8-byte "VAULTV01"][u64 balance]. The IDL `Layout`
/// below describes the payload AFTER the tag (just `{ balance: u64 }`); the tag
/// itself is reported separately as the account `discriminator`.
const VaultState = struct { balance: u64 };

pub const program_idl: vexor.idl.Idl = .{
    .name = "vault",
    .version = "0.1.0",
    .address = "Vau1t11111111111111111111111111111111111111",
    .instructions = &.{
        .{
            .name = "deposit",
            .discriminator = &.{@intFromEnum(Tag.deposit)},
            .Args = DepositArgs,
            .Accounts = DepositAccounts,
        },
        .{
            .name = "withdraw",
            .discriminator = &.{@intFromEnum(Tag.withdraw)},
            .Args = WithdrawArgs,
            .Accounts = WithdrawAccounts,
        },
    },
    .accounts = &.{
        .{ .name = "VaultState", .Layout = VaultState, .discriminator = VAULT_DISCRIMINATOR },
    },
    .errors = Vault.program_errors,
};

pub const Vault = struct {
    /// The program's custom errors — 6000-offset per the Anchor convention.
    /// ONE table for both the entrypoint's return codes (a thrown
    /// `error.VaultPdaMismatch` returns `Custom(6002)`) and the IDL `errors[]`.
    pub const program_errors = &[_]vexor.errors.ErrorCode{
        .{ .code = 6000, .name = "MissingInstructionTag", .msg = "instruction data was empty" },
        .{ .code = 6001, .name = "BadInstructionTag", .msg = "unknown instruction discriminant" },
        .{ .code = 6002, .name = "VaultPdaMismatch", .msg = "vault is not the PDA for this authority" },
        .{ .code = 6003, .name = "VaultAccountTooSmall", .msg = "vault account data is undersized" },
    };

    pub fn process(ctx: *const vexor.Context) !void {
        if (ctx.data.len == 0) return error.MissingInstructionTag;
        const tag = vexor.borsh.deserialize(Tag, ctx.data[0..1]) catch return error.BadInstructionTag;
        const payload = ctx.data[1..];
        switch (tag) {
            .deposit => try deposit(ctx, payload),
            .withdraw => try withdraw(ctx, payload),
        }
    }

    fn deposit(ctx: *const vexor.Context, payload: []const u8) !void {
        const accts = try DepositAccounts.parse(ctx, .{});
        const args = try vexor.borsh.deserialize(DepositArgs, payload);

        // Runtime substitution guard: vault must be PDA ["vault", authority].
        _ = vexor.pda.deriveAndVerify(
            accts.vault.id(),
            .{ "vault", &accts.authority.id().bytes },
            program_id,
        ) catch return error.VaultPdaMismatch;

        const data = accts.vault.data();
        if (data.len < 16) return error.VaultAccountTooSmall;

        // Balance lives immediately after the 8-byte discriminator.
        var balance = try vexor.borsh.deserialize(u64, data[8..16]);
        balance +%= args.amount;
        _ = try vexor.borsh.serialize(u64, balance, data[8..16]);

        vexor.fmt.logKv("vault.balance", balance);
    }

    fn withdraw(ctx: *const vexor.Context, payload: []const u8) !void {
        const accts = try WithdrawAccounts.parse(ctx, .{});
        const args = try vexor.borsh.deserialize(WithdrawArgs, payload);
        // Typed System-Program transfer CPI (authority -> recipient).
        try vexor.cpi.systemTransfer(accts.authority, accts.recipient, args.amount);
        vexor.log.log("vault: withdrew");
    }
};

fn entrypointImpl(input: [*]u8) callconv(.c) u64 {
    return vexor.entrypoint.run(input, Vault);
}

comptime {
    // Export the sBPF `entrypoint` ONLY for the on-chain library build (see the
    // counter example for the full rationale). Host IDL generation imports this
    // module as an executable, where the export — and its sbf-gated dispatch —
    // is omitted. The on-chain object is byte-identical, so the vault CU anchor
    // (1793) is unaffected.
    if (builtin.output_mode == .Lib) {
        @export(&entrypointImpl, .{ .name = "entrypoint" });
    }
}
