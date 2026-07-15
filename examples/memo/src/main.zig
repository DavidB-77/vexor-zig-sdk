//! Memo — a third vexor-sdk example, added for Phase D. Its whole purpose is
//! to exercise the NEW variable-length Borsh surface (`Vec<T>`, `String`,
//! `Option<T>`) end to end, on the real on-chain dispatch path, the same way
//! `counter` exercises PDAs/CPI and `vault` exercises the discriminator guard.
//!
//! `post_memo` decodes an instruction-args struct with all three new shapes
//! in one type:
//!   * `text: vexor.borsh.String`   — Borsh `String` (UTF-8, u32 LE length).
//!   * `tags: []const u8`           — Borsh `Vec<u8>` / "bytes".
//!   * `scores: []const u32`        — Borsh `Vec<u32>` (non-u8 element; the
//!     ONE case that actually allocates — see borsh.zig's module doc comment
//!     "Allocation story").
//!   * `referrer: ?vexor.PublicKey` — Borsh `Option<pubkey>`.
//!
//! `vexor.borsh.deserializeAlloc` decodes all four fields in a single call.
//! `text`/`tags`/`referrer` are zero-copy (borrowed straight from the
//! instruction data already in the input region); only `scores` calls the
//! allocator (`vexor.sol.allocator.allocator`, the base SDK's 32 KB
//! fixed-buffer bump allocator at `0x300000000`) — the recommended on-chain
//! pattern documented in borsh.zig.
//!
//! Because `init`/`realloc` account constraints are out of scope for this
//! phase (they're the bigger Phase-D constraint-DSL item, still queued — see
//! the repo README roadmap), the memo account itself stays FIXED size: the
//! decoded variable-length data is folded into a small fixed digest record
//! rather than stored verbatim. This keeps the example self-contained without
//! reaching into unimplemented account-resizing.
//!
//! Memo account layout (Borsh, fixed): { count: u64, last_text_len: u32,
//! last_score_sum: u64, has_referrer: bool, digest: [32]u8 } (53 bytes).

const builtin = @import("builtin");
const std = @import("std");
const vexor = @import("vexor_sdk");
const PublicKey = vexor.PublicKey;

/// This program's id (placeholder; any 32-byte key works for the .so + host
/// IDL/test run, same convention as `counter`/`vault`).
const program_id = PublicKey.comptimeFromBase58("Memo111111111111111111111111111111111111111");

/// On-chain state stored in the memo PDA account's data — fixed-size (see
/// module doc comment for why the raw variable-length payload isn't stored
/// verbatim in this phase).
const MemoState = struct {
    count: u64,
    last_text_len: u32,
    last_score_sum: u64,
    has_referrer: bool,
    digest: [32]u8,
};

const Tag = enum(u8) {
    /// Post a memo. Payload: Borsh-encoded `PostMemoArgs` (String + two Vecs
    /// + an Option — the Phase-D variable-length surface, exercised together).
    post_memo = 0,
};

/// Instruction args exercising every Phase-D variable-length shape at once.
const PostMemoArgs = struct {
    text: vexor.borsh.String,
    tags: []const u8,
    scores: []const u32,
    referrer: ?PublicKey,
};

/// Accounts schema for `post_memo`: authority signs; memo is writable,
/// program-owned, and the PDA `["memo", authority]`.
const PostMemoAccounts = vexor.accounts.Accounts(&.{
    .{ .name = "authority", .constraint = .{ .is_signer = true } },
    .{ .name = "memo", .constraint = .{
        .is_writable = true,
        .owner = program_id,
        .pda_seeds = &.{ .{ .literal = "memo" }, .{ .account = "authority" } },
    } },
});

/// IDL manifest (Phase C infra, Phase D content) — `text`/`tags`/`scores`/
/// `referrer` emit as `"string"`/`"bytes"`/`{"vec":"u32"}`/`{"option":"pubkey"}`
/// respectively (see `idl.zig`'s Phase D type-mapping tests for the same
/// shapes in isolation).
pub const program_idl: vexor.idl.Idl = .{
    .name = "memo",
    .version = "0.1.0",
    .address = "Memo111111111111111111111111111111111111111",
    .instructions = &.{
        .{
            .name = "post_memo",
            .discriminator = &.{@intFromEnum(Tag.post_memo)},
            .Args = PostMemoArgs,
            .Accounts = PostMemoAccounts,
        },
    },
    .accounts = &.{
        .{ .name = "MemoState", .Layout = MemoState, .discriminator = null },
    },
    .errors = Memo.program_errors,
};

pub const Memo = struct {
    pub const program_errors = &[_]vexor.errors.ErrorCode{
        .{ .code = 6000, .name = "MissingInstructionTag", .msg = "instruction data was empty" },
        .{ .code = 6001, .name = "BadInstructionTag", .msg = "unknown instruction discriminant" },
        .{ .code = 6002, .name = "MemoPdaMismatch", .msg = "memo is not the PDA for this authority" },
        .{ .code = 6003, .name = "MemoAccountTooSmall", .msg = "memo account data is undersized" },
    };

    pub fn process(ctx: *const vexor.Context) !void {
        if (ctx.data.len == 0) return error.MissingInstructionTag;
        const tag = vexor.borsh.deserialize(Tag, ctx.data[0..1]) catch return error.BadInstructionTag;
        const payload = ctx.data[1..];
        switch (tag) {
            .post_memo => try postMemo(ctx, payload),
        }
    }

    fn postMemo(ctx: *const vexor.Context, payload: []const u8) !void {
        const accts = try PostMemoAccounts.parse(ctx, .{});

        // The one call that decodes String + Vec<u8> + Vec<u32> + Option<pubkey>
        // together. Only `scores` (Vec<u32>, non-u8 element) touches the
        // allocator; `text`/`tags`/`referrer` are zero-copy borrows of `payload`.
        const args = try vexor.borsh.deserializeAlloc(PostMemoArgs, payload, vexor.sol.allocator.allocator);

        // Runtime substitution guard: memo must be the PDA ["memo", authority].
        _ = vexor.pda.deriveAndVerify(
            accts.memo.id(),
            .{ "memo", &accts.authority.id().bytes },
            program_id,
        ) catch return error.MemoPdaMismatch;

        var score_sum: u64 = 0;
        for (args.scores) |s| score_sum +%= s;

        var digest: [32]u8 = [_]u8{0} ** 32;
        const n = @min(args.text.bytes.len, digest.len);
        @memcpy(digest[0..n], args.text.bytes[0..n]);

        const data = accts.memo.data();
        if (data.len < vexor.borsh.sizeOf(MemoState)) return error.MemoAccountTooSmall;

        var state = try vexor.borsh.deserialize(MemoState, data);
        state.count +%= 1;
        state.last_text_len = @intCast(args.text.bytes.len);
        state.last_score_sum = score_sum;
        state.has_referrer = args.referrer != null;
        state.digest = digest;
        _ = try vexor.borsh.serialize(MemoState, state, data);

        vexor.fmt.logKv("memo.count", state.count);
    }
};

fn entrypointImpl(input: [*]u8) callconv(.c) u64 {
    return vexor.entrypoint.run(input, Memo);
}

comptime {
    // Export the sBPF `entrypoint` ONLY for the on-chain library build — see
    // the counter example for the full rationale (host IDL generation imports
    // this module as an executable, where the export is omitted).
    if (builtin.output_mode == .Lib) {
        @export(&entrypointImpl, .{ .name = "entrypoint" });
    }
}
