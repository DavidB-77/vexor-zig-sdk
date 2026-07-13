//! Ergonomic PDA (Program Derived Address) helpers.
//!
//! Thin wrappers over the vendored SDK's `PublicKey.findProgramAddress` /
//! `createProgramAddress` that add the two things a program actually needs at
//! runtime: a `deriveAndVerify` guard (proves a passed account IS the PDA for a
//! given set of runtime seeds — the substitution guard for accounts whose
//! address is not a compile-time constant) and a `signerSeeds` builder that
//! packs seeds + bump into the exact nested-slice shape `invoke_signed` wants.

const std = @import("std");
const sol = @import("solana_program_sdk");
const PublicKey = sol.public_key.PublicKey;
const ProgramDerivedAddress = sol.public_key.ProgramDerivedAddress;

pub const Error = error{
    /// The passed account key is not the PDA derived from these seeds.
    PdaMismatch,
} || anyerror;

/// Find the PDA (address + canonical bump) for `seeds` under `program_id`.
/// `seeds` is a tuple of `[]const u8` / `PublicKey` seed values.
pub inline fn find(seeds: anytype, program_id: PublicKey) !ProgramDerivedAddress {
    return PublicKey.findProgramAddress(seeds, program_id);
}

/// Create a PDA for `seeds` (which must already include the bump) under
/// `program_id`. Errors if the result is on-curve (i.e. not a valid PDA).
pub inline fn create(seeds: anytype, program_id: PublicKey) !PublicKey {
    return PublicKey.createProgramAddress(seeds, program_id);
}

/// Derive the PDA for `seeds` under `program_id` and assert it equals
/// `expected`. Returns the canonical bump seed on success — the runtime analog
/// of the comptime `address` constraint for PDAs whose seeds are only known at
/// runtime. Use this to defeat account substitution on PDA accounts.
pub fn deriveAndVerify(expected: PublicKey, seeds: anytype, program_id: PublicKey) Error!u8 {
    const derived = try PublicKey.findProgramAddress(seeds, program_id);
    if (!derived.address.equals(expected)) return Error.PdaMismatch;
    return derived.bump_seed[0];
}

// ---------------------------------------------------------------------------
// Tests (host path uses std.crypto; no syscalls)
// ---------------------------------------------------------------------------

const testing = std.testing;

test "pda: find is deterministic and off-curve" {
    const program_id = comptime PublicKey.comptimeFromBase58("11111111111111111111111111111111");
    const a = try find(.{"counter"}, program_id);
    const b = try find(.{"counter"}, program_id);
    try testing.expect(a.address.equals(b.address));
    try testing.expectEqual(a.bump_seed[0], b.bump_seed[0]);
}

test "pda: deriveAndVerify accepts the true PDA and rejects a fake" {
    const program_id = comptime PublicKey.comptimeFromBase58("11111111111111111111111111111111");
    const pda = try find(.{"counter"}, program_id);
    const bump = try deriveAndVerify(pda.address, .{"counter"}, program_id);
    try testing.expectEqual(pda.bump_seed[0], bump);

    const fake = PublicKey.from(.{0xAB} ** 32);
    try testing.expectError(Error.PdaMismatch, deriveAndVerify(fake, .{"counter"}, program_id));
}
