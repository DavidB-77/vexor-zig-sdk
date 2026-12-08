//! Raw Solana syscall bindings, sBPF v0-v3 safe.
//!
//! Every binding is a constant function pointer produced by
//! `solana_program_sdk.syscall.bind`: under sBPF v3 (static syscalls, the only version
//! Solana testnet accepts for new programs) it is `@ptrFromInt(murmur3_32(name))`, which
//! the compiler lowers to `call <hash>`; under v0-v2 it is the classic `extern` symbol.
//! Call sites do not change:
//!
//!     const rc = vexor_sdk.sys.sol_secp256k1_recover(&hash, recid, &sig, &out);
//!
//! Signatures follow Agave v4.5.0-rc.1 `syscalls/src/lib.rs` and the Rust SDK's
//! `solana-define-syscall` definitions. Return values are what the syscall returns in `r0`:
//! mostly 0 = ok, but `sol_get_return_data`, `sol_get_epoch_stake` and `sol_get_stack_height`
//! return a length or a value, and the void syscalls return nothing.
//!
//! Feature gating. A syscall whose feature gate is not active on the target cluster is not in
//! that cluster's syscall registry, so a program that calls it cannot run there (whether the
//! failure comes at deploy or at the call depends on the runtime's `reject_unregistered_static_syscalls`
//! setting). Syscalls NOT active on Solana testnet (2026-12-07) are therefore behind build
//! options, off by default; referencing one without its option is a compile error:
//!
//!     -Denable-blake3  -Denable-big-mod-exp  -Denable-remaining-cu
//!
//! (`-Dall-syscalls` turns them all on, for a local validator.) The options belong to the
//! `vexor_sdk` package, so a program passes them as dependency arguments; see docs/SBPF-V3.md.
//! The default set was measured with `solana -u testnet feature status`, feature-account
//! lookups and test programs deployed on testnet. `sbpf-verify`
//! checks the same list at build time.

const std = @import("std");
const sol = @import("solana_program_sdk");
const cfg = @import("vexor_sdk_config");
const bind = sol.syscall.bind;

pub const murmur3_32 = sol.syscall.murmur3_32;

fn gated(comptime enabled: bool, comptime opt: []const u8, comptime name: [:0]const u8, comptime Fn: type) *align(1) const Fn {
    if (!enabled) @compileError("syscall `" ++ name ++ "` is not active on Solana testnet; a program that references it will not deploy there. " ++
        "Build with -D" ++ opt ++ "=true (or -Dall-syscalls) only for a cluster/local validator that has it.");
    return bind(name, Fn);
}

/// `[]const u8` as the runtime sees it (ptr, len) -- the slice list shape the hash/poseidon syscalls take.
pub const Bytes = []const u8;

// ---- logging / abort ----
pub const abort = bind("abort", fn () callconv(.c) noreturn);
pub const sol_panic_ = bind("sol_panic_", fn (file: [*]const u8, len: u64, line: u64, col: u64) callconv(.c) noreturn);
pub const sol_log_ = bind("sol_log_", fn (msg: [*]const u8, len: u64) callconv(.c) void);
pub const sol_log_64_ = bind("sol_log_64_", fn (a: u64, b: u64, c: u64, d: u64, e: u64) callconv(.c) void);
pub const sol_log_pubkey = bind("sol_log_pubkey", fn (key: *const [32]u8) callconv(.c) void);
pub const sol_log_compute_units_ = bind("sol_log_compute_units_", fn () callconv(.c) void);
pub const sol_log_data = bind("sol_log_data", fn (vals: [*]const Bytes, n: u64) callconv(.c) void);

// ---- memory ----
pub const sol_memcpy_ = bind("sol_memcpy_", fn (dst: [*]u8, src: [*]const u8, n: u64) callconv(.c) void);
pub const sol_memmove_ = bind("sol_memmove_", fn (dst: [*]u8, src: [*]const u8, n: u64) callconv(.c) void);
pub const sol_memset_ = bind("sol_memset_", fn (dst: [*]u8, c: u64, n: u64) callconv(.c) void);
/// `result` receives the memcmp ordering as an i32.
pub const sol_memcmp_ = bind("sol_memcmp_", fn (a: [*]const u8, b: [*]const u8, n: u64, result: *i32) callconv(.c) void);

// ---- return data ----
pub const sol_set_return_data = bind("sol_set_return_data", fn (data: [*]const u8, len: u64) callconv(.c) void);
/// Returns the full length of the stored return data (copies min(len, stored) bytes); writes the
/// setter program id to `program_id`.
pub const sol_get_return_data = bind("sol_get_return_data", fn (data: [*]u8, len: u64, program_id: *[32]u8) callconv(.c) u64);

// ---- hashing / signatures ----
pub const sol_sha256 = bind("sol_sha256", fn (vals: [*]const Bytes, n: u64, out: *[32]u8) callconv(.c) u64);
pub const sol_keccak256 = bind("sol_keccak256", fn (vals: [*]const Bytes, n: u64, out: *[32]u8) callconv(.c) u64);
pub const sol_sha512 = bind("sol_sha512", fn (vals: [*]const Bytes, n: u64, out: *[64]u8) callconv(.c) u64);
pub const sol_blake3 = gated(cfg.enable_blake3, "enable-blake3", "sol_blake3", fn (vals: [*]const Bytes, n: u64, out: *[32]u8) callconv(.c) u64);
pub const sol_secp256k1_recover = bind("sol_secp256k1_recover", fn (hash: *const [32]u8, recovery_id: u64, sig: *const [64]u8, result: *[64]u8) callconv(.c) u64);
/// `parameters` 0 = Bn254X5. `endianness` 0 = big, 1 = little.
pub const sol_poseidon = bind("sol_poseidon", fn (parameters: u64, endianness: u64, vals: [*]const Bytes, n: u64, out: *[32]u8) callconv(.c) u64);

// ---- curve25519 (curve_id 0 = edwards, 1 = ristretto; group_op 0 add, 1 sub, 2 mul) ----
pub const sol_curve_validate_point = bind("sol_curve_validate_point", fn (curve_id: u64, point: [*]const u8, result: ?[*]u8) callconv(.c) u64);
pub const sol_curve_group_op = bind("sol_curve_group_op", fn (curve_id: u64, op: u64, left: [*]const u8, right: [*]const u8, result: [*]u8) callconv(.c) u64);
pub const sol_curve_multiscalar_mul = bind("sol_curve_multiscalar_mul", fn (curve_id: u64, scalars: [*]const u8, points: [*]const u8, n: u64, result: [*]u8) callconv(.c) u64);

// ---- alt_bn128 ----
pub const sol_alt_bn128_group_op = bind("sol_alt_bn128_group_op", fn (op: u64, input: [*]const u8, len: u64, result: [*]u8) callconv(.c) u64);
pub const sol_alt_bn128_compression = bind("sol_alt_bn128_compression", fn (op: u64, input: [*]const u8, len: u64, result: [*]u8) callconv(.c) u64);

pub const BigModExpParams = extern struct {
    base: [*]const u8,
    base_len: u64,
    exponent: [*]const u8,
    exponent_len: u64,
    modulus: [*]const u8,
    modulus_len: u64,
};
pub const sol_big_mod_exp = gated(cfg.enable_big_mod_exp, "enable-big-mod-exp", "sol_big_mod_exp", fn (params: *const BigModExpParams, result: [*]u8) callconv(.c) u64);

// ---- runtime state ----
pub const sol_remaining_compute_units = gated(cfg.enable_remaining_cu, "enable-remaining-cu", "sol_remaining_compute_units", fn () callconv(.c) u64);
/// `var_addr` null => total cluster stake of the current epoch; a vote account address => its stake.
pub const sol_get_epoch_stake = bind("sol_get_epoch_stake", fn (var_addr: ?*const [32]u8) callconv(.c) u64);
pub const sol_get_stack_height = bind("sol_get_stack_height", fn () callconv(.c) u64);
pub const sol_get_sysvar = bind("sol_get_sysvar", fn (sysvar_id: *const [32]u8, out: [*]u8, offset: u64, len: u64) callconv(.c) u64);
pub const sol_get_clock_sysvar = bind("sol_get_clock_sysvar", fn (out: [*]u8) callconv(.c) u64);
pub const sol_get_rent_sysvar = bind("sol_get_rent_sysvar", fn (out: [*]u8) callconv(.c) u64);
pub const sol_get_epoch_schedule_sysvar = bind("sol_get_epoch_schedule_sysvar", fn (out: [*]u8) callconv(.c) u64);
pub const sol_get_epoch_rewards_sysvar = bind("sol_get_epoch_rewards_sysvar", fn (out: [*]u8) callconv(.c) u64);
pub const sol_get_last_restart_slot = bind("sol_get_last_restart_slot", fn (out: *u64) callconv(.c) u64);

// ---- program addresses ----
pub const sol_create_program_address = bind("sol_create_program_address", fn (seeds: [*]const Bytes, n: u64, program_id: *const [32]u8, out: *[32]u8) callconv(.c) u64);
pub const sol_try_find_program_address = bind("sol_try_find_program_address", fn (seeds: [*]const Bytes, n: u64, program_id: *const [32]u8, out: *[32]u8, bump: *u8) callconv(.c) u64);

/// Every syscall name this module binds, derived from the declarations themselves (a binding is a
/// decl named `abort` or `sol_*`), so a new binding cannot skip the hash cross-check below.
pub const names = blk: {
    const decls = @typeInfo(@This()).@"struct".decls;
    var out: [decls.len][:0]const u8 = undefined;
    var n = 0;
    for (decls) |d| {
        if (std.mem.eql(u8, d.name, "abort") or std.mem.startsWith(u8, d.name, "sol_")) {
            out[n] = d.name;
            n += 1;
        }
    }
    const final: [n][:0]const u8 = out[0..n].*;
    break :blk final;
};

/// Subset of `names` that is NOT registered on Solana testnet as of 2026-12-07.
pub const testnet_inactive = [_][:0]const u8{ "sol_blake3", "sol_big_mod_exp", "sol_remaining_compute_units" };

const table = @import("syscall_table.zig").table;

test "every syscall name this SDK binds hashes to the value in Anza's solana-sbpf registry" {
    @setEvalBranchQuota(100_000);
    inline for (names) |n| {
        var found = false;
        for (table) |e| {
            if (std.mem.eql(u8, e.name, n)) {
                found = true;
                try std.testing.expectEqual(e.hash, comptime murmur3_32(n));
            }
        }
        try std.testing.expect(found);
    }
}

test "the whole generated registry table is reproduced by the comptime murmur3" {
    @setEvalBranchQuota(100_000);
    inline for (table) |e| try std.testing.expectEqual(e.hash, comptime murmur3_32(e.name));
}

test "names is derived from the declarations and covers every binding" {
    // 36 bindings today; the count moves only when a binding is added or removed on purpose.
    try std.testing.expectEqual(@as(usize, 36), names.len);
    try std.testing.expect(has("abort") and has("sol_log_") and has("sol_try_find_program_address"));
    // Non-binding decls must not leak in.
    try std.testing.expect(!has("murmur3_32") and !has("Bytes") and !has("names") and !has("table"));
}

test "testnet_inactive lists only bound names" {
    // The gated decls must not be analysed here (they @compileError when the option is off), so
    // this checks names, not the declarations.
    inline for (testnet_inactive) |n| try std.testing.expect(has(n));
}

test "no two bound syscalls share a murmur3 hash" {
    @setEvalBranchQuota(100_000);
    inline for (names, 0..) |a, i| {
        inline for (names[i + 1 ..]) |b| {
            try std.testing.expect(comptime murmur3_32(a) != murmur3_32(b));
        }
    }
}

test "every testnet_inactive name is in the generated registry table" {
    inline for (testnet_inactive) |n| {
        var found = false;
        for (table) |e| {
            if (std.mem.eql(u8, e.name, n)) found = true;
        }
        try std.testing.expect(found);
    }
}

fn has(comptime n: []const u8) bool {
    inline for (names) |m| {
        if (comptime std.mem.eql(u8, m, n)) return true;
    }
    return false;
}
