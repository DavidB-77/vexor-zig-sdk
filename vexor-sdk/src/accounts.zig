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

/// Compiler-version-selected struct reification (0.15.2 `@Type` vs 0.16
/// `@Struct`). `vexor-sdk/build.zig` wires the correct file to this name.
const reify = @import("account_reify");

/// Errors surfaced by generated validators. Each maps to a distinct exploit
/// class so a failing program logs precisely which invariant was violated.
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
};

/// One PDA seed element, for declaring how an account's address is derived.
/// Mirrors the Anchor-0.30 IDL `pda.seeds` node kinds (`const` / `account`).
pub const Seed = union(enum) {
    /// A constant byte string (e.g. the literal `"counter"`).
    literal: []const u8,
    /// The 32-byte key of another account in the SAME schema, referenced by
    /// its schema field name (e.g. `"authority"`).
    account: []const u8,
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
    /// derived from. Phase C: comptime METADATA only — `parse` does NOT enforce
    /// it (zero runtime code; the runtime substitution guard remains the
    /// handler's `pda.deriveAndVerify` call). It is the single source `idl.zig`
    /// walks to emit the IDL's `pda.seeds` nodes, so clients can auto-derive
    /// the address. Phase D (per the framework study) turns this into an
    /// enforced `seeds`+`bump` constraint that subsumes `deriveAndVerify`.
    pda_seeds: ?[]const Seed = null,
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
pub fn Accounts(comptime schema: []const Field) type {
    // Reify the bound struct at comptime: one `Account` field per schema entry.
    // The reification builtin differs between Zig 0.15.2 (`@Type`, host tests)
    // and the 0.16 solana-zig fork (`@Struct`, on-chain build); the version-
    // specific spelling lives behind the `account_reify` module.
    comptime var names: [schema.len][:0]const u8 = undefined;
    inline for (schema, 0..) |f, i| names[i] = f.name;
    const Self = reify.Reify(&names, Account);

    return struct {
        pub const Bound = Self;

        /// The comptime schema this validator was generated from, retained so
        /// out-of-band tooling (notably `idl.zig`) can walk the exact account
        /// names + constraints the runtime enforces — making the generated
        /// validator the single source of truth for the emitted IDL. This is a
        /// comptime-only declaration: it is never referenced at runtime and is
        /// stripped from the on-chain object, so it adds zero CU.
        pub const account_schema = schema;

        /// Positionally bind `ctx.accounts[0..N]` to the schema fields and run
        /// every comptime-selected constraint. Returns the typed struct on
        /// success, or the first `Error` encountered.
        pub fn parse(ctx: *const Context) Error!Self {
            if (ctx.num_accounts < schema.len) return Error.NotEnoughAccountKeys;
            var bound: Self = undefined;
            inline for (schema, 0..) |f, i| {
                const acc = ctx.accounts[i];
                try validate(f.constraint, acc);
                @field(bound, f.name) = acc;
            }
            return bound;
        }

        /// Validate a single account against a constraint. All branches are
        /// `comptime`-gated on whether the constraint field is set, so unused
        /// checks compile to nothing.
        fn validate(comptime c: Constraint, acc: Account) Error!void {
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
    const bound = try Schema.parse(&ctx);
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
    try testing.expectError(Error.MissingRequiredSignature, Schema.parse(&ctx));
}

// --- is_writable -----------------------------------------------------------

test "accounts: is_writable POSITIVE — a writable account passes" {
    var d = mkData(.{ .id = PublicKey.from(.{2} ** 32), .is_writable = 1 });
    const Schema = Accounts(&.{.{ .name = "state", .constraint = .{ .is_writable = true } }});
    const ctx = ctxWith(&.{mkAccount(&d)});
    const bound = try Schema.parse(&ctx);
    try testing.expect(bound.state.isWritable());
}

test "accounts: is_writable NEGATIVE — a read-only account is rejected" {
    var d = mkData(.{ .id = PublicKey.from(.{2} ** 32), .is_writable = 0 });
    const Schema = Accounts(&.{.{ .name = "state", .constraint = .{ .is_writable = true } }});
    const ctx = ctxWith(&.{mkAccount(&d)});
    try testing.expectError(Error.AccountNotWritable, Schema.parse(&ctx));
}

// --- executable ------------------------------------------------------------

test "accounts: executable POSITIVE — required true and false both pass" {
    var prog = mkData(.{ .id = PublicKey.from(.{3} ** 32), .is_executable = 1 });
    const NeedsExec = Accounts(&.{.{ .name = "program", .constraint = .{ .executable = true } }});
    const ctx_exec = ctxWith(&.{mkAccount(&prog)});
    _ = try NeedsExec.parse(&ctx_exec);

    var plain = mkData(.{ .id = PublicKey.from(.{4} ** 32), .is_executable = 0 });
    const NeedsData = Accounts(&.{.{ .name = "data", .constraint = .{ .executable = false } }});
    const ctx_data = ctxWith(&.{mkAccount(&plain)});
    _ = try NeedsData.parse(&ctx_data);
}

test "accounts: executable NEGATIVE — flag mismatch is rejected (both directions)" {
    var plain = mkData(.{ .id = PublicKey.from(.{4} ** 32), .is_executable = 0 });
    const NeedsExec = Accounts(&.{.{ .name = "program", .constraint = .{ .executable = true } }});
    try testing.expectError(Error.InvalidAccountExecutableFlag, NeedsExec.parse(&ctxWith(&.{mkAccount(&plain)})));

    var prog = mkData(.{ .id = PublicKey.from(.{3} ** 32), .is_executable = 1 });
    const NeedsData = Accounts(&.{.{ .name = "data", .constraint = .{ .executable = false } }});
    try testing.expectError(Error.InvalidAccountExecutableFlag, NeedsData.parse(&ctxWith(&.{mkAccount(&prog)})));
}

// --- owner -----------------------------------------------------------------

test "accounts: owner POSITIVE — matching owner passes" {
    const prog = comptime PublicKey.from(.{7} ** 32);
    var d = mkData(.{ .id = PublicKey.from(.{2} ** 32), .owner = prog });
    const Schema = Accounts(&.{.{ .name = "state", .constraint = .{ .owner = prog } }});
    const ctx = ctxWith(&.{mkAccount(&d)});
    const bound = try Schema.parse(&ctx);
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
    try testing.expectError(Error.InvalidAccountOwner, Schema.parse(&ctx));
}

// --- address ---------------------------------------------------------------

test "accounts: address POSITIVE — matching address passes" {
    const expected = comptime PublicKey.from(.{3} ** 32);
    var d = mkData(.{ .id = expected });
    const Schema = Accounts(&.{.{ .name = "config", .constraint = .{ .address = expected } }});
    const ctx = ctxWith(&.{mkAccount(&d)});
    const bound = try Schema.parse(&ctx);
    try testing.expect(bound.config.id().equals(expected));
}

test "accounts: address NEGATIVE — substitution is rejected" {
    const expected = comptime PublicKey.from(.{3} ** 32);
    var data = mkData(.{ .id = PublicKey.from(.{4} ** 32) }); // wrong key
    const Schema = Accounts(&.{
        .{ .name = "config", .constraint = .{ .address = expected } },
    });
    const ctx = ctxWith(&.{mkAccount(&data)});
    try testing.expectError(Error.InvalidAccountAddress, Schema.parse(&ctx));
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
    _ = try Schema.parse(&ctx);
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
    try testing.expectError(Error.AccountDiscriminatorMismatch, Schema.parse(&ctx));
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
    try testing.expectError(Error.AccountDiscriminatorMismatch, Schema.parse(&ctx));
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
    _ = try Schema.parse(&ctx);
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
    try testing.expectError(Error.InvalidAccountOwner, Schema.parse(&ctx));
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
    const bound = try Schema.parse(&ctx);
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
    try testing.expectError(Error.InvalidAccountOwner, Schema.parse(&ctx));
}

// --- zero-validation guarantee (unconstrained account) ---------------------

test "accounts: unconstrained account emits NO validation (behavioral proof)" {
    // A maximally "hostile" account: not a signer, not writable, zero owner, an
    // arbitrary address, no data. With an EMPTY constraint it must still parse —
    // proving the comptime generator emitted no branches for this field.
    var hostile = mkData(.{ .id = PublicKey.from(.{0xEE} ** 32), .is_signer = 0, .is_writable = 0 });
    const Schema = Accounts(&.{.{ .name = "anything", .constraint = .{} }});
    const ctx = ctxWith(&.{mkAccount(&hostile)});
    const bound = try Schema.parse(&ctx);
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
    _ = try Schema.parse(&ctx);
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
    _ = try Schema.parse(&ctx);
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
    try testing.expectError(Error.NotEnoughAccountKeys, Schema.parse(&ctx));
}

test "accounts: exactly-enough and surplus accounts both bind the first N" {
    const Schema = Accounts(&.{.{ .name = "a", .constraint = .{} }});
    var a = mkData(.{ .id = PublicKey.from(.{1} ** 32) });
    var extra = mkData(.{ .id = PublicKey.from(.{2} ** 32) });
    // Exactly one required, one provided.
    _ = try Schema.parse(&ctxWith(&.{mkAccount(&a)}));
    // Surplus accounts are ignored; only account[0] is bound.
    const bound = try Schema.parse(&ctxWith(&.{ mkAccount(&a), mkAccount(&extra) }));
    try testing.expect(bound.a.id().equals(PublicKey.from(.{1} ** 32)));
}
