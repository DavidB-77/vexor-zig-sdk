//! Dual-oracle conformance hook for the `vault` example program.
//!
//! Same story as `run_counter.zig`: run the vexor-sdk `vault.so` through Vexor's
//! own sBPF VM (`zbpf`, the standalone extraction of the live validator's
//! execution engine) and assert the return code, the account mutation, and the
//! EXACT compute-unit count the validator would charge. Where `run_counter`
//! exercises signer + owner + PDA, `vault` additionally exercises the
//! `discriminator` account constraint (the 8-byte "VAULTV01" account-type tag)
//! on the deposit path — a DIFFERENT constraint set, so the two runners together
//! cover the whole comptime-safety surface against the real VM.
//!
//! Version note (identical to run_counter): `zbpf` targets vanilla Zig 0.15.2
//! while the `solana-program-sdk-zig` toolchain is the 0.16 fork, so the program
//! id and vault PDA are derived offline with the SDK (seeds `["vault", authority]`,
//! program `Vau1t…`) and pinned as constants. The SDK's own host tests
//! (`vexor-sdk/src/pda.zig` — "conformance vault-PDA fixture is reproducible")
//! prove these constants match the live derivation, so drift is caught there
//! rather than silently here.

const std = @import("std");
const zbpf = @import("zbpf");

// `Vau1t11111111111111111111111111111111111111` (base58) as raw bytes.
const PROGRAM_ID = [_]u8{ 7, 82, 151, 3, 223, 251, 44, 201, 115, 178, 11, 42, 240, 70, 254, 57, 65, 193, 205, 204, 185, 87, 138, 12, 250, 207, 220, 192, 0, 0, 0, 0 };

// findProgramAddress(["vault", 0x11*32], PROGRAM_ID).address, bump 255.
// (6wpZ5MCW9o15jR7BaEzKNPQRcazTQeH6wcv8mJ19VMA8)
const VAULT_PDA = [_]u8{ 88, 85, 145, 18, 139, 183, 197, 96, 183, 233, 12, 222, 112, 26, 25, 93, 130, 65, 35, 86, 193, 80, 153, 30, 41, 187, 163, 151, 229, 235, 59, 1 };

// The 8-byte account-type discriminator the vault program requires.
const VAULT_DISCRIMINATOR = "VAULTV01";

// The exact compute units zbpf charges for this deposit — the checked-in anchor.
// A CI gate fails the build if the SDK or VM ever drifts off this number.
// History: 1792 (Phase B) -> 1793 (Phase C return-code model, MUST-FIX #4: the
// entrypoint's error block grew, shifting branch layout so the happy path
// executes one extra jump; counter stayed at 1776). Semantics unchanged.
const EXPECTED_CU: u64 = 1793;

pub fn main() !void {
    const alloc = std.heap.page_allocator;

    const elf_bytes = try std.fs.cwd().readFileAlloc(alloc, "vault.so", 4 * 1024 * 1024);
    defer alloc.free(elf_bytes);

    const authority = [_]u8{0x11} ** 32;

    // Vault account layout: [8-byte "VAULTV01" discriminator][u64 balance LE] = 0.
    var vault_data = (VAULT_DISCRIMINATOR ++ [_]u8{0} ** 8).*;

    const accounts = [_]zbpf.AccountSnapshot{
        .{
            .pubkey = authority,
            .lamports = 10_000_000,
            .owner = [_]u8{0} ** 32,
            .data = &.{},
            .is_writable = true,
            .is_signer = true,
        },
        .{
            .pubkey = VAULT_PDA,
            .lamports = 1_000_000,
            .owner = PROGRAM_ID, // program-owned -> passes the comptime owner constraint
            .data = &vault_data, // starts with "VAULTV01" -> passes discriminator
            .is_writable = true,
            .is_signer = false,
        },
    };

    // deposit(amount = 7): tag byte 0x00 ++ borsh u64(7) little-endian.
    const ix_data = [_]u8{ 0x00, 7, 0, 0, 0, 0, 0, 0, 0 };

    var result = try zbpf.run(alloc, .{
        .program_id = PROGRAM_ID,
        .elf_bytes = elf_bytes,
        .ix_data = &ix_data,
        .accounts = &accounts,
        .compute_budget = zbpf.DEFAULT_COMPUTE_BUDGET,
        .slot = 0,
    });
    defer result.deinit();

    const p = std.debug.print;
    p("=== vexor-sdk vault.so through zbpf (Vexor VM) ===\n", .{});
    p("sbpf_version = {s}\n", .{result.sbpf_version});
    p("success      = {}\n", .{result.success()});
    p("return_code  = {d}\n", .{result.return_code});
    p("consumed_cu  = {d}{s}\n", .{
        result.consumed_cu,
        if (result.cu_is_full_budget) " (full-budget fallback)" else " (exact)",
    });
    if (result.dispatch_error) |e| p("dispatch_err = {s}\n", .{e});
    for (result.logs) |line| p("  log: {s}\n", .{line});
    for (result.mutations) |m| {
        p("  mutated {x:0>2}.. new_state =", .{m.pubkey[0]});
        for (m.data[0..@min(16, m.data.len)]) |b| p(" {d}", .{b});
        p("\n", .{});
    }

    // Conformance assertions — a CI gate would fail the build on any drift.
    if (!result.success()) return error.ConformanceFailed;
    if (result.mutations.len == 0) return error.NoMutation;
    const data = result.mutations[0].data;
    if (data.len < 16) return error.MutationTooShort;
    // The discriminator must be preserved verbatim ...
    if (!std.mem.eql(u8, data[0..8], VAULT_DISCRIMINATOR)) return error.DiscriminatorClobbered;
    // ... and the balance (bytes 8..16) must have advanced 0 -> 7.
    const balance = std.mem.readInt(u64, data[8..16], .little);
    if (balance != 7) return error.WrongBalance;
    if (result.consumed_cu != EXPECTED_CU) {
        p("CU DRIFT: expected {d}, got {d}\n", .{ EXPECTED_CU, result.consumed_cu });
        return error.ComputeUnitDrift;
    }
    p("CONFORMANCE OK: vault balance 0 -> {d}, exact CU = {d}\n", .{ balance, result.consumed_cu });
}
