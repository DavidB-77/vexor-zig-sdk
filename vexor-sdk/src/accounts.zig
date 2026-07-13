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
    // Reify the bound struct at comptime: one `Account` field per schema
    // entry. Uses Zig 0.16's `@Struct(layout, backing, names, types, attrs)`.
    comptime var names: [schema.len][]const u8 = undefined;
    comptime var types: [schema.len]type = undefined;
    inline for (schema, 0..) |f, i| {
        names[i] = f.name;
        types[i] = Account;
    }
    const attrs = [_]std.builtin.Type.StructField.Attributes{.{}} ** schema.len;
    const Self = @Struct(.auto, null, &names, &types, &attrs);

    return struct {
        pub const Bound = Self;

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
// Tests: these run on the host (is_bpf_program == false), building Contexts by
// hand so no raw sBPF input-region is needed.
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

test "accounts: signer + owner constraints accept a valid account" {
    const prog = comptime PublicKey.from(.{7} ** 32);
    var authority_data = mkData(.{ .id = PublicKey.from(.{1} ** 32), .is_signer = 1, .is_writable = 1 });
    var state_data = mkData(.{ .id = PublicKey.from(.{2} ** 32), .owner = prog, .is_writable = 1 });

    const Schema = Accounts(&.{
        .{ .name = "authority", .constraint = .{ .is_signer = true, .is_writable = true } },
        .{ .name = "state", .constraint = .{ .is_writable = true, .owner = prog } },
    });

    const ctx = ctxWith(&.{ mkAccount(&authority_data), mkAccount(&state_data) });
    const bound = try Schema.parse(&ctx);
    try testing.expect(bound.authority.isSigner());
    try testing.expect(bound.state.ownerId().equals(prog));
}

// THE HEADLINE SAFETY TEST: a required-signer account passed WITHOUT its
// signature is rejected at validation time. This is the "missing signer check"
// exploit — the single most common Solana vulnerability — caught by the
// comptime-generated validator instead of silently executing.
test "accounts: missing signer is rejected" {
    var authority_data = mkData(.{ .id = PublicKey.from(.{1} ** 32), .is_signer = 0 }); // NOT signed
    const Schema = Accounts(&.{
        .{ .name = "authority", .constraint = .{ .is_signer = true } },
    });
    const ctx = ctxWith(&.{mkAccount(&authority_data)});
    try testing.expectError(Error.MissingRequiredSignature, Schema.parse(&ctx));
}

test "accounts: owner confusion is rejected" {
    const expected_owner = comptime PublicKey.from(.{7} ** 32);
    const wrong_owner = PublicKey.from(.{9} ** 32);
    var state_data = mkData(.{ .id = PublicKey.from(.{2} ** 32), .owner = wrong_owner });
    const Schema = Accounts(&.{
        .{ .name = "state", .constraint = .{ .owner = expected_owner } },
    });
    const ctx = ctxWith(&.{mkAccount(&state_data)});
    try testing.expectError(Error.InvalidAccountOwner, Schema.parse(&ctx));
}

test "accounts: address substitution is rejected" {
    const expected = comptime PublicKey.from(.{3} ** 32);
    var data = mkData(.{ .id = PublicKey.from(.{4} ** 32) }); // wrong key
    const Schema = Accounts(&.{
        .{ .name = "config", .constraint = .{ .address = expected } },
    });
    const ctx = ctxWith(&.{mkAccount(&data)});
    try testing.expectError(Error.InvalidAccountAddress, Schema.parse(&ctx));
}

test "accounts: too few accounts is rejected" {
    const Schema = Accounts(&.{
        .{ .name = "a", .constraint = .{} },
        .{ .name = "b", .constraint = .{} },
    });
    var data = mkData(.{ .id = PublicKey.from(.{1} ** 32) });
    const ctx = ctxWith(&.{mkAccount(&data)});
    try testing.expectError(Error.NotEnoughAccountKeys, Schema.parse(&ctx));
}
