//! Dual-oracle conformance hook.
//!
//! Runs the vexor-sdk `counter.so` through Vexor's own sBPF VM (`zbpf`, the
//! standalone extraction of the live validator's execution engine) and reports
//! the program's return code, captured logs, per-account mutations, and — the
//! headline — the EXACT compute-unit count the validator would charge for this
//! instruction. This is the "conformance against our own validator VM" story
//! made concrete: the same `.so` the SDK produced, executed by the same VM
//! that votes on Solana testnet.
//!
//! Version note: `zbpf` targets vanilla Zig 0.15.2 while the `solana-program-sdk-zig`
//! toolchain is the 0.16 fork, so the two are not co-compiled here. The counter
//! PDA and program-id byte constants below are derived offline with the SDK
//! (seeds `["counter", authority]`, program `Coun1er…`) — exactly what an
//! off-chain client would compute before sending the transaction — and pinned
//! as constants so this runner depends only on `zbpf`. If the SDK's PDA
//! derivation ever drifts, the program's own runtime PDA guard would reject the
//! account and this run would fail, catching the drift.

const std = @import("std");
const zbpf = @import("zbpf");

// `Coun1er1111111111111111111111111111111111111` (base58) as raw bytes.
const PROGRAM_ID = [_]u8{ 175, 116, 242, 142, 81, 228, 189, 19, 174, 98, 231, 227, 126, 16, 151, 250, 27, 10, 38, 149, 41, 234, 224, 126, 33, 75, 191, 224, 0, 0, 0, 0 };

// findProgramAddress(["counter", 0x11*32], PROGRAM_ID).address, bump 255.
// (HTWBG1zurxc4AFVyGA1LQeo8kWTNs6EGWBwNkTVkL3JG)
const COUNTER_PDA = [_]u8{ 244, 133, 21, 14, 230, 42, 223, 198, 200, 217, 209, 251, 210, 244, 110, 244, 198, 105, 211, 60, 227, 223, 18, 77, 78, 161, 86, 184, 107, 41, 85, 89 };

// The exact compute units zbpf charges for this increment — the checked-in
// anchor (stable at 1776 since Phase B, unchanged by the Phase-C return-code
// model). A CI gate fails the build if the SDK or VM ever drifts off it.
const EXPECTED_CU: u64 = 1776;

// Native builtin return code for MissingRequiredSignature: 8 << 32 (see
// vexor-sdk/src/errors.zig — the Phase-C return-code model, MUST-FIX #4).
const MISSING_REQUIRED_SIGNATURES: u64 = 8 << 32;

pub fn main() !void {
    const alloc = std.heap.page_allocator;

    const elf_bytes = try std.fs.cwd().readFileAlloc(alloc, "counter.so", 4 * 1024 * 1024);
    defer alloc.free(elf_bytes);

    const authority = [_]u8{0x11} ** 32;
    var counter_data = [_]u8{0} ** 8; // Borsh CounterState{ count: u64 } = 0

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
            .pubkey = COUNTER_PDA,
            .lamports = 1_000_000,
            .owner = PROGRAM_ID, // program-owned -> passes the comptime owner constraint
            .data = &counter_data,
            .is_writable = true,
            .is_signer = false,
        },
    };

    // increment(amount = 5): tag byte 0x00 ++ borsh u64(5) little-endian.
    const ix_data = [_]u8{ 0x00, 5, 0, 0, 0, 0, 0, 0, 0 };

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
    p("=== vexor-sdk counter.so through zbpf (Vexor VM) ===\n", .{});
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
        p("  mutated {x:0>2}.. new_state(LE) =", .{m.pubkey[0]});
        for (m.data[0..@min(8, m.data.len)]) |b| p(" {d}", .{b});
        p("\n", .{});
    }

    // Conformance assertions — a CI gate would fail the build on any drift.
    if (!result.success()) return error.ConformanceFailed;
    if (result.mutations.len == 0) return error.NoMutation;
    const new_count = std.mem.readInt(u64, result.mutations[0].data[0..8], .little);
    if (new_count != 5) return error.WrongCount;
    if (result.consumed_cu != EXPECTED_CU) {
        p("CU DRIFT: expected {d}, got {d}\n", .{ EXPECTED_CU, result.consumed_cu });
        return error.ComputeUnitDrift;
    }
    p("CONFORMANCE OK: counter 0 -> {d}, exact CU = {d}\n", .{ new_count, result.consumed_cu });

    // NEGATIVE PATH through the real VM: the same instruction with the
    // authority NOT signing must be rejected by the comptime schema, and the
    // program must return the NATIVE builtin code for MissingRequiredSignature
    // (8 << 32) — not the Phase-B flat 1 a client would mis-decode as
    // Custom(1). This proves the Phase-C return-code model end-to-end.
    var counter_data2 = [_]u8{0} ** 8;
    var accounts2 = accounts;
    accounts2[0].is_signer = false; // strip the signature
    accounts2[1].data = &counter_data2;
    var result2 = try zbpf.run(alloc, .{
        .program_id = PROGRAM_ID,
        .elf_bytes = elf_bytes,
        .ix_data = &ix_data,
        .accounts = &accounts2,
        .compute_budget = zbpf.DEFAULT_COMPUTE_BUDGET,
        .slot = 0,
    });
    defer result2.deinit();
    p("negative: unsigned authority -> return_code = {d}\n", .{result2.return_code});
    if (result2.success()) return error.NegativeCaseSucceeded;
    if (result2.return_code != MISSING_REQUIRED_SIGNATURES) {
        p("RETURN-CODE DRIFT: expected {d} (8<<32), got {d}\n", .{ MISSING_REQUIRED_SIGNATURES, result2.return_code });
        return error.ReturnCodeDrift;
    }
    p("CONFORMANCE OK: missing signer -> native builtin code 8<<32\n", .{});
}
