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

// Convenience re-exports of the most-used base types.
pub const PublicKey = sol.public_key.PublicKey;
pub const Account = sol.account.Account;
pub const Context = sol.context.Context;
pub const log = sol.log;

test {
    std.testing.refAllDecls(@This());
}
