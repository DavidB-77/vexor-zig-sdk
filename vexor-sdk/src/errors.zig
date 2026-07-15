//! Solana-native error / return-code model (Phase C, MUST-FIX #4).
//!
//! Before this module the SDK returned a flat `1` from the entrypoint on any
//! error — which a client decodes as a bogus `ProgramError::Custom(1)`. The
//! actual native convention (verified against `solana-program-error` v3.0.1,
//! `src/lib.rs`) packs the u64 return code as:
//!
//!   * **builtin errors**  = `(code) << 32` (`to_builtin!`), e.g.
//!     `MISSING_REQUIRED_SIGNATURES = 8 << 32`;
//!   * **Custom(n), n != 0** = `n` in the LOW 32 bits;
//!   * **Custom(0)**        = `CUSTOM_ZERO = 1 << 32` (so it is distinguishable
//!     from success).
//!
//! Program-custom errors follow the Anchor convention of starting at **6000**
//! (`0x1770`); the framework ranges below 6000 are reserved. A program declares
//! its errors ONCE (`pub const program_errors` on the Program type, 6000-offset
//! codes); `entrypoint.run` maps thrown Zig errors to those codes by name, the
//! SDK's own constraint/parse errors map to the matching native builtins, and
//! the SAME list is referenced by the program's IDL manifest — one source of
//! truth for dispatch, wire, and IDL.

const std = @import("std");

/// One program-custom error: the `Custom(code)` a client sees, plus the name +
/// message published in the IDL `errors[]` array. Codes should start at
/// `CUSTOM_ERROR_OFFSET` (6000, Anchor convention).
pub const ErrorCode = struct {
    code: u32,
    name: []const u8,
    msg: []const u8 = "",
};

/// First code for program-custom errors (Anchor convention, `0x1770`).
pub const CUSTOM_ERROR_OFFSET: u32 = 6000;

fn toBuiltin(comptime n: u64) u64 {
    return n << 32;
}

// Native builtin ProgramError codes — the FULL list, verbatim from
// solana-program-error v3.0.1 (each is `n << 32` on the wire).
pub const CUSTOM_ZERO: u64 = toBuiltin(1);
pub const INVALID_ARGUMENT: u64 = toBuiltin(2);
pub const INVALID_INSTRUCTION_DATA: u64 = toBuiltin(3);
pub const INVALID_ACCOUNT_DATA: u64 = toBuiltin(4);
pub const ACCOUNT_DATA_TOO_SMALL: u64 = toBuiltin(5);
pub const INSUFFICIENT_FUNDS: u64 = toBuiltin(6);
pub const INCORRECT_PROGRAM_ID: u64 = toBuiltin(7);
pub const MISSING_REQUIRED_SIGNATURES: u64 = toBuiltin(8);
pub const ACCOUNT_ALREADY_INITIALIZED: u64 = toBuiltin(9);
pub const UNINITIALIZED_ACCOUNT: u64 = toBuiltin(10);
pub const NOT_ENOUGH_ACCOUNT_KEYS: u64 = toBuiltin(11);
pub const ACCOUNT_BORROW_FAILED: u64 = toBuiltin(12);
pub const MAX_SEED_LENGTH_EXCEEDED: u64 = toBuiltin(13);
pub const INVALID_SEEDS: u64 = toBuiltin(14);
pub const BORSH_IO_ERROR: u64 = toBuiltin(15);
pub const ACCOUNT_NOT_RENT_EXEMPT: u64 = toBuiltin(16);
pub const UNSUPPORTED_SYSVAR: u64 = toBuiltin(17);
pub const ILLEGAL_OWNER: u64 = toBuiltin(18);
pub const MAX_ACCOUNTS_DATA_ALLOCATIONS_EXCEEDED: u64 = toBuiltin(19);
pub const INVALID_ACCOUNT_DATA_REALLOC: u64 = toBuiltin(20);
pub const MAX_INSTRUCTION_TRACE_LENGTH_EXCEEDED: u64 = toBuiltin(21);
pub const BUILTIN_PROGRAMS_MUST_CONSUME_COMPUTE_UNITS: u64 = toBuiltin(22);
pub const INVALID_ACCOUNT_OWNER: u64 = toBuiltin(23);
pub const ARITHMETIC_OVERFLOW: u64 = toBuiltin(24);
pub const IMMUTABLE: u64 = toBuiltin(25);
pub const INCORRECT_AUTHORITY: u64 = toBuiltin(26);

/// Constraint-DSL violations (Phase E, item 1: `has_one`/`seeds`/`init`/
/// `close`/`realloc`/`zero`/`rent_exempt`/`constraint`). A separate reserved
/// band from `CUSTOM_ERROR_OFFSET` (6000+, program-declared errors), so the
/// two never collide.
///
/// **OPERATOR-DECISION (defaulted, reversible — see
/// SDK-PHASE-E-SPECS-2026-07-15.md §1.2):** Anchor's OWN constraint errors
/// are `Custom(2000..2040)` (`lang/error/src/lib.rs`). Two options were
/// considered: (A) mirror those exact numbers, or (B) a new Vexor-owned band
/// that can never collide with Anchor's OR a program's own `Custom(6000+)`
/// codes. Chose **B**: the IDL already publishes `{code,name,msg}` for every
/// error, so a client never needs to memorize a bare number, and mirroring
/// Anchor's numbers would be a compatibility bet on a convention (not a
/// protocol contract) that risks colliding in MEANING with codes this SDK
/// already treats differently (e.g. `InvalidAccountOwner` is our native
/// builtin `23<<32`, a different wire value than Anchor's `Custom(2004)` for
/// the same concept). Switch to mirroring Anchor's numbers only on explicit
/// instruction.
pub const CONSTRAINT_ERROR_OFFSET: u32 = 5000;

/// One `Custom(CONSTRAINT_ERROR_OFFSET + n)` constraint-DSL violation. Named
/// to match the Zig `error.*` name `accounts.zig`'s `Error` set throws, so
/// `toReturnCode`'s table below is a straight name->code lookup.
pub const ConstraintErrorKind = enum(u32) {
    has_one_mismatch = 5000,
    seeds_mismatch = 5001,
    account_not_zeroed = 5002,
    duplicate_zero_or_init = 5003,
    realloc_exceeds_limit = 5004,
    duplicate_realloc = 5005,
    space_mismatch = 5006,
    rent_not_exempt = 5007,
    raw_constraint_failed = 5008,
    close_target_is_self = 5009,
    missing_payer_or_system_program = 5010,
};

comptime {
    // The band and the enum's first/last discriminants must agree, or a
    // future edit to one without the other silently desyncs the doc comment
    // from the actual numbering.
    std.debug.assert(@intFromEnum(ConstraintErrorKind.has_one_mismatch) == CONSTRAINT_ERROR_OFFSET);
}

/// Encode a `Custom(code)` per the native convention: low 32 bits, with the
/// `Custom(0)` special case mapping to `CUSTOM_ZERO` (1 << 32).
pub fn customToReturnCode(code: u32) u64 {
    return if (code == 0) CUSTOM_ZERO else @as(u64, code);
}

/// Map a thrown Zig error to the sBPF u64 return code.
///
/// Resolution order:
///   1. the program's own declared errors (by `@errorName` match) → `Custom`
///      encoding (6000-offset codes recommended) — checked FIRST so a
///      program that declares its own error under a name that happens to
///      collide with an SDK name (e.g. its own `PdaMismatch`) still wins;
///   2. the constraint-DSL errors (Phase E item 1) → `Custom(5000+)`, the
///      reserved band `CONSTRAINT_ERROR_OFFSET` documents;
///   3. the SDK's other constraint/parse errors → the matching native
///      builtin (`(code) << 32`) so generic Solana tooling decodes them
///      without our IDL;
///   4. anything unmapped → `INVALID_ARGUMENT` (the error name is separately
///      logged by `entrypoint.run`, so the log still identifies it exactly).
pub fn toReturnCode(comptime custom_errors: []const ErrorCode, err: anyerror) u64 {
    inline for (custom_errors) |e| {
        if (std.mem.eql(u8, @errorName(err), e.name)) return customToReturnCode(e.code);
    }
    return switch (err) {
        // accounts.zig constraint violations → native builtins.
        error.MissingRequiredSignature => MISSING_REQUIRED_SIGNATURES,
        error.NotEnoughAccountKeys => NOT_ENOUGH_ACCOUNT_KEYS,
        error.InvalidAccountOwner => INVALID_ACCOUNT_OWNER,
        error.AccountNotWritable => IMMUTABLE, // "Account is immutable"
        error.AccountDiscriminatorMismatch => INVALID_ACCOUNT_DATA,
        error.InvalidAccountAddress => INVALID_ARGUMENT,
        error.InvalidAccountExecutableFlag => INVALID_ARGUMENT,
        // pda.zig runtime substitution guard.
        error.PdaMismatch => INVALID_SEEDS,
        // borsh.zig decode failures (instruction data / account layout).
        error.BorshTruncated, error.BorshBadEnumTag => BORSH_IO_ERROR,
        // accounts.zig constraint-DSL violations (Phase E item 1) →
        // Custom(5000+), the reserved CONSTRAINT_ERROR_OFFSET band (see its
        // doc comment for the OPERATOR-DECISION this numbering reflects).
        error.HasOneMismatch => customToReturnCode(@intFromEnum(ConstraintErrorKind.has_one_mismatch)),
        error.SeedsMismatch => customToReturnCode(@intFromEnum(ConstraintErrorKind.seeds_mismatch)),
        error.AccountNotZeroed => customToReturnCode(@intFromEnum(ConstraintErrorKind.account_not_zeroed)),
        error.DuplicateZeroOrInit => customToReturnCode(@intFromEnum(ConstraintErrorKind.duplicate_zero_or_init)),
        error.ReallocExceedsLimit => customToReturnCode(@intFromEnum(ConstraintErrorKind.realloc_exceeds_limit)),
        error.DuplicateRealloc => customToReturnCode(@intFromEnum(ConstraintErrorKind.duplicate_realloc)),
        error.SpaceMismatch => customToReturnCode(@intFromEnum(ConstraintErrorKind.space_mismatch)),
        error.RentNotExempt => customToReturnCode(@intFromEnum(ConstraintErrorKind.rent_not_exempt)),
        error.RawConstraintFailed => customToReturnCode(@intFromEnum(ConstraintErrorKind.raw_constraint_failed)),
        error.CloseTargetIsSelf => customToReturnCode(@intFromEnum(ConstraintErrorKind.close_target_is_self)),
        error.MissingPayerOrSystemProgram => customToReturnCode(@intFromEnum(ConstraintErrorKind.missing_payer_or_system_program)),
        else => INVALID_ARGUMENT,
    };
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test "errors: builtin codes are (n << 32), matching solana-program-error" {
    try testing.expectEqual(@as(u64, 1) << 32, CUSTOM_ZERO);
    try testing.expectEqual(@as(u64, 8) << 32, MISSING_REQUIRED_SIGNATURES);
    try testing.expectEqual(@as(u64, 11) << 32, NOT_ENOUGH_ACCOUNT_KEYS);
    try testing.expectEqual(@as(u64, 23) << 32, INVALID_ACCOUNT_OWNER);
    try testing.expectEqual(@as(u64, 26) << 32, INCORRECT_AUTHORITY);
}

test "errors: Custom(n != 0) is the low 32 bits; Custom(0) is 1 << 32" {
    try testing.expectEqual(@as(u64, 6000), customToReturnCode(6000));
    try testing.expectEqual(@as(u64, 1), customToReturnCode(1));
    try testing.expectEqual(CUSTOM_ZERO, customToReturnCode(0));
}

test "errors: declared program errors win and encode as Custom" {
    const my_errors = &[_]ErrorCode{
        .{ .code = 6000, .name = "VaultPdaMismatch", .msg = "" },
        .{ .code = 6001, .name = "VaultAccountTooSmall", .msg = "" },
    };
    try testing.expectEqual(@as(u64, 6000), toReturnCode(my_errors, error.VaultPdaMismatch));
    try testing.expectEqual(@as(u64, 6001), toReturnCode(my_errors, error.VaultAccountTooSmall));
}

test "errors: SDK constraint errors map to native builtins" {
    const none = &[_]ErrorCode{};
    try testing.expectEqual(MISSING_REQUIRED_SIGNATURES, toReturnCode(none, error.MissingRequiredSignature));
    try testing.expectEqual(NOT_ENOUGH_ACCOUNT_KEYS, toReturnCode(none, error.NotEnoughAccountKeys));
    try testing.expectEqual(INVALID_ACCOUNT_OWNER, toReturnCode(none, error.InvalidAccountOwner));
    try testing.expectEqual(IMMUTABLE, toReturnCode(none, error.AccountNotWritable));
    try testing.expectEqual(INVALID_ACCOUNT_DATA, toReturnCode(none, error.AccountDiscriminatorMismatch));
    try testing.expectEqual(INVALID_SEEDS, toReturnCode(none, error.PdaMismatch));
    try testing.expectEqual(BORSH_IO_ERROR, toReturnCode(none, error.BorshTruncated));
    try testing.expectEqual(BORSH_IO_ERROR, toReturnCode(none, error.BorshBadEnumTag));
}

test "errors: unmapped errors fall back to INVALID_ARGUMENT (never a bogus Custom)" {
    const none = &[_]ErrorCode{};
    const code = toReturnCode(none, error.SomethingUnexpected);
    try testing.expectEqual(INVALID_ARGUMENT, code);
    // Crucially: the low 32 bits are zero, so no client decodes this as Custom(n).
    try testing.expectEqual(@as(u32, 0), @as(u32, @truncate(code)));
}

test "errors: a program error shadowing an SDK name still uses the declared code" {
    // If a program declares an error with the same name as an SDK error, the
    // declared Custom code wins (declaration order = resolution order).
    const my_errors = &[_]ErrorCode{.{ .code = 6099, .name = "PdaMismatch" }};
    try testing.expectEqual(@as(u64, 6099), toReturnCode(my_errors, error.PdaMismatch));
}

test "errors: constraint-DSL errors (Phase E item 1) map to the 5000-band, not a native builtin" {
    const none = &[_]ErrorCode{};
    try testing.expectEqual(@as(u64, 5000), toReturnCode(none, error.HasOneMismatch));
    try testing.expectEqual(@as(u64, 5001), toReturnCode(none, error.SeedsMismatch));
    try testing.expectEqual(@as(u64, 5002), toReturnCode(none, error.AccountNotZeroed));
    try testing.expectEqual(@as(u64, 5003), toReturnCode(none, error.DuplicateZeroOrInit));
    try testing.expectEqual(@as(u64, 5004), toReturnCode(none, error.ReallocExceedsLimit));
    try testing.expectEqual(@as(u64, 5005), toReturnCode(none, error.DuplicateRealloc));
    try testing.expectEqual(@as(u64, 5006), toReturnCode(none, error.SpaceMismatch));
    try testing.expectEqual(@as(u64, 5007), toReturnCode(none, error.RentNotExempt));
    try testing.expectEqual(@as(u64, 5008), toReturnCode(none, error.RawConstraintFailed));
    try testing.expectEqual(@as(u64, 5009), toReturnCode(none, error.CloseTargetIsSelf));
    try testing.expectEqual(@as(u64, 5010), toReturnCode(none, error.MissingPayerOrSystemProgram));
}

test "errors: constraint-DSL band never collides with CUSTOM_ERROR_OFFSET (6000+)" {
    try testing.expect(CONSTRAINT_ERROR_OFFSET < CUSTOM_ERROR_OFFSET);
    try testing.expect(@intFromEnum(ConstraintErrorKind.missing_payer_or_system_program) < CUSTOM_ERROR_OFFSET);
}
