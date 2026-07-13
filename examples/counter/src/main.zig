//! Counter — a small but real Solana program written with the vexor-sdk.
//!
//! It demonstrates the Phase-B layer end to end:
//!   * `vexor.entrypoint.run` — hides the input-region plumbing.
//!   * `vexor.borsh` — the instruction discriminant + payload are decoded from
//!     Borsh bytes, generated from the Zig type at comptime.
//!   * `vexor.accounts.Accounts(schema)` — COMPTIME account validation: the
//!     authority must sign, and the counter account must be program-owned and
//!     writable. A missing signer / owner-confusion / substitution is rejected
//!     before any state is touched.
//!   * `vexor.pda` — the counter account address is verified to be the PDA
//!     `["counter", authority]` under this program (runtime substitution guard
//!     for a non-constant address).
//!   * `vexor.cpi` — `Fund` performs a System-Program lamport transfer via the
//!     typed CPI helper (exercises the invoke path).
//!   * `vexor.fmt.logKv` — logs the new count WITHOUT the std.fmt bigint stack
//!     trap found in Phase A.
//!
//! Counter account layout (Borsh): { count: u64 } (8 bytes).

const vexor = @import("vexor_sdk");
const PublicKey = vexor.PublicKey;

/// This program's id (placeholder; any 32-byte key works for the .so + VM run).
const program_id = PublicKey.comptimeFromBase58("Coun1er1111111111111111111111111111111111111");

/// On-chain state stored in the counter PDA account's data.
const CounterState = struct {
    count: u64,
};

/// Instruction set. The 1-byte discriminant selects the handler; the remaining
/// bytes are the Borsh-encoded payload for that variant.
const Tag = enum(u8) {
    /// Increment the counter by `amount`. Payload: { amount: u64 }.
    increment = 0,
    /// Fund the counter account with `lamports` from the authority via a
    /// System-Program transfer CPI. Payload: { lamports: u64 }.
    fund = 1,
};

const IncrementArgs = struct { amount: u64 };
const FundArgs = struct { lamports: u64 };

/// Accounts schema for `increment`: comptime-validated.
///   [0] authority — must sign.
///   [1] counter   — must be writable and owned by THIS program.
const IncrementAccounts = vexor.accounts.Accounts(&.{
    .{ .name = "authority", .constraint = .{ .is_signer = true } },
    .{ .name = "counter", .constraint = .{ .is_writable = true, .owner = program_id } },
});

/// Accounts schema for `fund`: authority signs & is writable (pays), counter
/// writable (receives). Owner check omitted — the System Program owns a
/// freshly-created account; the PDA identity is verified at runtime instead.
const FundAccounts = vexor.accounts.Accounts(&.{
    .{ .name = "authority", .constraint = .{ .is_signer = true, .is_writable = true } },
    .{ .name = "counter", .constraint = .{ .is_writable = true } },
});

pub const Counter = struct {
    pub fn process(ctx: *const vexor.Context) !void {
        if (ctx.data.len == 0) return error.MissingInstructionTag;
        const tag = vexor.borsh.deserialize(Tag, ctx.data[0..1]) catch return error.BadInstructionTag;
        const payload = ctx.data[1..];
        switch (tag) {
            .increment => try increment(ctx, payload),
            .fund => try fund(ctx, payload),
        }
    }

    fn increment(ctx: *const vexor.Context, payload: []const u8) !void {
        const accts = try IncrementAccounts.parse(ctx);
        const args = try vexor.borsh.deserialize(IncrementArgs, payload);

        // Runtime substitution guard: prove counter is the PDA for this
        // authority under this program (the address is not a compile-time
        // constant, so this is the runtime analog of an `address` constraint).
        _ = vexor.pda.deriveAndVerify(
            accts.counter.id(),
            .{ "counter", &accts.authority.id().bytes },
            program_id,
        ) catch return error.CounterPdaMismatch;

        const data = accts.counter.data();
        if (data.len < vexor.borsh.sizeOf(CounterState)) return error.CounterAccountTooSmall;

        var state = try vexor.borsh.deserialize(CounterState, data);
        state.count +%= args.amount;
        _ = try vexor.borsh.serialize(CounterState, state, data);

        vexor.fmt.logKv("counter", state.count);
    }

    fn fund(ctx: *const vexor.Context, payload: []const u8) !void {
        const accts = try FundAccounts.parse(ctx);
        const args = try vexor.borsh.deserialize(FundArgs, payload);
        // Typed System-Program transfer CPI (authority -> counter).
        try vexor.cpi.systemTransfer(accts.authority, accts.counter, args.lamports);
        vexor.log.log("counter: funded");
    }
};

export fn entrypoint(input: [*]u8) callconv(.c) u64 {
    return vexor.entrypoint.run(input, Counter);
}
