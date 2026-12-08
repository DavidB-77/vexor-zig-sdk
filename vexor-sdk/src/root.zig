//! vexor-sdk — the ergonomic + comptime-safety layer on top of the community
//! `solana-program-sdk-zig` toolchain (Phase B of the Zig Solana SDK).
//!
//! This module re-exports the vendored base SDK unchanged (`sol`) and adds the
//! developer-facing layer that makes writing a safe Solana program in Zig a
//! matter of declaring intent rather than hand-plumbing the runtime contract:
//!
//!   * `accounts` — comptime `Accounts(schema)` validation (the Anchor-parity
//!     moat: signer/owner/address/discriminator checks generated at compile
//!     time, zero runtime overhead beyond the essential branches).
//!   * `idl` — comptime Anchor-0.30 IDL emission from the program's own
//!     manifest (Phase C; single source of truth — the program IS the IDL).
//!   * `entrypoint` — `run(input, Program)` wrapper hiding input-region parse,
//!     typed dispatch, and error->status-code mapping.
//!   * `errors` — the Solana-native return-code model (builtin `code << 32`,
//!     6000-offset `Custom` program errors; replaces the Phase-B flat `1`).
//!   * `borsh` — comptime-derived Borsh (de)serialization for instruction data
//!     and simple account layouts, without the `std.fmt` bigint stack trap.
//!   * `pda` — ergonomic PDA find/create + `deriveAndVerify` runtime guard.
//!   * `cpi` — typed `invoke` / `invokeSigned` + `systemTransfer` convenience.
//!   * `fmt` — stack-bounded integer formatting/logging (sBPF-safe; works
//!     around the Phase-A `std.fmt` -> `__udivei4` 4 KB-stack overflow).
//!   * `zero_copy` — Phase E: typed, in-place `View(T, disc_len)` account
//!     accessors (no Borsh copy either direction; the Zig analog of Anchor's
//!     `#[account(zero_copy)]`).
//!   * `pod_layout` — Phase E: the shared fixed-size/POD type table
//!     `borsh.zig` and `zero_copy.zig` both build on, so the two can never
//!     silently diverge on what counts as "fixed-size."
//!   * `syscalls` — Phase F: `sol_remaining_compute_units`/`sol_sha256`/
//!     `sol_keccak256` bindings the vendored base SDK doesn't ship.

const std = @import("std");

/// The vendored community base SDK (entrypoint/account/CPI/PDA/log/sysvars),
/// re-exported so a program needs a single `@import("vexor_sdk")`.
pub const sol = @import("solana_program_sdk");

pub const accounts = @import("accounts.zig");
pub const idl = @import("idl.zig");
pub const errors = @import("errors.zig");
pub const entrypoint = @import("entrypoint.zig");
pub const borsh = @import("borsh.zig");
pub const pda = @import("pda.zig");
pub const cpi = @import("cpi.zig");
pub const fmt = @import("fmt.zig");
pub const zero_copy = @import("zero_copy.zig");
pub const pod_layout = @import("pod_layout.zig");
pub const token = @import("token.zig");
/// Phase F, gap 2: `sol_remaining_compute_units`/`sol_sha256`/
/// `sol_keccak256` bindings the vendored base SDK doesn't ship (it has only
/// `sol_blake3`, re-exported above via `sol.blake3`). See `syscalls.zig`'s
/// module doc comment for the GITHUB-FIRST-verified signatures and why this
/// lives here rather than patching the vendored tree.
pub const syscalls = @import("syscalls.zig");
/// Raw syscall bindings, sBPF v0-v3 safe (v3 = murmur3-hash static syscalls), with testnet
/// feature gating. See `sys.zig`.
pub const sys = @import("sys.zig");

// Convenience re-exports of the most-used base types.
pub const PublicKey = sol.public_key.PublicKey;
pub const Account = sol.account.Account;
/// The default 64-account context — every existing vexor-sdk program uses
/// this bare name unchanged.
pub const Context = sol.context.Context;
/// Phase E (item 4): the comptime-parameterized context for a program that
/// needs more than 64 accounts in one instruction, e.g.
/// `const Ctx = vexor.ContextN(255);`. `max_accounts` is comptime, so a
/// program that sticks with `Context` (64) pays nothing extra.
pub const ContextN = sol.context.ContextN;
pub const log = sol.log;

test {
    std.testing.refAllDecls(@This());
}
