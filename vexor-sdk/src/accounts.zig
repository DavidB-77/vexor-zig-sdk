//! Comptime account validation — the SDK's headline feature.
//!
//! This is the Zig analog of Anchor's `#[derive(Accounts)]` / `#[account(...)]`
//! constraints, implemented with `comptime` instead of proc-macros. You declare
//! a schema — an ordered list of named accounts, each carrying a `Constraint` —
//! and `Accounts(schema)` generates a struct type with one typed `Account` field
//! per entry plus a `parse(ctx)` method whose validation body is specialized at
//! COMPILE time from the schema.
//!
//! Why this prevents the classic Solana exploits:
//!   * missing signer check   -> `is_signer` constraint  -> MissingRequiredSignature
//!   * owner confusion        -> `owner` constraint       -> InvalidAccountOwner
//!   * account substitution   -> `address` constraint     -> InvalidAccountAddress
//!   * uninitialized/wrong-type reads -> `discriminator`  -> AccountDiscriminatorMismatch
//!
//! Zero runtime overhead beyond the essential checks: because the schema is
//! comptime, an account with no constraints generates NO branches, and a signer
//! account generates exactly one branch. There is no reflection, no allocation,
//! and no dynamic dispatch at runtime — the same "cost model" as Anchor's
//! generated code, but the generation is plain Zig `inline for`, inspectable and
//! debuggable, not macro-expanded.

const std = @import("std");
const sol = @import("solana_program_sdk");
const Account = sol.account.Account;
const PublicKey = sol.public_key.PublicKey;
const Context = sol.context.Context;
const pda = @import("pda.zig");
const cpi = @import("cpi.zig");
const borsh = @import("borsh.zig");

/// Compiler-version-selected struct reification (0.15.2 `@Type` vs 0.16
/// `@Struct`). `vexor-sdk/build.zig` wires the correct file to this name.
const reify = @import("account_reify");

/// Errors surfaced by generated validators. Each maps to a distinct exploit
/// class so a failing program logs precisely which invariant was violated.
/// Unioned with `anyerror` (matching `pda.zig`'s own `Error` set) because
/// `seeds`/`init`/`realloc` validation can also surface `pda.zig`'s PDA
/// derivation errors or a base-SDK CPI/Rent-sysvar error — those propagate
/// with their own names rather than being force-mapped onto one of these.
pub const Error = error{
    /// Fewer accounts were passed than the schema requires.
    NotEnoughAccountKeys,
    /// A required-signer account was not signed.
    MissingRequiredSignature,
    /// A required-writable account was passed read-only.
    AccountNotWritable,
    /// Account owner did not match the required program id (owner confusion).
    InvalidAccountOwner,
    /// Account key did not match a required fixed address (substitution).
    InvalidAccountAddress,
    /// Account executable flag did not match the required value.
    InvalidAccountExecutableFlag,
    /// The account's leading discriminator bytes did not match.
    AccountDiscriminatorMismatch,

    // --- Phase E, item 1: constraint DSL additions ---

    /// `has_one`: the target account's key did not match the pubkey stored
    /// at `data_offset` in this account's data.
    HasOneMismatch,
    /// `seeds` (+ optional `bump`): the account's key did not match the
    /// derived PDA for the given seeds (wrong account, wrong seeds, or a
    /// non-canonical bump).
    SeedsMismatch,
    /// `zero`: the account's leading `discriminator_len` bytes were not
    /// all-zero (not a fresh/never-written account).
    AccountNotZeroed,
    /// `zero`/`init`: the SAME underlying account was passed for two
    /// different `zero`- or `init`-marked schema fields (self-CPI
    /// double-counting guard).
    DuplicateZeroOrInit,
    /// `realloc`: the requested growth exceeds the per-instruction
    /// `ACCOUNT_DATA_PADDING` budget.
    ReallocExceedsLimit,
    /// `realloc`: the SAME underlying account was passed for two different
    /// `realloc`-marked schema fields.
    DuplicateRealloc,
    /// `init` with `if_needed`: the account already exists but its data
    /// length does not match the requested space.
    SpaceMismatch,
    /// `init` (idempotent re-validate) or `rent_exempt`: the account's
    /// balance is below the rent-exempt minimum for its data length.
    RentNotExempt,
    /// `constraint = <fn>`: the caller-supplied predicate returned `false`.
    RawConstraintFailed,
    /// `close`: the destination account is the SAME account being closed.
    CloseTargetIsSelf,
    /// `init`/`realloc`: the named payer or system_program schema field
    /// could not be resolved (reserved — today this is a comptime error via
    /// `@field`, not a runtime one; kept for API stability / future use).
    MissingPayerOrSystemProgram,
} || anyerror;

/// One PDA seed element, for declaring how an account's address is derived.
/// Mirrors the Anchor-0.30 IDL `pda.seeds` node kinds (`const` / `account`).
/// Reused by BOTH the metadata-only `pda_seeds` (below) and the enforced
/// `seeds` constraint (Phase E, item 1) — a `.account` seed resolves against
/// a SIBLING schema field already bound EARLIER in the schema (comptime-
/// enforced by `Accounts(schema)`, see `validateOrdering`).
pub const Seed = union(enum) {
    /// A constant byte string (e.g. the literal `"counter"`).
    literal: []const u8,
    /// The 32-byte key of another account in the SAME schema, referenced by
    /// its schema field name (e.g. `"authority"`).
    account: []const u8,
    /// Phase F, gap 1: a RUNTIME instruction-arg value, referenced by its
    /// field name in the SAME `Args` struct `parse`/`applyInit` are called
    /// with (e.g. `"epoch"` for `Args{ epoch: u64, ... }`). Mirrors Anchor's
    /// IDL `seeds = [..., arg.epoch.key().as_ref()]` / `IdlSeed::Arg{ path }`
    /// (verified against `coral-xyz/anchor` `idl/spec/src/lib.rs`,
    /// `{"kind":"arg","path":"<name>"}`). Resolved at `parse`/`applyInit`
    /// call time via `@field(args, name)` — see `encodeArgSeed` for the
    /// supported field types and their wire encoding. Unlike `.account`,
    /// `.arg` seeds are NOT subject to `validateOrdering`'s "must be an
    /// earlier-declared field" rule (an instruction arg has no schema
    /// position); an unresolvable name is a comptime error at the `parse`
    /// call site (via `@field`), not caught earlier — the same deferred-
    /// resolution precedent `BumpSource.arg` already established.
    arg: []const u8,
};

/// Max bytes `encodeArgSeed` will write into a caller-provided seed-arg
/// scratch slot. Generous enough for the common cases (any integer up to
/// u256, or a raw 32-byte array/pubkey) without making every `parse`/
/// `applyInit` stack frame pay for an unbounded seed.
const MAX_ARG_SEED_LEN = 32;

/// Encode one `Seed.arg` value's raw seed bytes into `storage` (comptime-
/// dispatched on `T`, the Zig type of the `Args` field named by the seed):
///   * any integer type -> its little-endian bytes (Anchor/Solana convention
///     for a scalar seed, e.g. `epoch.to_le_bytes()`), width = `@sizeOf(T)`.
///   * `[]const u8` / `[]u8` -> used directly, no copy (the slice must
///     outlive the seed's use, same requirement `.literal` already has).
///   * `[N]u8` -> copied into `storage` (a fixed array is a value, not a
///     slice; its backing may not outlive the caller's stack frame otherwise).
/// Any other type is a `@compileError` naming the offending type and field —
/// loud, never a silent wrong-byte encode.
fn encodeArgSeed(comptime T: type, val: T, storage: *[MAX_ARG_SEED_LEN]u8) []const u8 {
    switch (@typeInfo(T)) {
        .int => {
            const n = @sizeOf(T);
            if (n > MAX_ARG_SEED_LEN) @compileError(
                "accounts: seed .arg integer type too wide (max " ++
                    std.fmt.comptimePrint("{d}", .{MAX_ARG_SEED_LEN}) ++ " bytes): " ++ @typeName(T),
            );
            std.mem.writeInt(T, storage[0..n], val, .little);
            return storage[0..n];
        },
        .pointer => |info| {
            if (info.size == .slice and info.child == u8) return val;
            @compileError("accounts: seed .arg type not supported (expected an integer, []const u8, or [N]u8): " ++ @typeName(T));
        },
        .array => |info| {
            if (info.child != u8) @compileError("accounts: seed .arg array type not supported (expected [N]u8): " ++ @typeName(T));
            if (info.len > MAX_ARG_SEED_LEN) @compileError(
                "accounts: seed .arg array too large (max " ++
                    std.fmt.comptimePrint("{d}", .{MAX_ARG_SEED_LEN}) ++ " bytes): " ++ @typeName(T),
            );
            @memcpy(storage[0..info.len], &val);
            return storage[0..info.len];
        },
        else => @compileError("accounts: seed .arg type not supported (expected an integer, []const u8, or [N]u8): " ++ @typeName(T)),
    }
}

/// Materialize a `seeds` list to raw byte slices at runtime, resolving
/// `.account` against `bound_ptr` (a sibling account bound EARLIER in the
/// schema — see `validateOrdering`) and `.arg` against `args` (the SAME
/// `Args` value the caller passed to `parse`/threaded through `applyInit`).
/// Shared by BOTH `computeSeedBump` (the enforced `seeds` check) and
/// `applyInit`'s CPI signer-seeds assembly, so the two can never resolve a
/// seed differently. `key_storage`/`arg_storage` are caller-owned backing
/// arrays (one slot per seed) whose lifetime must cover the returned array's
/// use — both call sites keep them as local `var`s in the same stack frame.
fn resolveSeedBytes(
    comptime sd: []const Seed,
    bound_ptr: anytype,
    args: anytype,
    key_storage: *[sd.len]PublicKey,
    arg_storage: *[sd.len][MAX_ARG_SEED_LEN]u8,
) [sd.len][]const u8 {
    var seed_bytes: [sd.len][]const u8 = undefined;
    inline for (sd, 0..) |seed, si| {
        switch (seed) {
            .literal => |lit| seed_bytes[si] = lit,
            .account => |name| {
                key_storage[si] = @field(bound_ptr.*, name).id();
                seed_bytes[si] = &key_storage[si].bytes;
            },
            .arg => |name| {
                const val = @field(args, name);
                seed_bytes[si] = encodeArgSeed(@TypeOf(val), val, &arg_storage[si]);
            },
        }
    }
    return seed_bytes;
}

/// Anchor `has_one`: the schema field name of the OTHER account whose key
/// must equal `data_ref_field` read out of THIS account's data.
pub const HasOne = struct {
    /// The schema field name of the account this account's data must
    /// reference. Must be declared EARLIER in the schema (comptime-checked).
    target: []const u8,
    /// Byte offset into `acc.data()` where the 32-byte pubkey to compare
    /// lives (the caller supplies this directly — the simplest form; see the
    /// Phase E spec for the deferred `hasOneField(Layout, "field")` helper
    /// that computes it via `@offsetOf`).
    data_offset: usize,
};

/// Bump source for the `seeds` constraint. `null` on `Constraint.bump` means
/// "find" (compute the canonical bump via a bump search, verify equality).
pub const BumpSource = union(enum) {
    /// A compile-time-known bump byte (e.g. one persisted from a prior
    /// `init`). Verified via `createProgramAddress` — no search.
    constant: u8,
    /// An instruction `Args` field name carrying a runtime-supplied bump
    /// (must be `u8`). Also verified via `createProgramAddress`.
    arg: []const u8,
};

/// `init`: create the account if absent, or (with `if_needed`) re-validate
/// an already-initialized one instead of erroring. See `accounts.zig`'s
/// `applyInit` for the full algorithm (Anchor-parity, minus the `exit()`-time
/// discriminator stamp — see the module doc comment's "no exit() hook" note).
pub const Init = struct {
    /// Bytes to allocate for the NEW account's data (excluding any
    /// `stamp_discriminator`, which is added on top automatically).
    space: union(enum) {
        /// A hand-computed size.
        exact: usize,
        /// `borsh.sizeOf(T)` — T must be a borsh.zig fixed-size type.
        borsh: type,
    },
    /// Schema field name of the funding (signer, writable) account.
    payer: []const u8,
    /// Schema field name of the System Program account. Defaults to a field
    /// literally named "system_program"; a schema that names it differently
    /// MUST override this (an unresolved name is a compile error via
    /// `@field`, not a runtime one).
    system_program: []const u8 = "system_program",
    /// Owner to assign the new account to. `null` = the executing program
    /// (`ctx.program_id`).
    owner: ?PublicKey = null,
    /// Idempotent mode: if the account is ALREADY owned by `owner` (or the
    /// executing program), skip creation and re-validate space/rent-exemption
    /// instead of erroring. `false` = always require a fresh account.
    if_needed: bool = false,
    /// Discriminator bytes to stamp into the account's leading bytes
    /// immediately after creation (this SDK has no `exit()` hook, so this
    /// happens eagerly — see the module doc comment). `null` = no stamp.
    stamp_discriminator: ?[]const u8 = null,
};

/// `realloc`: resize the account's data at parse time. Growth is capped by
/// the same `ACCOUNT_DATA_PADDING` (10240 bytes) budget the base SDK's own
/// `Account.realloc` enforces; shrink is always free (no CPI, no rent check).
pub const Realloc = struct {
    new_len: usize,
    /// Schema field name of the account funding a lamport top-up on growth.
    payer: []const u8,
    system_program: []const u8 = "system_program",
};

/// Declarative per-account constraints. All are optional; an unset field emits
/// no check. Constant-valued constraints (`address`, `owner`) are folded at
/// comptime.
pub const Constraint = struct {
    /// Require `account.isSigner()`.
    is_signer: bool = false,
    /// Require `account.isWritable()`.
    is_writable: bool = false,
    /// Require `account.isExecutable() == executable`.
    executable: ?bool = null,
    /// Require `account.ownerId() == owner` (owner-confusion guard).
    owner: ?PublicKey = null,
    /// Require `account.id() == address` (substitution guard).
    address: ?PublicKey = null,
    /// Require the account's data to start with exactly these bytes
    /// (Anchor-style 8-byte account discriminator, or any prefix tag).
    discriminator: ?[]const u8 = null,
    /// DECLARATIVE PDA derivation: the ordered seeds this account's address is
    /// derived from. Metadata only — `parse` does NOT enforce it (the runtime
    /// substitution guard remains the handler's `pda.deriveAndVerify` call,
    /// or the new enforced `seeds` constraint below). Retained (not merged
    /// into `seeds`) for schemas that want the IDL's `pda.seeds` hint WITHOUT
    /// paying for a comptime-generated bump slot; `idl.zig` prefers `seeds`
    /// when both are present. **Deprecated in favor of `seeds`** — new
    /// schemas should reach for `seeds`, which subsumes this.
    pda_seeds: ?[]const Seed = null,

    // --- Phase E, item 1: constraint DSL additions ---

    /// Anchor `has_one` — see `HasOne`.
    has_one: ?HasOne = null,
    /// PDA seeds this account's address MUST equal, ENFORCED at parse time
    /// (unlike `pda_seeds`, metadata-only above). A `.account` seed resolves
    /// against a sibling field declared EARLIER in the schema.
    seeds: ?[]const Seed = null,
    /// Bump source for `seeds`. `null` = find (compute canonical + verify).
    bump: ?BumpSource = null,
    /// Program id to derive `seeds` under. `null` = the currently-executing
    /// program (`ctx.program_id`).
    seeds_program: ?PublicKey = null,
    /// Create-or-reuse the account — see `Init`.
    init: ?Init = null,
    /// Drain lamports to `destination` (a schema field name) and hand the
    /// account back to the System Program. Unlike Anchor, this is NOT applied
    /// automatically during `parse` — the handler calls the generated type's
    /// `closeAccount(field_name, dest_name)` method explicitly (see the
    /// module doc comment's "no exit() hook" note). This field therefore only
    /// documents INTENT for the IDL/reader; enforcement is the explicit call.
    close: ?[]const u8 = null,
    /// Resize the account's data to `new_len` bytes at parse time — see
    /// `Realloc`.
    realloc: ?Realloc = null,
    /// Require the account's leading `discriminator_len` bytes to be
    /// all-zero (a not-yet-written account). Distinct from `discriminator`
    /// (which requires a MATCH); `zero` requires an ABSENCE.
    zero: ?struct { discriminator_len: usize } = null,
    /// Require `Rent.get().isExempt(lamports, data_len)`.
    rent_exempt: bool = false,
    /// An arbitrary comptime-known predicate `fn (bound: anytype) bool` —
    /// `bound` is the PARTIALLY-bound accounts struct (fields declared
    /// earlier in the schema are already populated).
    constraint_fn: ?*const fn (anytype) bool = null,
};

/// One named entry in an accounts schema.
pub const Field = struct {
    name: [:0]const u8,
    constraint: Constraint = .{},
};

/// Generate a typed, self-validating accounts struct from a comptime schema.
///
/// The returned type has:
///   * one `Account` field per schema entry (accessible by name), and
///   * `pub fn parse(ctx: *const Context) Error!Self` — positional bind +
///     comptime-specialized validation.
/// Comptime-collect the schema field names that declare an ENFORCED `seeds`
/// constraint (not the metadata-only `pda_seeds`) — these are the only ones
/// that get a slot in the generated `BumpMap`.
fn seedFieldNames(comptime schema: []const Field) []const [:0]const u8 {
    comptime {
        var names: [schema.len][:0]const u8 = undefined;
        var count: usize = 0;
        for (schema) |f| {
            if (f.constraint.seeds != null) {
                names[count] = f.name;
                count += 1;
            }
        }
        const frozen = names;
        return frozen[0..count];
    }
}

/// Comptime ordering rule (mirrors Anchor's requirement that a
/// `has_one`/`seeds`-referenced account be declared EARLIER in the struct):
/// `has_one.target`, a `seeds` `.account` seed, `init.payer`, and
/// `realloc.payer` must all name a field at an index STRICTLY LESS than the
/// current field's index. Runs once per `Accounts(schema)` instantiation, at
/// comptime — a violation is a compile error, never a runtime surprise.
fn validateOrdering(comptime schema: []const Field) void {
    comptime {
        for (schema, 0..) |f, i| {
            if (f.constraint.has_one) |ho| assertEarlier(schema, i, ho.target, "has_one");
            if (f.constraint.seeds) |sd| {
                for (sd) |seed| switch (seed) {
                    .literal => {},
                    .account => |name| assertEarlier(schema, i, name, "seeds"),
                    // `.arg` names an `Args` field, not a schema account — no
                    // schema-ordering relationship to check (its existence in
                    // the concrete `Args` type is checked at the `parse` call
                    // site via `@field`, same deferred-resolution precedent
                    // as `BumpSource.arg`).
                    .arg => {},
                };
            }
            if (f.constraint.init) |init_c| assertEarlier(schema, i, init_c.payer, "init.payer");
            if (f.constraint.realloc) |realloc_c| assertEarlier(schema, i, realloc_c.payer, "realloc.payer");
        }
    }
}

fn assertEarlier(comptime schema: []const Field, comptime i: usize, comptime name: []const u8, comptime what: []const u8) void {
    comptime {
        var found_idx: ?usize = null;
        for (schema, 0..) |g, j| {
            if (std.mem.eql(u8, g.name, name)) found_idx = j;
        }
        if (found_idx == null) @compileError(
            "accounts: '" ++ schema[i].name ++ "'.\'" ++ what ++ "' references unknown account '" ++ name ++ "'",
        );
        if (found_idx.? >= i) @compileError(std.fmt.comptimePrint(
            "accounts: '{s}'.'{s}' must reference an EARLIER-declared account (index < {d}), " ++
                "but '{s}' is declared at index {d}",
            .{ schema[i].name, what, i, name, found_idx.? },
        ));
    }
}

pub fn Accounts(comptime schema: []const Field) type {
    // Reify the bound struct at comptime: one `Account` field per schema entry.
    // The reification builtin differs between Zig 0.15.2 (`@Type`, host tests)
    // and the 0.16 solana-zig fork (`@Struct`, on-chain build); the version-
    // specific spelling lives behind the `account_reify` module.
    comptime var names: [schema.len][:0]const u8 = undefined;
    inline for (schema, 0..) |f, i| names[i] = f.name;
    const Self = reify.Reify(&names, Account);

    comptime validateOrdering(schema);

    // One `?u8` slot per `seeds`-bearing schema field (Phase E, item 1.3's
    // "bump storage" — the Zig analog of Anchor's generated `__bumps`
    // struct). Zero fields (a bare `Self`, not `struct{bound,bumps}`) when no
    // field declares `seeds` — see `ParseResult` below.
    const seed_names = seedFieldNames(schema);
    const BumpMap = reify.Reify(seed_names, ?u8);
    const has_seeds = seed_names.len > 0;

    return struct {
        pub const Bound = Self;

        /// The comptime schema this validator was generated from, retained so
        /// out-of-band tooling (notably `idl.zig`) can walk the exact account
        /// names + constraints the runtime enforces — making the generated
        /// validator the single source of truth for the emitted IDL. This is a
        /// comptime-only declaration: it is never referenced at runtime and is
        /// stripped from the on-chain object, so it adds zero CU.
        pub const account_schema = schema;

        /// `parse`'s return type: `Self` directly when NO schema field
        /// declares `seeds` (the common case, zero API churn from pre-Phase-E
        /// schemas beyond the new `args` parameter), or
        /// `struct{bound: Self, bumps: BumpMap}` when at least one does (the
        /// bump(s) the handler needs for a later `invokeSigned` call).
        pub const ParseResult = if (has_seeds) struct { bound: Self, bumps: BumpMap } else Self;

        /// Positionally bind `ctx.accounts[0..N]` to the schema fields and run
        /// every comptime-selected constraint, in declaration order. `args` is
        /// the SAME `Args` struct the handler will decode — pass `.{}` if no
        /// constraint in this schema references an instruction arg (comptime-
        /// dead-code-eliminated when unused, so this costs nothing for schemas
        /// that don't need it). Returns `ParseResult` on success, or the first
        /// `Error` encountered.
        pub fn parse(ctx: *const Context, args: anytype) Error!ParseResult {
            if (ctx.num_accounts < schema.len) return Error.NotEnoughAccountKeys;
            var bound: Self = undefined;
            var bumps: BumpMap = undefined;
            inline for (schema, 0..) |f, i| {
                const acc = ctx.accounts[i];

                // Self-CPI double-counting guards: a `zero`/`init`- or
                // `realloc`-marked field must not alias an EARLIER field
                // carrying the same marker (same underlying account passed
                // twice). Pure account-id comparisons, no CPI — comptime-
                // gated to zero cost when unused.
                if (comptime (f.constraint.zero != null or f.constraint.init != null)) {
                    inline for (schema[0..i]) |g| {
                        if (comptime (g.constraint.zero != null or g.constraint.init != null)) {
                            if (acc.id().equals(@field(bound, g.name).id())) return Error.DuplicateZeroOrInit;
                        }
                    }
                }
                if (comptime f.constraint.realloc != null) {
                    inline for (schema[0..i]) |g| {
                        if (comptime g.constraint.realloc != null) {
                            if (acc.id().equals(@field(bound, g.name).id())) return Error.DuplicateRealloc;
                        }
                    }
                }

                // `bound` passed by pointer to validate: fields 0..i-1 are
                // already bound (has_one/seeds'.account/constraint_fn read
                // them); field i itself and later are `undefined` — the
                // ordering rule above guarantees nothing here reads ahead.
                try validate(f.constraint, acc, &bound, ctx, args);

                if (comptime f.constraint.seeds) |sd| {
                    const bump = try computeSeedBump(sd, f.constraint, acc, &bound, ctx, args);
                    if (comptime has_seeds) @field(bumps, f.name) = bump;
                }

                @field(bound, f.name) = acc;

                // Lifecycle constraints run AFTER the field is bound (they
                // need `bound.<field>` for CPI account-meta construction) but
                // BEFORE the next field is validated (so a later field's
                // has_one can see a freshly-init'ed account's final state).
                // `close` is NOT applied here — see the module doc comment;
                // it is a method the handler calls explicitly.
                if (comptime f.constraint.init) |init_c| try applyInit(f.name, f.constraint, init_c, ctx, &bound, &bumps, args);
                if (comptime f.constraint.realloc) |realloc_c| try applyRealloc(f.name, realloc_c, &bound);
            }
            return if (comptime has_seeds) .{ .bound = bound, .bumps = bumps } else bound;
        }

        /// Drain lamports to `dest_name` and hand the `field_name` account
        /// back to the System Program (Anchor's `close`, applied explicitly —
        /// see the module doc comment's "no exit() hook" note). Host-testable
        /// (pure account-info manipulation, no CPI): `dest.lamports += src
        /// .lamports; src.lamports = 0; src.assign(System); src.resize(0)`.
        pub fn closeAccount(self: *const Self, comptime field_name: [:0]const u8, comptime dest_name: [:0]const u8) Error!void {
            const src = @field(self.*, field_name);
            const dest = @field(self.*, dest_name);
            // Anchor's ConstraintClose: the destination must not be the SAME
            // underlying account as the one being closed (a runtime pubkey
            // check — `field_name`/`dest_name` naming two DIFFERENT schema
            // slots doesn't prevent a caller from passing the same account
            // for both).
            if (src.id().equals(dest.id())) return Error.CloseTargetIsSelf;
            dest.lamports().* += src.lamports().*;
            src.lamports().* = 0;
            src.assign(cpi.system_program_id);
            src.reallocUnchecked(0);
        }

        /// Validate a single account against a constraint. All branches are
        /// `comptime`-gated on whether the constraint field is set, so unused
        /// checks compile to nothing. `bound` carries the fields bound BEFORE
        /// this one (for `has_one`/`constraint_fn`); `seeds`/`bump` are
        /// handled separately by `computeSeedBump` (needs to RETURN the
        /// derived bump, not just validate).
        fn validate(comptime c: Constraint, acc: Account, bound: *const Self, ctx: *const Context, args: anytype) Error!void {
            _ = ctx;
            if (comptime c.is_signer) {
                if (!acc.isSigner()) return Error.MissingRequiredSignature;
            }
            if (comptime c.is_writable) {
                if (!acc.isWritable()) return Error.AccountNotWritable;
            }
            if (comptime c.executable) |want| {
                if (acc.isExecutable() != want) return Error.InvalidAccountExecutableFlag;
            }
            if (comptime c.owner) |want| {
                if (!acc.ownerId().equals(want)) return Error.InvalidAccountOwner;
            }
            if (comptime c.address) |want| {
                if (!acc.id().equals(want)) return Error.InvalidAccountAddress;
            }
            if (comptime c.discriminator) |want| {
                const data = acc.data();
                if (data.len < want.len) return Error.AccountDiscriminatorMismatch;
                if (!std.mem.eql(u8, data[0..want.len], want)) return Error.AccountDiscriminatorMismatch;
            }
            if (comptime c.has_one) |ho| {
                const target_acc = @field(bound.*, ho.target);
                const data = acc.data();
                if (data.len < ho.data_offset + 32) return Error.HasOneMismatch;
                const stored = data[ho.data_offset..][0..32];
                if (!std.mem.eql(u8, stored, &target_acc.id().bytes)) return Error.HasOneMismatch;
            }
            if (comptime c.zero) |z| {
                const data = acc.data();
                if (data.len < z.discriminator_len) return Error.AccountNotZeroed;
                for (data[0..z.discriminator_len]) |b| {
                    if (b != 0) return Error.AccountNotZeroed;
                }
            }
            if (comptime c.rent_exempt) {
                const rent = try sol.rent.Rent.get();
                if (!rent.isExempt(acc.lamports().*, acc.dataLen())) return Error.RentNotExempt;
            }
            if (comptime c.constraint_fn) |f| {
                if (!f(bound.*)) return Error.RawConstraintFailed;
            }
            _ = args;
        }

        /// Derive + verify the PDA for an ENFORCED `seeds` constraint,
        /// returning the bump that made it match. Three shapes (mirroring
        /// Anchor's `seeds`/`bump` codegen):
        ///   * `c.bump == null`         -> `findProgramAddress` (bump search,
        ///     the found bump IS the canonical one by construction).
        ///   * `c.bump == .constant(b)` -> `createProgramAddress(seeds++[b])`
        ///     directly (cheaper, no search — the address check IS the bump
        ///     check: a wrong bump derives a non-matching address).
        ///   * `c.bump == .arg(name)`   -> same as `.constant`, but `b` is
        ///     read from the instruction `Args` at runtime.
        fn computeSeedBump(comptime sd: []const Seed, comptime c: Constraint, acc: Account, bound: *const Self, ctx: *const Context, args: anytype) Error!u8 {
            var seed_key_storage: [sd.len]PublicKey = undefined;
            var arg_storage: [sd.len][MAX_ARG_SEED_LEN]u8 = undefined;
            const seed_bytes = resolveSeedBytes(sd, bound, args, &seed_key_storage, &arg_storage);
            const program_id: PublicKey = if (comptime c.seeds_program) |p| p else ctx.program_id.*;

            if (comptime c.bump == null) {
                const derived = pda.find(seed_bytes, program_id) catch return Error.SeedsMismatch;
                if (!derived.address.equals(acc.id())) return Error.SeedsMismatch;
                return derived.bump_seed[0];
            }
            const bump: u8 = switch (comptime c.bump.?) {
                .constant => |b| b,
                .arg => |name| @field(args, name),
            };
            var bump_byte = [1]u8{bump};
            var full_seeds: [sd.len + 1][]const u8 = undefined;
            @memcpy(full_seeds[0..sd.len], &seed_bytes);
            full_seeds[sd.len] = &bump_byte;
            const derived = pda.create(full_seeds, program_id) catch return Error.SeedsMismatch;
            if (!derived.equals(acc.id())) return Error.SeedsMismatch;
            return bump;
        }

        /// `init`: create the account if absent, or (with `if_needed`)
        /// re-validate an existing one. See `Init`'s doc comment for the
        /// field meanings. **Host-test note:** the CPI-driving branches
        /// (fresh-account `CreateAccount`, pre-funded `Transfer`+`Allocate`+
        /// `Assign`) cannot run off-chain — `cpi.invoke`/`invokeSigned` fail
        /// cleanly with `error.CrossProgramInvocationFailed` there (see
        /// `cpi.zig`'s own precedent test) — so those paths are
        /// CONFORMANCE-ONLY. The `if_needed`-already-satisfied SPACE check
        /// runs BEFORE any `Rent.get()`/CPI call and so IS host-testable; the
        /// rent-exemption half of that same branch calls `Rent.get()`, which
        /// this repo's vendored base SDK returns UNINITIALIZED memory for
        /// off-chain (not a documented default) — verified this pass by
        /// direct probe, not assumed — so it is conformance-only too.
        fn applyInit(comptime field_name: [:0]const u8, comptime c: Constraint, comptime init_c: Init, ctx: *const Context, bound: *Self, bumps: *const BumpMap, args: anytype) Error!void {
            const acc = @field(bound.*, field_name);

            const base_space: usize = switch (init_c.space) {
                .exact => |n| n,
                .borsh => |T| borsh.sizeOf(T),
            };
            const disc_len: usize = if (init_c.stamp_discriminator) |d| d.len else 0;
            const space = base_space + disc_len;

            const payer = @field(bound.*, init_c.payer);
            const owner_id: PublicKey = init_c.owner orelse ctx.program_id.*;
            const already_ours = acc.ownerId().equals(owner_id);

            if (init_c.if_needed and already_ours) {
                // Idempotent re-validate path — NO CreateAccount CPI at all.
                // Space check FIRST (host-testable, no Rent/CPI reached on a
                // mismatch) then rent-exemption (conformance-only, see above).
                if (acc.dataLen() != space) return Error.SpaceMismatch;
                const rent = try sol.rent.Rent.get();
                if (!rent.isExempt(acc.lamports().*, acc.dataLen())) return Error.RentNotExempt;
                return;
            }

            // Everything below creates/tops-up the account via CPI —
            // conformance-only (see the doc comment above).
            const rent = try sol.rent.Rent.get();
            const min_balance = rent.getMinimumBalance(space);

            const signer_seeds: []const []const []const u8 = if (comptime c.seeds) |sd| blk: {
                var seed_key_storage: [sd.len]PublicKey = undefined;
                var arg_storage: [sd.len][MAX_ARG_SEED_LEN]u8 = undefined;
                const seed_bytes = resolveSeedBytes(sd, bound, args, &seed_key_storage, &arg_storage);
                const bump = @field(bumps.*, field_name).?;
                var bump_byte = [1]u8{bump};
                var full_seeds: [sd.len + 1][]const u8 = undefined;
                @memcpy(full_seeds[0..sd.len], &seed_bytes);
                full_seeds[sd.len] = &bump_byte;
                break :blk &.{&full_seeds};
            } else &.{};

            if (acc.lamports().* == 0) {
                var data_buf = cpi.createAccountData(min_balance, space, owner_id);
                const metas = [_]Account.Param{
                    .{ .id = &payer.ptr.id, .is_writable = true, .is_signer = true },
                    .{ .id = &acc.ptr.id, .is_writable = true, .is_signer = true },
                };
                const infos = [_]Account.Info{ payer.info(), acc.info() };
                if (signer_seeds.len > 0) {
                    try cpi.invokeSigned(&cpi.system_program_id, &metas, &data_buf, &infos, signer_seeds);
                } else {
                    try cpi.invoke(&cpi.system_program_id, &metas, &data_buf, &infos);
                }
            } else {
                // Pre-funded account: CreateAccount refuses a non-zero-lamport
                // target (SystemError::AccountAlreadyInUse), so top up, then
                // Allocate (sets data_len), then Assign (sets owner).
                if (acc.lamports().* < min_balance) {
                    try cpi.systemTransfer(payer, acc, min_balance - acc.lamports().*);
                }
                {
                    var data_buf = cpi.allocateData(space);
                    const metas = [_]Account.Param{.{ .id = &acc.ptr.id, .is_writable = true, .is_signer = true }};
                    const infos = [_]Account.Info{acc.info()};
                    if (signer_seeds.len > 0) {
                        try cpi.invokeSigned(&cpi.system_program_id, &metas, &data_buf, &infos, signer_seeds);
                    } else {
                        try cpi.invoke(&cpi.system_program_id, &metas, &data_buf, &infos);
                    }
                }
                {
                    var data_buf = cpi.assignData(owner_id);
                    const metas = [_]Account.Param{.{ .id = &acc.ptr.id, .is_writable = true, .is_signer = true }};
                    const infos = [_]Account.Info{acc.info()};
                    if (signer_seeds.len > 0) {
                        try cpi.invokeSigned(&cpi.system_program_id, &metas, &data_buf, &infos, signer_seeds);
                    } else {
                        try cpi.invoke(&cpi.system_program_id, &metas, &data_buf, &infos);
                    }
                }
            }

            if (init_c.stamp_discriminator) |d| {
                @memcpy(acc.data()[0..d.len], d);
            }
        }

        /// `realloc`: resize at parse time. The over-limit check is PURE
        /// ARITHMETIC against `ACCOUNT_DATA_PADDING` and runs BEFORE any
        /// Rent/CPI call, so it (and the shrink path, which needs neither) IS
        /// host-testable; the growth lamport top-up is a CPI and so is
        /// conformance-only.
        fn applyRealloc(comptime field_name: [:0]const u8, comptime realloc_c: Realloc, bound: *Self) Error!void {
            const acc = @field(bound.*, field_name);
            const current_len = acc.dataLen();
            if (realloc_c.new_len <= current_len) {
                // Shrink or same size: no CPI, no rent-exempt lookup at all.
                acc.reallocUnchecked(realloc_c.new_len);
                return;
            }
            const delta = realloc_c.new_len - current_len;
            if (delta > sol.account.ACCOUNT_DATA_PADDING) return Error.ReallocExceedsLimit;

            // Conformance-only from here: lamport top-up via CPI.
            const payer = @field(bound.*, realloc_c.payer);
            const rent = try sol.rent.Rent.get();
            const min_balance = rent.getMinimumBalance(realloc_c.new_len);
            if (acc.lamports().* < min_balance) {
                try cpi.systemTransfer(payer, acc, min_balance - acc.lamports().*);
            }
            acc.reallocUnchecked(realloc_c.new_len);
        }
    };
}

// ---------------------------------------------------------------------------
// Tests: the comptime-safety EXHAUSTIVE MATRIX.
//
// These run on the host (is_bpf_program == false), building Contexts by hand so
// no raw sBPF input-region is needed. The matrix proves that for EACH
// constraint there is (a) a POSITIVE case — a valid account passes — and (b) a
// NEGATIVE case — a violation returns the EXACT error mapped to that exploit
// class — plus constraint combinations, multi-account schemas, and the
// zero-validation guarantee for unconstrained accounts.
//
//   constraint     | exploit blocked            | error on violation
//   ---------------+----------------------------+-----------------------------
//   is_signer      | missing signer check (#1)   | MissingRequiredSignature
//   is_writable    | write to read-only account | AccountNotWritable
//   executable     | fake / non-program account  | InvalidAccountExecutableFlag
//   owner          | owner confusion             | InvalidAccountOwner
//   address        | account substitution        | InvalidAccountAddress
//   discriminator  | wrong-type / uninitialized  | AccountDiscriminatorMismatch
// ---------------------------------------------------------------------------

const testing = std.testing;

/// Build a stand-alone Account backed by a caller-owned Account.Data.
fn mkAccount(data: *Account.Data) Account {
    return Account{ .ptr = data };
}

fn mkData(opts: struct {
    id: PublicKey,
    owner: PublicKey = PublicKey.from(.{0} ** 32),
    is_signer: u8 = 0,
    is_writable: u8 = 0,
    is_executable: u8 = 0,
}) Account.Data {
    return .{
        .duplicate_index = 255,
        .is_signer = opts.is_signer,
        .is_writable = opts.is_writable,
        .is_executable = opts.is_executable,
        .original_data_len = 0,
        .id = opts.id,
        .owner_id = opts.owner,
        .lamports = 0,
        .data_len = 0,
    };
}

/// A contiguous [88-byte header || N-byte payload] backing so that
/// `Account.data()` (which reads the payload at `ptr + DATA_HEADER`) returns
/// real bytes — required to exercise the `discriminator` constraint on host.
fn DataBacked(comptime N: usize) type {
    return extern struct {
        header: Account.Data,
        payload: [N]u8,

        const SelfB = @This();

        fn init(id: PublicKey, owner: PublicKey, bytes: [N]u8) SelfB {
            return .{
                .header = .{
                    .duplicate_index = 255,
                    .is_signer = 0,
                    .is_writable = 0,
                    .is_executable = 0,
                    .original_data_len = N,
                    .id = id,
                    .owner_id = owner,
                    .lamports = 0,
                    .data_len = N,
                },
                .payload = bytes,
            };
        }

        fn account(self: *SelfB) Account {
            return Account{ .ptr = &self.header };
        }
    };
}

comptime {
    // The DataBacked layout only works if the payload sits exactly at the
    // header boundary the runtime uses.
    std.debug.assert(@offsetOf(DataBacked(8), "payload") == Account.DATA_HEADER);
}

fn ctxWith(accounts: []const Account) Context {
    var ctx: Context = .{
        .num_accounts = accounts.len,
        .accounts = undefined,
        .data = &.{},
        .program_id = undefined,
    };
    for (accounts, 0..) |a, i| ctx.accounts[i] = a;
    return ctx;
}

// --- is_signer -------------------------------------------------------------

test "accounts: is_signer POSITIVE — a signed account passes" {
    var d = mkData(.{ .id = PublicKey.from(.{1} ** 32), .is_signer = 1 });
    const Schema = Accounts(&.{.{ .name = "authority", .constraint = .{ .is_signer = true } }});
    const ctx = ctxWith(&.{mkAccount(&d)});
    const bound = try Schema.parse(&ctx, .{});
    try testing.expect(bound.authority.isSigner());
}

// THE HEADLINE SAFETY TEST: a required-signer account passed WITHOUT its
// signature is rejected at validation time. This is the "missing signer check"
// exploit — the single most common Solana vulnerability — caught by the
// comptime-generated validator instead of silently executing.
test "accounts: is_signer NEGATIVE — missing signer is rejected" {
    var authority_data = mkData(.{ .id = PublicKey.from(.{1} ** 32), .is_signer = 0 }); // NOT signed
    const Schema = Accounts(&.{
        .{ .name = "authority", .constraint = .{ .is_signer = true } },
    });
    const ctx = ctxWith(&.{mkAccount(&authority_data)});
    try testing.expectError(Error.MissingRequiredSignature, Schema.parse(&ctx, .{}));
}

// --- is_writable -----------------------------------------------------------

test "accounts: is_writable POSITIVE — a writable account passes" {
    var d = mkData(.{ .id = PublicKey.from(.{2} ** 32), .is_writable = 1 });
    const Schema = Accounts(&.{.{ .name = "state", .constraint = .{ .is_writable = true } }});
    const ctx = ctxWith(&.{mkAccount(&d)});
    const bound = try Schema.parse(&ctx, .{});
    try testing.expect(bound.state.isWritable());
}

test "accounts: is_writable NEGATIVE — a read-only account is rejected" {
    var d = mkData(.{ .id = PublicKey.from(.{2} ** 32), .is_writable = 0 });
    const Schema = Accounts(&.{.{ .name = "state", .constraint = .{ .is_writable = true } }});
    const ctx = ctxWith(&.{mkAccount(&d)});
    try testing.expectError(Error.AccountNotWritable, Schema.parse(&ctx, .{}));
}

// --- executable ------------------------------------------------------------

test "accounts: executable POSITIVE — required true and false both pass" {
    var prog = mkData(.{ .id = PublicKey.from(.{3} ** 32), .is_executable = 1 });
    const NeedsExec = Accounts(&.{.{ .name = "program", .constraint = .{ .executable = true } }});
    const ctx_exec = ctxWith(&.{mkAccount(&prog)});
    _ = try NeedsExec.parse(&ctx_exec, .{});

    var plain = mkData(.{ .id = PublicKey.from(.{4} ** 32), .is_executable = 0 });
    const NeedsData = Accounts(&.{.{ .name = "data", .constraint = .{ .executable = false } }});
    const ctx_data = ctxWith(&.{mkAccount(&plain)});
    _ = try NeedsData.parse(&ctx_data, .{});
}

test "accounts: executable NEGATIVE — flag mismatch is rejected (both directions)" {
    var plain = mkData(.{ .id = PublicKey.from(.{4} ** 32), .is_executable = 0 });
    const NeedsExec = Accounts(&.{.{ .name = "program", .constraint = .{ .executable = true } }});
    try testing.expectError(Error.InvalidAccountExecutableFlag, NeedsExec.parse(&ctxWith(&.{mkAccount(&plain)}), .{}));

    var prog = mkData(.{ .id = PublicKey.from(.{3} ** 32), .is_executable = 1 });
    const NeedsData = Accounts(&.{.{ .name = "data", .constraint = .{ .executable = false } }});
    try testing.expectError(Error.InvalidAccountExecutableFlag, NeedsData.parse(&ctxWith(&.{mkAccount(&prog)}), .{}));
}

// --- owner -----------------------------------------------------------------

test "accounts: owner POSITIVE — matching owner passes" {
    const prog = comptime PublicKey.from(.{7} ** 32);
    var d = mkData(.{ .id = PublicKey.from(.{2} ** 32), .owner = prog });
    const Schema = Accounts(&.{.{ .name = "state", .constraint = .{ .owner = prog } }});
    const ctx = ctxWith(&.{mkAccount(&d)});
    const bound = try Schema.parse(&ctx, .{});
    try testing.expect(bound.state.ownerId().equals(prog));
}

test "accounts: owner NEGATIVE — owner confusion is rejected" {
    const expected_owner = comptime PublicKey.from(.{7} ** 32);
    const wrong_owner = PublicKey.from(.{9} ** 32);
    var state_data = mkData(.{ .id = PublicKey.from(.{2} ** 32), .owner = wrong_owner });
    const Schema = Accounts(&.{
        .{ .name = "state", .constraint = .{ .owner = expected_owner } },
    });
    const ctx = ctxWith(&.{mkAccount(&state_data)});
    try testing.expectError(Error.InvalidAccountOwner, Schema.parse(&ctx, .{}));
}

// --- address ---------------------------------------------------------------

test "accounts: address POSITIVE — matching address passes" {
    const expected = comptime PublicKey.from(.{3} ** 32);
    var d = mkData(.{ .id = expected });
    const Schema = Accounts(&.{.{ .name = "config", .constraint = .{ .address = expected } }});
    const ctx = ctxWith(&.{mkAccount(&d)});
    const bound = try Schema.parse(&ctx, .{});
    try testing.expect(bound.config.id().equals(expected));
}

test "accounts: address NEGATIVE — substitution is rejected" {
    const expected = comptime PublicKey.from(.{3} ** 32);
    var data = mkData(.{ .id = PublicKey.from(.{4} ** 32) }); // wrong key
    const Schema = Accounts(&.{
        .{ .name = "config", .constraint = .{ .address = expected } },
    });
    const ctx = ctxWith(&.{mkAccount(&data)});
    try testing.expectError(Error.InvalidAccountAddress, Schema.parse(&ctx, .{}));
}

// --- discriminator ---------------------------------------------------------

test "accounts: discriminator POSITIVE — matching prefix passes" {
    const disc = "VAULTACC";
    var backing = DataBacked(16).init(
        PublicKey.from(.{5} ** 32),
        PublicKey.from(.{0} ** 32),
        ("VAULTACC" ++ [_]u8{0} ** 8).*,
    );
    const Schema = Accounts(&.{.{ .name = "state", .constraint = .{ .discriminator = disc } }});
    const ctx = ctxWith(&.{backing.account()});
    _ = try Schema.parse(&ctx, .{});
}

test "accounts: discriminator NEGATIVE — wrong tag bytes are rejected" {
    const disc = "VAULTACC";
    var backing = DataBacked(16).init(
        PublicKey.from(.{5} ** 32),
        PublicKey.from(.{0} ** 32),
        ("MINTACCT" ++ [_]u8{0} ** 8).*, // wrong discriminator
    );
    const Schema = Accounts(&.{.{ .name = "state", .constraint = .{ .discriminator = disc } }});
    const ctx = ctxWith(&.{backing.account()});
    try testing.expectError(Error.AccountDiscriminatorMismatch, Schema.parse(&ctx, .{}));
}

test "accounts: discriminator NEGATIVE — data too short is rejected" {
    const disc = "VAULTACC"; // 8 bytes required
    var backing = DataBacked(4).init(
        PublicKey.from(.{5} ** 32),
        PublicKey.from(.{0} ** 32),
        [_]u8{ 'V', 'A', 'U', 'L' }, // only 4 bytes present
    );
    const Schema = Accounts(&.{.{ .name = "state", .constraint = .{ .discriminator = disc } }});
    const ctx = ctxWith(&.{backing.account()});
    try testing.expectError(Error.AccountDiscriminatorMismatch, Schema.parse(&ctx, .{}));
}

// --- combinations: multiple constraints on ONE account ---------------------

test "accounts: combination POSITIVE — all constraints on one account pass" {
    const prog = comptime PublicKey.from(.{7} ** 32);
    const addr = comptime PublicKey.from(.{8} ** 32);
    var backing = DataBacked(16).init(addr, prog, ("VAULTACC" ++ [_]u8{0} ** 8).*);
    backing.header.is_signer = 1;
    backing.header.is_writable = 1;
    const Schema = Accounts(&.{.{ .name = "state", .constraint = .{
        .is_signer = true,
        .is_writable = true,
        .owner = prog,
        .address = addr,
        .discriminator = "VAULTACC",
    } }});
    const ctx = ctxWith(&.{backing.account()});
    _ = try Schema.parse(&ctx, .{});
}

test "accounts: combination NEGATIVE — one violated constraint in a combo yields its exact error" {
    const prog = comptime PublicKey.from(.{7} ** 32);
    const addr = comptime PublicKey.from(.{8} ** 32);
    // Everything valid EXCEPT the owner → must surface InvalidAccountOwner, not
    // any of the other (satisfied) constraints.
    var backing = DataBacked(16).init(addr, PublicKey.from(.{9} ** 32), ("VAULTACC" ++ [_]u8{0} ** 8).*);
    backing.header.is_signer = 1;
    backing.header.is_writable = 1;
    const Schema = Accounts(&.{.{ .name = "state", .constraint = .{
        .is_signer = true,
        .is_writable = true,
        .owner = prog,
        .address = addr,
        .discriminator = "VAULTACC",
    } }});
    const ctx = ctxWith(&.{backing.account()});
    try testing.expectError(Error.InvalidAccountOwner, Schema.parse(&ctx, .{}));
}

// --- combinations: multiple ACCOUNTS ---------------------------------------

test "accounts: multi-account POSITIVE — positional bind of three accounts" {
    const prog = comptime PublicKey.from(.{7} ** 32);
    var authority = mkData(.{ .id = PublicKey.from(.{1} ** 32), .is_signer = 1, .is_writable = 1 });
    var state = mkData(.{ .id = PublicKey.from(.{2} ** 32), .owner = prog, .is_writable = 1 });
    var sysvar = mkData(.{ .id = PublicKey.from(.{3} ** 32) });
    const Schema = Accounts(&.{
        .{ .name = "authority", .constraint = .{ .is_signer = true, .is_writable = true } },
        .{ .name = "state", .constraint = .{ .is_writable = true, .owner = prog } },
        .{ .name = "clock", .constraint = .{} },
    });
    const ctx = ctxWith(&.{ mkAccount(&authority), mkAccount(&state), mkAccount(&sysvar) });
    const bound = try Schema.parse(&ctx, .{});
    // Positional binding: field N is account[N].
    try testing.expect(bound.authority.id().equals(PublicKey.from(.{1} ** 32)));
    try testing.expect(bound.state.id().equals(PublicKey.from(.{2} ** 32)));
    try testing.expect(bound.clock.id().equals(PublicKey.from(.{3} ** 32)));
}

test "accounts: multi-account NEGATIVE — a violation on the SECOND account is caught" {
    const prog = comptime PublicKey.from(.{7} ** 32);
    var authority = mkData(.{ .id = PublicKey.from(.{1} ** 32), .is_signer = 1 });
    var state = mkData(.{ .id = PublicKey.from(.{2} ** 32), .owner = PublicKey.from(.{9} ** 32) }); // wrong owner
    const Schema = Accounts(&.{
        .{ .name = "authority", .constraint = .{ .is_signer = true } },
        .{ .name = "state", .constraint = .{ .owner = prog } },
    });
    const ctx = ctxWith(&.{ mkAccount(&authority), mkAccount(&state) });
    try testing.expectError(Error.InvalidAccountOwner, Schema.parse(&ctx, .{}));
}

// --- zero-validation guarantee (unconstrained account) ---------------------

test "accounts: unconstrained account emits NO validation (behavioral proof)" {
    // A maximally "hostile" account: not a signer, not writable, zero owner, an
    // arbitrary address, no data. With an EMPTY constraint it must still parse —
    // proving the comptime generator emitted no branches for this field.
    var hostile = mkData(.{ .id = PublicKey.from(.{0xEE} ** 32), .is_signer = 0, .is_writable = 0 });
    const Schema = Accounts(&.{.{ .name = "anything", .constraint = .{} }});
    const ctx = ctxWith(&.{mkAccount(&hostile)});
    const bound = try Schema.parse(&ctx, .{});
    try testing.expect(!bound.anything.isSigner());
    try testing.expect(!bound.anything.isWritable());
}

test "accounts: mixed constrained + unconstrained — only the constrained field is checked" {
    var signer = mkData(.{ .id = PublicKey.from(.{1} ** 32), .is_signer = 1 });
    var whatever = mkData(.{ .id = PublicKey.from(.{2} ** 32) }); // unsigned, unowned — fine
    const Schema = Accounts(&.{
        .{ .name = "authority", .constraint = .{ .is_signer = true } },
        .{ .name = "rest", .constraint = .{} },
    });
    const ctx = ctxWith(&.{ mkAccount(&signer), mkAccount(&whatever) });
    _ = try Schema.parse(&ctx, .{});
}

// --- pda_seeds: declarative only (Phase C) ----------------------------------

test "accounts: pda_seeds is comptime metadata only — parse emits no runtime check" {
    var d = mkData(.{ .id = PublicKey.from(.{0xAA} ** 32) });
    const Schema = Accounts(&.{.{ .name = "thing", .constraint = .{ .pda_seeds = &.{
        .{ .literal = "thing" },
    } } }});
    // The account is NOT the PDA for these seeds — parse must still succeed,
    // proving the declaration adds zero validation in Phase C (the runtime
    // guard remains the handler's pda.deriveAndVerify; Phase D enforces here).
    const ctx = ctxWith(&.{mkAccount(&d)});
    _ = try Schema.parse(&ctx, .{});
    // The metadata is retained on the type for the IDL emitter to walk.
    try testing.expect(Schema.account_schema[0].constraint.pda_seeds != null);
}

// --- arity -----------------------------------------------------------------

test "accounts: too few accounts is rejected" {
    const Schema = Accounts(&.{
        .{ .name = "a", .constraint = .{} },
        .{ .name = "b", .constraint = .{} },
    });
    var data = mkData(.{ .id = PublicKey.from(.{1} ** 32) });
    const ctx = ctxWith(&.{mkAccount(&data)});
    try testing.expectError(Error.NotEnoughAccountKeys, Schema.parse(&ctx, .{}));
}

test "accounts: exactly-enough and surplus accounts both bind the first N" {
    const Schema = Accounts(&.{.{ .name = "a", .constraint = .{} }});
    var a = mkData(.{ .id = PublicKey.from(.{1} ** 32) });
    var extra = mkData(.{ .id = PublicKey.from(.{2} ** 32) });
    // Exactly one required, one provided.
    _ = try Schema.parse(&ctxWith(&.{mkAccount(&a)}), .{});
    // Surplus accounts are ignored; only account[0] is bound.
    const bound = try Schema.parse(&ctxWith(&.{ mkAccount(&a), mkAccount(&extra) }), .{});
    try testing.expect(bound.a.id().equals(PublicKey.from(.{1} ** 32)));
}

// =============================================================================
// Phase E, item 1: constraint DSL (has_one / seeds+bump / init / close /
// realloc / zero / rent_exempt / constraint_fn) — Anchor-parity semantics.
//
// **Host-testability note, discovered THIS pass (not assumed):** the vendored
// base SDK's `sol.rent.Rent.get()` returns UNINITIALIZED memory off-chain
// (`solana-program-sdk-zig/src/rent.zig`'s `bpf.is_bpf_program` branch skips
// the syscall entirely and returns `var rent: Rent.Data = undefined;`
// as-is) — verified by direct probe: calling `.isExempt()`/
// `.getMinimumBalance()` on the result panics (`@intFromFloat` on a garbage
// f64 bit pattern) rather than returning a wrong-but-safe number. This is a
// property of the VENDORED file (never modified, per this repo's own
// vendoring policy — see item 4's commit), not something this SDK's new code
// can paper over. Consequence for these KATs: ANY code path that reaches
// `Rent.get()` — the `rent_exempt` constraint itself, `init`'s rent-exemption
// checks, `realloc`'s lamport top-up — is CONFORMANCE-ONLY (on-chain, where
// the syscall actually runs), not host-testable, even where the Phase-E spec
// assumed otherwise. Every KAT below is written to either avoid that path
// entirely or hit its OWN error return before `Rent.get()` is ever called.
// =============================================================================

fn hasOneSchema() type {
    return Accounts(&.{
        .{ .name = "authority", .constraint = .{} },
        .{ .name = "vault", .constraint = .{ .has_one = .{ .target = "authority", .data_offset = 0 } } },
    });
}

// --- has_one -----------------------------------------------------------

test "accounts: has_one POSITIVE — target account's key matches the data field" {
    const authority_key = PublicKey.from(.{1} ** 32);
    var authority_data = mkData(.{ .id = authority_key });
    var vault_backing = DataBacked(32).init(PublicKey.from(.{2} ** 32), PublicKey.from(.{0} ** 32), authority_key.bytes);
    const ctx = ctxWith(&.{ mkAccount(&authority_data), vault_backing.account() });
    const bound = try hasOneSchema().parse(&ctx, .{});
    try testing.expect(bound.vault.id().equals(PublicKey.from(.{2} ** 32)));
}

test "accounts: has_one NEGATIVE — a mismatched data field is rejected" {
    var authority_data = mkData(.{ .id = PublicKey.from(.{1} ** 32) });
    var vault_backing = DataBacked(32).init(PublicKey.from(.{2} ** 32), PublicKey.from(.{0} ** 32), PublicKey.from(.{0xEE} ** 32).bytes);
    const ctx = ctxWith(&.{ mkAccount(&authority_data), vault_backing.account() });
    try testing.expectError(Error.HasOneMismatch, hasOneSchema().parse(&ctx, .{}));
}

test "accounts: has_one NEGATIVE — data too short to hold the target field is rejected" {
    var authority_data = mkData(.{ .id = PublicKey.from(.{1} ** 32) });
    var vault_backing = DataBacked(4).init(PublicKey.from(.{2} ** 32), PublicKey.from(.{0} ** 32), .{ 0, 0, 0, 0 });
    const ctx = ctxWith(&.{ mkAccount(&authority_data), vault_backing.account() });
    try testing.expectError(Error.HasOneMismatch, hasOneSchema().parse(&ctx, .{}));
}

// `has_one.target` referencing a field declared AFTER the has_one field is a
// `@compileError` (`validateOrdering`/`assertEarlier`), NOT a runtime error —
// Zig's test harness has no built-in "expect this to fail to compile"
// mechanism (same mechanics gap the Phase E spec flags for borsh.zig's union
// checks), so this is manually verified rather than asserted here. Verified
// by inspection: swapping the two fields in `hasOneSchema` above (has_one
// field first, referencing a LATER "authority") produces:
//   "accounts: 'vault'.'has_one' must reference an EARLIER-declared account
//    (index < 0), but 'authority' is declared at index 1"

// --- seeds (enforced PDA) ---------------------------------------------------

test "accounts: seeds (find, no bump) POSITIVE — canonical PDA passes and reports the correct bump" {
    const program_id = comptime PublicKey.comptimeFromBase58("11111111111111111111111111111111");
    const derived = try pda.find(.{"vault"}, program_id);
    var d = mkData(.{ .id = derived.address });
    const Schema = Accounts(&.{.{ .name = "state", .constraint = .{
        .seeds = &.{.{ .literal = "vault" }},
        .seeds_program = program_id,
    } }});
    const ctx = ctxWith(&.{mkAccount(&d)});
    const r = try Schema.parse(&ctx, .{});
    try testing.expectEqual(derived.bump_seed[0], r.bumps.state.?);
}

test "accounts: seeds (find) NEGATIVE — a random key is rejected" {
    const program_id = comptime PublicKey.comptimeFromBase58("11111111111111111111111111111111");
    var d = mkData(.{ .id = PublicKey.from(.{0xAB} ** 32) });
    const Schema = Accounts(&.{.{ .name = "state", .constraint = .{
        .seeds = &.{.{ .literal = "vault" }},
        .seeds_program = program_id,
    } }});
    const ctx = ctxWith(&.{mkAccount(&d)});
    try testing.expectError(Error.SeedsMismatch, Schema.parse(&ctx, .{}));
}

test "accounts: seeds (find) NEGATIVE — a non-canonical PDA (bump-1) is rejected" {
    const program_id = comptime PublicKey.comptimeFromBase58("11111111111111111111111111111111");
    const canonical = try pda.find(.{"vault"}, program_id);
    // find() always returns the CANONICAL bump, so a non-canonical PDA (one
    // bump below) never matches — mirrors pda.zig's own KAT for this shape.
    const forced = pda.create(.{ "vault", &[_]u8{canonical.bump_seed[0] - 1} }, program_id) catch return; // on-curve -> skip
    var d = mkData(.{ .id = forced });
    const Schema = Accounts(&.{.{ .name = "state", .constraint = .{
        .seeds = &.{.{ .literal = "vault" }},
        .seeds_program = program_id,
    } }});
    const ctx = ctxWith(&.{mkAccount(&d)});
    try testing.expectError(Error.SeedsMismatch, Schema.parse(&ctx, .{}));
}

test "accounts: seeds (.account seed) resolves against an EARLIER-bound sibling account" {
    const program_id = comptime PublicKey.comptimeFromBase58("Coun1er1111111111111111111111111111111111111");
    const authority_key = [_]u8{0x11} ** 32;
    const derived = try pda.find(.{ "counter", &authority_key }, program_id);
    var authority_data = mkData(.{ .id = PublicKey.from(authority_key) });
    var state_data = mkData(.{ .id = derived.address });
    const Schema = Accounts(&.{
        .{ .name = "authority", .constraint = .{} },
        .{ .name = "state", .constraint = .{
            .seeds = &.{ .{ .literal = "counter" }, .{ .account = "authority" } },
            .seeds_program = program_id,
        } },
    });
    const ctx = ctxWith(&.{ mkAccount(&authority_data), mkAccount(&state_data) });
    const r = try Schema.parse(&ctx, .{});
    try testing.expectEqual(derived.bump_seed[0], r.bumps.state.?);
}

test "accounts: seeds (.constant bump) POSITIVE/NEGATIVE — createProgramAddress fast path" {
    const program_id = comptime PublicKey.comptimeFromBase58("11111111111111111111111111111111");
    // comptimeFindProgramAddress (base SDK, public_key.zig) runs the SAME
    // derivation at COMPTIME so both the address (for mkData) and the bump
    // (for the schema's `.bump = .constant(...)`, itself a comptime value)
    // come from one comptime-known source.
    const canonical = comptime PublicKey.comptimeFindProgramAddress(.{"vault"}, program_id);
    const bump = canonical.bump_seed[0];

    var good = mkData(.{ .id = canonical.address });
    const Schema = Accounts(&.{.{ .name = "state", .constraint = .{
        .seeds = &.{.{ .literal = "vault" }},
        .bump = .{ .constant = bump },
        .seeds_program = program_id,
    } }});
    _ = try Schema.parse(&ctxWith(&.{mkAccount(&good)}), .{});

    // Wrong bump -> a different (non-matching) address.
    var wrong_bump_schema_data = mkData(.{ .id = canonical.address });
    const WrongBump = Accounts(&.{.{ .name = "state", .constraint = .{
        .seeds = &.{.{ .literal = "vault" }},
        .bump = .{ .constant = bump -% 1 },
        .seeds_program = program_id,
    } }});
    try testing.expectError(Error.SeedsMismatch, WrongBump.parse(&ctxWith(&.{mkAccount(&wrong_bump_schema_data)}), .{}));
}

test "accounts: seeds (.arg bump) POSITIVE/NEGATIVE — runtime-supplied bump from instruction Args" {
    const program_id = comptime PublicKey.comptimeFromBase58("11111111111111111111111111111111");
    const canonical = comptime PublicKey.comptimeFindProgramAddress(.{"vault"}, program_id);
    const bump = canonical.bump_seed[0];
    const Schema = Accounts(&.{.{ .name = "state", .constraint = .{
        .seeds = &.{.{ .literal = "vault" }},
        .bump = .{ .arg = "bump" },
        .seeds_program = program_id,
    } }});

    var good = mkData(.{ .id = canonical.address });
    _ = try Schema.parse(&ctxWith(&.{mkAccount(&good)}), .{ .bump = bump });

    var bad = mkData(.{ .id = canonical.address });
    try testing.expectError(Error.SeedsMismatch, Schema.parse(&ctxWith(&.{mkAccount(&bad)}), .{ .bump = bump -% 1 }));
}

// --- zero --------------------------------------------------------------

test "accounts: zero POSITIVE — an all-zero prefix passes" {
    var backing = DataBacked(8).init(PublicKey.from(.{1} ** 32), PublicKey.from(.{0} ** 32), [_]u8{0} ** 8);
    const Schema = Accounts(&.{.{ .name = "state", .constraint = .{ .zero = .{ .discriminator_len = 8 } } }});
    _ = try Schema.parse(&ctxWith(&.{backing.account()}), .{});
}

test "accounts: zero NEGATIVE — any non-zero byte in the prefix is rejected" {
    var backing = DataBacked(8).init(PublicKey.from(.{1} ** 32), PublicKey.from(.{0} ** 32), .{ 0, 0, 0, 1, 0, 0, 0, 0 });
    const Schema = Accounts(&.{.{ .name = "state", .constraint = .{ .zero = .{ .discriminator_len = 8 } } }});
    try testing.expectError(Error.AccountNotZeroed, Schema.parse(&ctxWith(&.{backing.account()}), .{}));
}

test "accounts: zero + init on the SAME underlying account twice is rejected (self-CPI guard)" {
    var backing = DataBacked(8).init(PublicKey.from(.{1} ** 32), PublicKey.from(.{0} ** 32), [_]u8{0} ** 8);
    const Schema = Accounts(&.{
        .{ .name = "a", .constraint = .{ .zero = .{ .discriminator_len = 8 } } },
        .{ .name = "b", .constraint = .{ .zero = .{ .discriminator_len = 8 } } },
    });
    const acc = backing.account();
    try testing.expectError(Error.DuplicateZeroOrInit, Schema.parse(&ctxWith(&.{ acc, acc }), .{}));
}

// --- constraint_fn -----------------------------------------------------

fn authorityIsSigner(bound: anytype) bool {
    return bound.authority.isSigner();
}

test "accounts: constraint_fn POSITIVE/NEGATIVE — arbitrary predicate over the partially-bound struct" {
    const Schema = Accounts(&.{
        .{ .name = "authority", .constraint = .{} },
        .{ .name = "state", .constraint = .{ .constraint_fn = authorityIsSigner } },
    });
    var authority_signed = mkData(.{ .id = PublicKey.from(.{1} ** 32), .is_signer = 1 });
    var state = mkData(.{ .id = PublicKey.from(.{2} ** 32) });
    _ = try Schema.parse(&ctxWith(&.{ mkAccount(&authority_signed), mkAccount(&state) }), .{});

    var authority_unsigned = mkData(.{ .id = PublicKey.from(.{1} ** 32), .is_signer = 0 });
    try testing.expectError(
        Error.RawConstraintFailed,
        Schema.parse(&ctxWith(&.{ mkAccount(&authority_unsigned), mkAccount(&state) }), .{}),
    );
}

// --- close ---------------------------------------------------------------

test "accounts: close drains lamports to the destination and hands the source back to System" {
    const Schema = Accounts(&.{
        .{ .name = "source", .constraint = .{} },
        .{ .name = "dest", .constraint = .{} },
    });
    var src_data = mkData(.{ .id = PublicKey.from(.{1} ** 32), .owner = PublicKey.from(.{9} ** 32) });
    src_data.lamports = 1000;
    src_data.data_len = 0;
    var dest_data = mkData(.{ .id = PublicKey.from(.{2} ** 32) });
    dest_data.lamports = 500;
    const ctx = ctxWith(&.{ mkAccount(&src_data), mkAccount(&dest_data) });
    const bound = try Schema.parse(&ctx, .{});

    try Schema.closeAccount(&bound, "source", "dest");

    try testing.expectEqual(@as(u64, 0), bound.source.lamports().*);
    try testing.expectEqual(@as(u64, 1500), bound.dest.lamports().*);
    try testing.expect(bound.source.ownerId().equals(cpi.system_program_id));
    try testing.expectEqual(@as(u64, 0), bound.source.dataLen());
}

test "accounts: close rejects draining an account into itself (same underlying pubkey)" {
    const Schema = Accounts(&.{
        .{ .name = "source", .constraint = .{} },
        .{ .name = "dest", .constraint = .{} },
    });
    var data = mkData(.{ .id = PublicKey.from(.{1} ** 32) });
    data.lamports = 1000;
    const acc = mkAccount(&data);
    const ctx = ctxWith(&.{ acc, acc }); // SAME account bound to both slots
    const bound = try Schema.parse(&ctx, .{});
    try testing.expectError(Error.CloseTargetIsSelf, Schema.closeAccount(&bound, "source", "dest"));
}

// --- realloc ---------------------------------------------------------------

test "accounts: realloc shrink needs no CPI and always succeeds" {
    var payer_data = mkData(.{ .id = PublicKey.from(.{1} ** 32), .is_signer = 1, .is_writable = 1 });
    var backing = DataBacked(64).init(PublicKey.from(.{2} ** 32), PublicKey.from(.{0} ** 32), [_]u8{0} ** 64);
    const Schema = Accounts(&.{
        .{ .name = "payer", .constraint = .{} },
        .{ .name = "state", .constraint = .{ .realloc = .{ .new_len = 16, .payer = "payer" } } },
    });
    const bound = try Schema.parse(&ctxWith(&.{ mkAccount(&payer_data), backing.account() }), .{});
    try testing.expectEqual(@as(u64, 16), bound.state.dataLen());
}

test "accounts: realloc growth exceeding ACCOUNT_DATA_PADDING is rejected BEFORE any Rent/CPI call" {
    var payer_data = mkData(.{ .id = PublicKey.from(.{1} ** 32), .is_signer = 1, .is_writable = 1 });
    var backing = DataBacked(8).init(PublicKey.from(.{2} ** 32), PublicKey.from(.{0} ** 32), [_]u8{0} ** 8);
    // original_data_len for DataBacked(8) is 8; requesting way past the
    // ACCOUNT_DATA_PADDING (10240) budget must be rejected by pure
    // arithmetic, never reaching Rent.get() (which would panic on host —
    // see this section's header comment).
    const huge = 8 + sol.account.ACCOUNT_DATA_PADDING + 1;
    const Schema = Accounts(&.{
        .{ .name = "payer", .constraint = .{} },
        .{ .name = "state", .constraint = .{ .realloc = .{ .new_len = huge, .payer = "payer" } } },
    });
    try testing.expectError(Error.ReallocExceedsLimit, Schema.parse(&ctxWith(&.{ mkAccount(&payer_data), backing.account() }), .{}));
}

test "accounts: realloc on the SAME underlying account across two fields is rejected" {
    var payer_data = mkData(.{ .id = PublicKey.from(.{1} ** 32), .is_signer = 1, .is_writable = 1 });
    var backing = DataBacked(64).init(PublicKey.from(.{2} ** 32), PublicKey.from(.{0} ** 32), [_]u8{0} ** 64);
    const Schema = Accounts(&.{
        .{ .name = "payer", .constraint = .{} },
        .{ .name = "a", .constraint = .{ .realloc = .{ .new_len = 16, .payer = "payer" } } },
        .{ .name = "b", .constraint = .{ .realloc = .{ .new_len = 16, .payer = "payer" } } },
    });
    const acc = backing.account();
    try testing.expectError(Error.DuplicateRealloc, Schema.parse(&ctxWith(&.{ mkAccount(&payer_data), acc, acc }), .{}));
}

// --- init (CPI-driving paths — CONFORMANCE-ONLY; see this section's header) -
//
// A fresh-account `init` KAT (`.owner`, non-`if_needed`) was ATTEMPTED here
// and removed after empirical verification: `applyInit` computes
// `Rent.get().getMinimumBalance(space)` BEFORE it even checks whether the
// account is zero-lamport (fresh) or pre-funded, so EVERY non-`if_needed`
// `init` path — not just the CPI call itself — hits the vendored SDK's
// `Rent.get()` host quirk (this section's header comment) and crashes
// (`integer overflow` inside `getMinimumBalance`, verified by direct test
// run, not assumed) before ever reaching `cpi.invoke`. Unlike `realloc`
// (whose over-limit check was deliberately ordered BEFORE the Rent lookup),
// `init`'s space/rent computation is Anchor's own first step and has no
// Rent-free sub-check to isolate — so the ENTIRE non-`if_needed` `init` path
// is conformance-only, with no host-testable partial coverage beyond
// `if_needed`'s space-mismatch branch (below) and the pure `borsh.sizeOf`/
// `exact` space-computation arithmetic already covered by `borsh.zig`'s own
// tests. Flagged in this task's final report as a discovered environment
// constraint, not a spec cut.

test "accounts: init_if_needed re-validate path checks SPACE before ever touching Rent.get() (host-testable half)" {
    // The account is ALREADY owned by the target program (skips creation),
    // but its data_len does NOT match the requested space — SpaceMismatch
    // must fire BEFORE Rent.get() is reached (which would panic on host, see
    // this section's header comment). The POSITIVE (space matches AND
    // rent-exempt) branch is conformance-only for that reason.
    const owner = comptime PublicKey.from(.{7} ** 32);
    var backing = DataBacked(4).init(PublicKey.from(.{1} ** 32), owner, .{ 0, 0, 0, 0 }); // data_len=4, space wants 8
    var payer_data = mkData(.{ .id = PublicKey.from(.{2} ** 32), .is_signer = 1, .is_writable = 1 });
    const Schema = Accounts(&.{
        .{ .name = "payer", .constraint = .{ .is_signer = true, .is_writable = true } },
        .{ .name = "state", .constraint = .{ .init = .{
            .space = .{ .exact = 8 },
            .payer = "payer",
            .owner = owner,
            .if_needed = true,
        } } },
    });
    const ctx = ctxWith(&.{ mkAccount(&payer_data), backing.account() });
    try testing.expectError(Error.SpaceMismatch, Schema.parse(&ctx, .{}));
}

// =============================================================================
// Phase F, gap 1: `seeds` with a RUNTIME-instruction-arg-derived `Seed.arg`
// (paralleling `BumpSource.arg`, which already existed for the BUMP alone).
// Resolved via `resolveSeedBytes`/`encodeArgSeed`, shared by BOTH
// `computeSeedBump` (the enforced check exercised below) and `applyInit`'s
// CPI signer-seeds assembly — the two can never resolve a seed differently
// because they call the SAME function. `applyInit`'s own CreateAccount CPI
// EXECUTION remains conformance-only for ANY seed source (not just `.arg`)
// — see the "init (CPI-driving paths)" section above for the pre-existing,
// independently-documented `Rent.get()` host limitation that predates this
// gap and applies regardless of seed source. These tests instead prove
// seed+bump CORRECTNESS through the public `seeds` constraint — the exact
// mechanism `applyInit` reuses for its signer seeds — which is the
// host-testable half the Phase F acceptance bar asks for ("at minimum
// assert the constructed ... seeds/bump are correct").
// =============================================================================

test "accounts: seeds .arg — u64 runtime arg PDA derives and validates (POSITIVE), correct bump" {
    const program_id = comptime PublicKey.comptimeFromBase58("11111111111111111111111111111111");
    var epoch_bytes: [8]u8 = undefined;
    std.mem.writeInt(u64, &epoch_bytes, 42, .little);
    const derived = try pda.find(.{ "journal", &epoch_bytes }, program_id);

    var d = mkData(.{ .id = derived.address });
    const Schema = Accounts(&.{.{ .name = "journal", .constraint = .{
        .seeds = &.{ .{ .literal = "journal" }, .{ .arg = "epoch" } },
        .seeds_program = program_id,
    } }});
    const ctx = ctxWith(&.{mkAccount(&d)});
    const r = try Schema.parse(&ctx, .{ .epoch = @as(u64, 42) });
    try testing.expectEqual(derived.bump_seed[0], r.bumps.journal.?);
}

test "accounts: seeds .arg NEGATIVE — the wrong arg value is rejected" {
    const program_id = comptime PublicKey.comptimeFromBase58("11111111111111111111111111111111");
    var epoch_bytes: [8]u8 = undefined;
    std.mem.writeInt(u64, &epoch_bytes, 42, .little);
    const derived = try pda.find(.{ "journal", &epoch_bytes }, program_id);

    var d = mkData(.{ .id = derived.address }); // the PDA for epoch=42
    const Schema = Accounts(&.{.{ .name = "journal", .constraint = .{
        .seeds = &.{ .{ .literal = "journal" }, .{ .arg = "epoch" } },
        .seeds_program = program_id,
    } }});
    const ctx = ctxWith(&.{mkAccount(&d)});
    // The account IS a real journal PDA, but for epoch=42, not epoch=43 —
    // must be rejected, exactly like the existing `.account`/`.literal`
    // "wrong seed" tests.
    try testing.expectError(Error.SeedsMismatch, Schema.parse(&ctx, .{ .epoch = @as(u64, 43) }));
}

test "accounts: seeds .arg — combined with .literal AND .account seeds (three-seed derivation)" {
    const program_id = comptime PublicKey.comptimeFromBase58("Coun1er1111111111111111111111111111111111111");
    const authority_key = [_]u8{0x11} ** 32;
    var epoch_bytes: [8]u8 = undefined;
    std.mem.writeInt(u64, &epoch_bytes, 7, .little);
    const derived = try pda.find(.{ "counter", &authority_key, &epoch_bytes }, program_id);

    var authority_data = mkData(.{ .id = PublicKey.from(authority_key) });
    var state_data = mkData(.{ .id = derived.address });
    const Schema = Accounts(&.{
        .{ .name = "authority", .constraint = .{} },
        .{ .name = "state", .constraint = .{
            .seeds = &.{ .{ .literal = "counter" }, .{ .account = "authority" }, .{ .arg = "epoch" } },
            .seeds_program = program_id,
        } },
    });
    const ctx = ctxWith(&.{ mkAccount(&authority_data), mkAccount(&state_data) });
    const r = try Schema.parse(&ctx, .{ .epoch = @as(u64, 7) });
    try testing.expectEqual(derived.bump_seed[0], r.bumps.state.?);
}

test "accounts: seeds .arg — explicit .constant bump uses the createProgramAddress fast path" {
    const program_id = comptime PublicKey.comptimeFromBase58("11111111111111111111111111111111");
    const epoch: u64 = 9;
    // `.bump = .constant(...)` lives in the comptime `schema`, so the bump
    // itself must be comptime-known — derive it via `comptimeFindProgramAddress`
    // (matching the existing "seeds (.constant bump)" test's precedent),
    // not the runtime `pda.find`.
    const epoch_bytes = comptime blk: {
        var b: [8]u8 = undefined;
        std.mem.writeInt(u64, &b, 9, .little);
        break :blk b;
    };
    const canonical = comptime PublicKey.comptimeFindProgramAddress(.{ "journal", &epoch_bytes }, program_id);
    const bump = canonical.bump_seed[0];

    const Schema = Accounts(&.{.{ .name = "journal", .constraint = .{
        .seeds = &.{ .{ .literal = "journal" }, .{ .arg = "epoch" } },
        .bump = .{ .constant = bump },
        .seeds_program = program_id,
    } }});

    var good = mkData(.{ .id = canonical.address });
    _ = try Schema.parse(&ctxWith(&.{mkAccount(&good)}), .{ .epoch = epoch });

    var wrong = mkData(.{ .id = canonical.address });
    try testing.expectError(Error.SeedsMismatch, Schema.parse(&ctxWith(&.{mkAccount(&wrong)}), .{ .epoch = epoch + 1 }));
}

test "accounts: seeds .arg — a raw []const u8 instruction arg is used directly as seed bytes" {
    const program_id = comptime PublicKey.comptimeFromBase58("11111111111111111111111111111111");
    const name: []const u8 = "alice";
    const derived = try pda.find(.{ "profile", name }, program_id);

    var d = mkData(.{ .id = derived.address });
    const Schema = Accounts(&.{.{ .name = "profile", .constraint = .{
        .seeds = &.{ .{ .literal = "profile" }, .{ .arg = "name" } },
        .seeds_program = program_id,
    } }});
    const ctx = ctxWith(&.{mkAccount(&d)});
    const r = try Schema.parse(&ctx, .{ .name = name });
    try testing.expectEqual(derived.bump_seed[0], r.bumps.profile.?);
}

test "accounts: seeds .arg — a fixed [N]u8 instruction arg is copied and matches derivation" {
    const program_id = comptime PublicKey.comptimeFromBase58("11111111111111111111111111111111");
    const key_bytes = [_]u8{0x77} ** 32;
    const derived = try pda.find(.{ "wrapped", &key_bytes }, program_id);

    var d = mkData(.{ .id = derived.address });
    const Schema = Accounts(&.{.{ .name = "state", .constraint = .{
        .seeds = &.{ .{ .literal = "wrapped" }, .{ .arg = "key" } },
        .seeds_program = program_id,
    } }});
    const ctx = ctxWith(&.{mkAccount(&d)});
    const r = try Schema.parse(&ctx, .{ .key = key_bytes });
    try testing.expectEqual(derived.bump_seed[0], r.bumps.state.?);
}

test "accounts: seeds .arg — an arg-only seed at field index 0 needs no earlier-declared account (ordering)" {
    // Unlike `.account`, `.arg` seeds reference the instruction Args, not a
    // sibling schema field — `validateOrdering` must NOT require anything
    // "earlier" for them. A single-field schema whose ONLY field uses an
    // `.arg` seed compiling and parsing successfully is the proof: if
    // `validateOrdering` mis-treated `.arg` like `.account`, this schema
    // would be a @compileError (no field is "earlier" than index 0).
    const program_id = comptime PublicKey.comptimeFromBase58("11111111111111111111111111111111");
    var epoch_bytes: [8]u8 = undefined;
    std.mem.writeInt(u64, &epoch_bytes, 1, .little);
    const derived = try pda.find(.{ "solo", &epoch_bytes }, program_id);
    var d = mkData(.{ .id = derived.address });
    const Schema = Accounts(&.{.{ .name = "state", .constraint = .{
        .seeds = &.{ .{ .literal = "solo" }, .{ .arg = "epoch" } },
        .seeds_program = program_id,
    } }});
    _ = try Schema.parse(&ctxWith(&.{mkAccount(&d)}), .{ .epoch = @as(u64, 1) });
}

// Anchors the ACTUAL derivation `zprofile`'s `initialize_journal` uses
// post-migration (Phase F acceptance proof — see PHASE-F-PROGRESS.log and
// `/home/davidb/zprofile/src/main.zig`): `["journal", epoch_le_bytes]`
// under the real `ZprofiLe...` program id, now expressed as an ENFORCED
// `seeds` constraint instead of a hand-rolled `pda.deriveAndVerify` call.
test "accounts: seeds .arg — zprofile journal-PDA scheme is reproducible through the DSL" {
    const program_id = comptime PublicKey.comptimeFromBase58("ZprofiLe11111111111111111111111111111111111");
    const epoch: u64 = 12345;
    var epoch_bytes: [8]u8 = undefined;
    std.mem.writeInt(u64, &epoch_bytes, epoch, .little);
    const derived = try pda.find(.{ "journal", &epoch_bytes }, program_id);

    var d = mkData(.{ .id = derived.address });
    const Schema = Accounts(&.{.{ .name = "journal", .constraint = .{
        .seeds = &.{ .{ .literal = "journal" }, .{ .arg = "epoch" } },
        .seeds_program = program_id,
    } }});
    const r = try Schema.parse(&ctxWith(&.{mkAccount(&d)}), .{ .epoch = epoch });
    try testing.expectEqual(derived.bump_seed[0], r.bumps.journal.?);
}
