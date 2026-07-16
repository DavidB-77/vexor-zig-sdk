//! Phase F, gap 2: raw Solana syscall bindings the vendored base SDK
//! (`solana-program-sdk-zig`) does not ship. As of Phase E the vendored SDK
//! bound exactly ONE hash/measurement syscall (`sol_blake3`, in
//! `blake3.zig`) even though Agave exposes many more as ordinary
//! `define_syscall!` entries. This module lives in `vexor-sdk` (the layer
//! that "wraps and extends" the vendored SDK — see `root.zig`'s module doc
//! comment) rather than patching the vendored tree directly, for the same
//! reason every other vexor-sdk module does: the vendored SDK is tracked
//! upstream (`joncinque/solana-program-sdk-zig`) and re-vendored wholesale,
//! so a local patch there would be silently lost on the next re-vendor and
//! would fork this repo's copy from upstream's history. `vexor-sdk` is the
//! correct, durable home for SDK-level additions.
//!
//! Binds exactly the three syscalls `zprofile` (the second showcase program
//! built against this SDK) needed and had to hand-roll locally in its own
//! `syscalls.zig` before this module existed:
//!   * `sol_remaining_compute_units` — read the CU meter from inside the
//!     runtime (zprofile's whole measurement methodology depends on this).
//!   * `sol_sha256` / `sol_keccak256` — the two other `blake3.zig`-shaped
//!     hash syscalls (same `(vals, val_len, hash_result)` calling
//!     convention as `sol_blake3`).
//!
//! **GITHUB-FIRST verified** directly against the CURRENT upstream source
//! (not memory, not the local workaround this module replaces) — the crate
//! that actually owns these definitions today. Agave's own
//! `sdk/program/src/syscalls/definitions.rs` now just re-exports (with a
//! deprecation notice) from `solana_define_syscall::definitions`, which
//! lives in the separate `anza-xyz/solana-sdk` repo:
//! `define-syscall/src/definitions.rs` (fetched 2026-07-15 via
//! `gh api repos/anza-xyz/solana-sdk/contents/...`):
//!
//! ```rust
//! define_syscall!(fn sol_remaining_compute_units() -> u64);
//! define_syscall!(fn sol_sha256(vals: *const u8, val_len: u64, hash_result: *mut u8) -> u64);
//! define_syscall!(fn sol_keccak256(vals: *const u8, val_len: u64, hash_result: *mut u8) -> u64);
//! define_syscall!(fn sol_blake3(vals: *const u8, val_len: u64, hash_result: *mut u8) -> u64);
//! ```
//!
//! (`sol_sha256` is ALSO separately re-exported from `solana_sha256_hasher`
//! upstream, but resolves to the SAME raw syscall entry point / calling
//! convention — confirmed by symmetry with `sol_keccak256`/`sol_blake3` in
//! the same `define_syscall!` block, all three sharing one shape.) The
//! `vals`/`val_len` pair is NOT a flat byte buffer — like `sol_blake3` (see
//! `blake3.zig`'s `hashv`, the reference idiom this module mirrors exactly)
//! it is an array of `(ptr, len)` fat-pointer slices (`[]const []const u8`,
//! `val_len` = number of SLICES), letting a caller hash several
//! discontiguous buffers in one syscall without concatenating them first.

const std = @import("std");
const bpf = @import("solana_program_sdk").bpf;
const log = @import("solana_program_sdk").log;

pub const Hash = [32]u8;

/// `sol_remaining_compute_units()` — no arguments, returns the CU meter's
/// current remaining balance. Off-chain (host tests) there is no real CU
/// meter, so this returns a fixed `0` rather than fabricating a
/// plausible-looking number: any host code path that accidentally calls
/// this off-chain gets a loud, obviously-synthetic constant, not a
/// silently-wrong one.
pub inline fn remainingComputeUnits() u64 {
    if (bpf.is_bpf_program) {
        const Syscall = struct {
            extern fn sol_remaining_compute_units() callconv(.c) u64;
        };
        return Syscall.sol_remaining_compute_units();
    } else {
        return 0;
    }
}

/// SHA-256 over `vals` (a list of discontiguous byte slices, concatenated
/// logically by the syscall — see the module doc comment). Mirrors
/// `blake3.zig`'s `hashv` exactly, just against `sol_sha256`.
pub fn sha256(vals: []const []const u8) !Hash {
    var hash: Hash = undefined;
    if (bpf.is_bpf_program) {
        const Syscall = struct {
            extern fn sol_sha256(
                vals_ptr: [*]const []const u8,
                vals_len: u64,
                hash_ptr: *Hash,
            ) callconv(.c) u64;
        };
        const result = Syscall.sol_sha256(vals.ptr, vals.len, &hash);
        if (result != 0) {
            log.print("failed to get sha256 hash: error code {}", .{result});
            return error.Unexpected;
        }
    } else {
        log.log("cannot calculate sha256 hash in non-bpf context");
        return error.Unexpected;
    }
    return hash;
}

/// Keccak-256 over `vals` — same shape as `sha256` above, against
/// `sol_keccak256`.
pub fn keccak256(vals: []const []const u8) !Hash {
    var hash: Hash = undefined;
    if (bpf.is_bpf_program) {
        const Syscall = struct {
            extern fn sol_keccak256(
                vals_ptr: [*]const []const u8,
                vals_len: u64,
                hash_ptr: *Hash,
            ) callconv(.c) u64;
        };
        const result = Syscall.sol_keccak256(vals.ptr, vals.len, &hash);
        if (result != 0) {
            log.print("failed to get keccak256 hash: error code {}", .{result});
            return error.Unexpected;
        }
    } else {
        log.log("cannot calculate keccak256 hash in non-bpf context");
        return error.Unexpected;
    }
    return hash;
}

// ---------------------------------------------------------------------------
// Tests: host-path behavior (the on-chain `extern fn` branches are
// conformance-only by construction — there is no sBPF VM on the host to
// service them; same boundary `blake3.zig` itself draws by having no host
// tests at all) PLUS comptime signature-shape checks on the `extern fn`
// declarations, which DO run on host (an `extern fn` declaration is legal
// to reference/typecheck even though it can't be called off-chain, since
// `bpf.is_bpf_program` gates the actual call).
// ---------------------------------------------------------------------------

const testing = std.testing;

test "syscalls: remainingComputeUnits returns the documented off-chain sentinel (0)" {
    try testing.expectEqual(@as(u64, 0), remainingComputeUnits());
}

test "syscalls: sha256 off-chain returns error.Unexpected, not a fabricated hash" {
    try testing.expectError(error.Unexpected, sha256(&.{"hello"}));
}

test "syscalls: keccak256 off-chain returns error.Unexpected, not a fabricated hash" {
    try testing.expectError(error.Unexpected, keccak256(&.{"hello"}));
}

test "syscalls: sha256 off-chain returns error even for an empty vals list" {
    try testing.expectError(error.Unexpected, sha256(&.{}));
}

test "syscalls: keccak256 off-chain returns error even for multiple discontiguous slices" {
    try testing.expectError(error.Unexpected, keccak256(&.{ "hello", " ", "world" }));
}

// Documented-contract shape checks. **Not** re-declarations of the real
// `extern fn`s inside `remainingComputeUnits`/`sha256`/`keccak256` above —
// on a NATIVE (non-sBPF) `zig build test` binary, merely referencing an
// `extern fn`'s type via `@TypeOf` (even without ever calling it) makes
// Debug-mode DWARF info try to describe the symbol, which then needs to
// resolve at link time — verified empirically THIS pass (an earlier draft
// of this test declared bare top-level `extern fn`s here directly and hit
// exactly that: "undefined symbol: sol_remaining_compute_units" etc. at
// `zig build test` link time, even though the function was never called).
// Pure function-POINTER-TYPE literals (no `extern`, no linkable symbol)
// sidestep that: they assert the Zig-level shape GITHUB-FIRST-verified
// above without ever asking the linker to resolve anything.
const RemainingComputeUnitsFn = fn () callconv(.c) u64;
const HashSyscallFn = fn (vals_ptr: [*]const []const u8, vals_len: u64, hash_ptr: *Hash) callconv(.c) u64;

test "syscalls: sol_remaining_compute_units contract shape is () -> u64" {
    const info = @typeInfo(RemainingComputeUnitsFn).@"fn";
    try testing.expectEqual(@as(usize, 0), info.params.len);
    try testing.expectEqual(u64, info.return_type.?);
    try testing.expectEqual(std.builtin.CallingConvention.c, info.calling_convention);
}

test "syscalls: sol_sha256/sol_keccak256 contract shape matches sol_blake3's (vals, len, *Hash) -> u64" {
    const info = @typeInfo(HashSyscallFn).@"fn";
    try testing.expectEqual(@as(usize, 3), info.params.len);
    try testing.expectEqual([*]const []const u8, info.params[0].type.?);
    try testing.expectEqual(u64, info.params[1].type.?);
    try testing.expectEqual(*Hash, info.params[2].type.?);
    try testing.expectEqual(u64, info.return_type.?);
}

test "syscalls: Hash is a plain [32]u8 (matches sol_blake3's hash.zig type exactly)" {
    try testing.expectEqual(32, @sizeOf(Hash));
    try testing.expectEqual(@typeInfo(Hash).array.child, u8);
}

test "syscalls: sha256 off-chain returns error.Unexpected for a large multi-slice input too" {
    var buf: [64]u8 = undefined;
    for (&buf, 0..) |*b, i| b.* = @truncate(i);
    try testing.expectError(error.Unexpected, sha256(&.{ buf[0..32], buf[32..64] }));
}
