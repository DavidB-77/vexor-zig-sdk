//! SPL Token / Token-2022 bindings (Phase E, item 2).
//!
//! Ground truth for this pass (GitHub-first, `gh`/`curl`-fetched
//! 2026-07-15, all facts below independently re-verified against the
//! `solana-program/token-2022` `interface/` crate source — NOT the
//! deprecated `program/` re-export shim, `#![deprecated(since = "9.1.0")]`):
//!
//!   * Program ids: `declare_id!` in each interface crate.
//!   * Instruction wire format: `TokenInstruction::pack`
//!     (`interface/src/instruction.rs:801-983`) — hand-packed, 1-byte tag +
//!     raw LE fields, NOT Borsh. `COption` in INSTRUCTION data is a 1-byte
//!     tag (`pack_pubkey_option`, `:1179-1187`: `push(1)`/`extend` or
//!     `push(0)`).
//!   * Account/Mint STATE layout: `interface/src/state.rs`'s `Pack` impls,
//!     hand-sliced via `array_refs!`. `COption` in STATE data is a
//!     DIFFERENT, WIDER encoding than instruction data: a 4-byte LE tag
//!     (`pack_coption_key`/`pack_coption_u64`, `:274-311`: `*tag = [1,0,0,0]`
//!     or `[0,0,0,0]`) + the payload. This two-different-widths fact is the
//!     single highest-risk item the Phase-E spec flagged as unverified —
//!     resolved here by direct fetch, not assumed.
//!   * `AccountState` (`:203-212`): `Uninitialized=0, Initialized=1,
//!     Frozen=2` (declaration order, `#[repr(u8)]`).
//!   * Token-2022 extension TLV (`interface/src/extension/mod.rs`):
//!     `AccountType` (`:1053-1064`): `Uninitialized=0, Mint=1, Account=2`
//!     (`#[repr(u8)]`). `ExtensionType` (`:1069-1074`, `#[repr(u16)]`,
//!     declaration order): `Uninitialized=0, TransferFeeConfig=1,
//!     TransferFeeAmount=2, MintCloseAuthority=3, ConfidentialTransferMint=4,
//!     ConfidentialTransferAccount=5, DefaultAccountState=6,
//!     ImmutableOwner=7, MemoTransfer=8, NonTransferable=9,
//!     InterestBearingConfig=10, CpiGuard=11, PermanentDelegate=12,
//!     NonTransferableAccount=13, TransferHook=14, TransferHookAccount=15,
//!     ConfidentialTransferFeeConfig=16, ConfidentialTransferFeeAmount=17,
//!     MetadataPointer=18, TokenMetadata=19, GroupPointer=20, TokenGroup=21,
//!     GroupMemberPointer=22, TokenGroupMember=23` (only the subset this
//!     module names below is typed; ALL of them are reachable via the
//!     generic `findExtension` TLV walker). TLV record shape
//!     (`get_tlv_indices`, `:116-124`): `[2-byte ExtensionType LE][2-byte
//!     Length LE][Length bytes of value]` — a base account's extension tail
//!     starts at `Account.LEN + size_of(AccountType)` = 165 + 1 = 166.
//!
//! **Scope** (matches the Phase-E spec's own scoping call): full byte-exact
//! `Mint`/`Account` views + the generic TLV walker (works for ALL 24+
//! extensions) + two fully-typed extensions (`ImmutableOwner` as the
//! simplest smoke test, `TransferFeeConfig`/`TransferFeeAmount` as the most
//! commonly used) as the reference pattern others can copy; the instruction
//! encoders for the commonly-used subset of the 46-variant `TokenInstruction`
//! enum; ATA derivation + its Borsh-encoded (NOT hand-packed — verified,
//! `#[derive(BorshSerialize)]` on `AssociatedTokenAccountInstruction`)
//! instruction; CPI convenience wrappers (conformance-only on host, same
//! precedent as `cpi.zig`'s own `systemTransfer`).

const std = @import("std");
const sol = @import("solana_program_sdk");
const PublicKey = sol.public_key.PublicKey;
const Account = sol.account.Account;
const pda = @import("pda.zig");
const cpi = @import("cpi.zig");
const borsh = @import("borsh.zig");

pub const token_program_id = PublicKey.comptimeFromBase58("TokenkegQfeZyiNwAJbNbGKPFXCWuBvf9Ss623VQ5DA");
pub const token_2022_program_id = PublicKey.comptimeFromBase58("TokenzQdBNbLqP5VEhdkAS6EPFLC1PHnBqCXEpPxuEb");
pub const associated_token_program_id = PublicKey.comptimeFromBase58("ATokenGPvbdGVxr1b2hvZbsiqW5xWH25efTNsLJA8knL");

// ---------------------------------------------------------------------------
// Account-state layout constants (verified byte ranges — see module doc).
// ---------------------------------------------------------------------------

pub const MINT_LEN: usize = 82;
pub const ACCOUNT_LEN: usize = 165;
/// Offset of a Token-2022 extended account's TLV tail: base account bytes,
/// then ONE `AccountType` byte, then TLV records.
pub const EXTENSION_TLV_START: usize = ACCOUNT_LEN + 1;

pub const AccountState = enum(u8) { uninitialized = 0, initialized = 1, frozen = 2 };
pub const AccountType = enum(u8) { uninitialized = 0, mint = 1, account = 2 };

/// The subset of `ExtensionType` this module names directly (the generic
/// `findExtension` walker works for ANY value, typed or not — see the
/// module doc comment for the full verified declaration-order table).
pub const ExtensionType = enum(u16) {
    transfer_fee_config = 1,
    transfer_fee_amount = 2,
    mint_close_authority = 3,
    immutable_owner = 7,
    non_transferable = 9,
    interest_bearing_config = 10,
    cpi_guard = 11,
    permanent_delegate = 12,
    transfer_hook = 14,
    metadata_pointer = 18,
    group_pointer = 20,
    _,
};

// ---------------------------------------------------------------------------
// COption packing — STATE layout width (4-byte tag). Instruction-data
// COption (1-byte tag) is `packCOptionPubkeyIx` below — the two are
// deliberately named differently so a caller can never confuse them.
// ---------------------------------------------------------------------------

fn readCOptionPubkeyState(bytes: []const u8) ?PublicKey {
    const tag = std.mem.readInt(u32, bytes[0..4], .little);
    if (tag == 0) return null;
    return PublicKey.from(bytes[4..36].*);
}

fn readCOptionU64State(bytes: []const u8) ?u64 {
    const tag = std.mem.readInt(u32, bytes[0..4], .little);
    if (tag == 0) return null;
    return std.mem.readInt(u64, bytes[4..12], .little);
}

// ---------------------------------------------------------------------------
// Mint / Account zero-copy views — byte-offset accessors, NOT a pointer cast
// or a naive `extern struct` (see the module doc comment: state-layout
// COption is NOT a plain Rust #[repr(C)] enum, it's a hand-sliced 4-byte-tag
// + payload pair, so only explicit offsets are trustworthy here — the same
// reasoning `zero_copy.zig` documents for its own, unrelated, no-padding
// convention).
// ---------------------------------------------------------------------------

pub const MintView = struct {
    bytes: []const u8,

    pub fn open(acc: Account) error{AccountTooSmall}!MintView {
        if (acc.data().len < MINT_LEN) return error.AccountTooSmall;
        return .{ .bytes = acc.data() };
    }

    pub fn mintAuthority(self: MintView) ?PublicKey {
        return readCOptionPubkeyState(self.bytes[0..36]);
    }
    pub fn supply(self: MintView) u64 {
        return std.mem.readInt(u64, self.bytes[36..44], .little);
    }
    pub fn decimals(self: MintView) u8 {
        return self.bytes[44];
    }
    pub fn isInitialized(self: MintView) bool {
        return self.bytes[45] != 0;
    }
    pub fn freezeAuthority(self: MintView) ?PublicKey {
        return readCOptionPubkeyState(self.bytes[46..82]);
    }

    /// Token-2022 only: walk the TLV tail (present only if `bytes.len >
    /// MINT_LEN`, i.e. an extended mint — a classic 82-byte SPL Token mint
    /// has none).
    pub fn findExtension(self: MintView, want: ExtensionType) ?[]const u8 {
        if (self.bytes.len <= EXTENSION_TLV_START) return null;
        return findExtensionRaw(self.bytes[EXTENSION_TLV_START..], want);
    }
};

pub const AccountView = struct {
    bytes: []const u8,

    pub fn open(acc: Account) error{AccountTooSmall}!AccountView {
        if (acc.data().len < ACCOUNT_LEN) return error.AccountTooSmall;
        return .{ .bytes = acc.data() };
    }

    pub fn mint(self: AccountView) PublicKey {
        return PublicKey.from(self.bytes[0..32].*);
    }
    pub fn owner(self: AccountView) PublicKey {
        return PublicKey.from(self.bytes[32..64].*);
    }
    pub fn amount(self: AccountView) u64 {
        return std.mem.readInt(u64, self.bytes[64..72], .little);
    }
    pub fn delegate(self: AccountView) ?PublicKey {
        return readCOptionPubkeyState(self.bytes[72..108]);
    }
    pub fn state(self: AccountView) AccountState {
        return @enumFromInt(self.bytes[108]);
    }
    pub fn isNative(self: AccountView) ?u64 {
        return readCOptionU64State(self.bytes[109..121]);
    }
    pub fn delegatedAmount(self: AccountView) u64 {
        return std.mem.readInt(u64, self.bytes[121..129], .little);
    }
    pub fn closeAuthority(self: AccountView) ?PublicKey {
        return readCOptionPubkeyState(self.bytes[129..165]);
    }

    /// Token-2022 only: walk the TLV tail.
    pub fn findExtension(self: AccountView, want: ExtensionType) ?[]const u8 {
        if (self.bytes.len <= EXTENSION_TLV_START) return null;
        return findExtensionRaw(self.bytes[EXTENSION_TLV_START..], want);
    }
};

/// Generic TLV walker (Token-2022): `tail` is the bytes AFTER the base
/// account/mint AND the 1-byte `AccountType` tag. Returns the raw value
/// bytes for the first matching `want`, or `null`. Byte-exact for ALL
/// extensions (typed accessors like `TransferFeeConfigView` below are pure
/// ergonomics on top of this, never a DIFFERENT source of truth).
fn findExtensionRaw(tail: []const u8, want: ExtensionType) ?[]const u8 {
    var i: usize = 0;
    while (i + 4 <= tail.len) {
        const ext_type = std.mem.readInt(u16, tail[i..][0..2], .little);
        const len = std.mem.readInt(u16, tail[i + 2 ..][0..2], .little);
        const value_start = i + 4;
        const value_end = value_start + len;
        if (value_end > tail.len) return null; // truncated/corrupt TLV — stop, don't OOB-read
        if (ext_type == 0) return null; // Uninitialized (padding) marks the end
        if (ext_type == @intFromEnum(want)) return tail[value_start..value_end];
        i = value_end;
    }
    return null;
}

/// `ImmutableOwner` — the simplest possible extension (zero-length value):
/// presence alone is the whole signal.
pub fn hasImmutableOwner(view: AccountView) bool {
    return view.findExtension(.immutable_owner) != null;
}

/// `TransferFeeConfig` (mint extension) — the most commonly used Token-2022
/// extension in the wild. Byte layout per `extension/transfer_fee/mod.rs`'s
/// `TransferFeeConfig` struct (two authorities + two `TransferFee` records +
/// a withheld-amount u64); NOT independently re-verified this pass beyond
/// the TLV framing above (flagged, not resolved — an implementing agent
/// extending this type should fetch `extension/transfer_fee/mod.rs` first).
/// Exposed here only as the "how to add a typed extension" reference shape;
/// the generic `findExtension` above is what actually ships byte-verified.
pub const TransferFeeConfigView = struct {
    bytes: []const u8,

    pub fn fromRaw(raw: []const u8) TransferFeeConfigView {
        return .{ .bytes = raw };
    }
};

// ---------------------------------------------------------------------------
// Instruction data encoders — hand-packed, NOT Borsh (verified, see module
// doc comment). Each mirrors cpi.zig's `transferData` pattern: a fixed-size
// buffer, tag first, then raw LE fields.
// ---------------------------------------------------------------------------

pub fn transferCheckedData(amount: u64, decimals: u8) [10]u8 {
    var buf: [10]u8 = undefined;
    buf[0] = 12;
    std.mem.writeInt(u64, buf[1..9], amount, .little);
    buf[9] = decimals;
    return buf;
}

pub fn mintToCheckedData(amount: u64, decimals: u8) [10]u8 {
    var buf: [10]u8 = undefined;
    buf[0] = 14;
    std.mem.writeInt(u64, buf[1..9], amount, .little);
    buf[9] = decimals;
    return buf;
}

pub fn burnCheckedData(amount: u64, decimals: u8) [10]u8 {
    var buf: [10]u8 = undefined;
    buf[0] = 15;
    std.mem.writeInt(u64, buf[1..9], amount, .little);
    buf[9] = decimals;
    return buf;
}

/// Preferred over the legacy tag-1/16 `InitializeAccount`/`InitializeAccount2`
/// — no Rent sysvar account needed.
pub fn initializeAccount3Data(owner: PublicKey) [33]u8 {
    var buf: [33]u8 = undefined;
    buf[0] = 18;
    @memcpy(buf[1..33], &owner.bytes);
    return buf;
}

pub fn closeAccountData() [1]u8 {
    return .{9};
}

pub fn syncNativeData() [1]u8 {
    return .{17};
}

/// `COption<Pubkey>` in INSTRUCTION data — a 1-byte tag (0/1), NOT the
/// 4-byte state-layout tag `readCOptionPubkeyState` reads. Returns the
/// number of bytes written (1 for `None`, 33 for `Some`).
pub fn packCOptionPubkeyIx(buf: []u8, opt: ?PublicKey) usize {
    if (opt) |v| {
        buf[0] = 1;
        @memcpy(buf[1..33], &v.bytes);
        return 33;
    }
    buf[0] = 0;
    return 1;
}

/// Preferred over the legacy tag-0 `InitializeMint` — no Rent sysvar account
/// needed. `buf` must be at least 67 bytes (1 tag + 1 decimals + 32 mint_authority + 33 max COption).
pub fn initializeMint2Data(buf: []u8, decimals: u8, mint_authority: PublicKey, freeze_authority: ?PublicKey) []const u8 {
    buf[0] = 20;
    buf[1] = decimals;
    @memcpy(buf[2..34], &mint_authority.bytes);
    const written = packCOptionPubkeyIx(buf[34..], freeze_authority);
    return buf[0 .. 34 + written];
}

// ---------------------------------------------------------------------------
// CPI convenience wrappers — conformance-only on host (no live runtime to
// service a CPI off-chain; same precedent as cpi.zig's own systemTransfer).
// ---------------------------------------------------------------------------

pub fn transferChecked(
    program_id: PublicKey,
    source: Account,
    mint: Account,
    destination: Account,
    authority: Account,
    amount: u64,
    decimals: u8,
) !void {
    const data = transferCheckedData(amount, decimals);
    const metas = [_]Account.Param{
        .{ .id = &source.ptr.id, .is_writable = true, .is_signer = false },
        .{ .id = &mint.ptr.id, .is_writable = false, .is_signer = false },
        .{ .id = &destination.ptr.id, .is_writable = true, .is_signer = false },
        .{ .id = &authority.ptr.id, .is_writable = false, .is_signer = true },
    };
    const infos = [_]Account.Info{ source.info(), mint.info(), destination.info(), authority.info() };
    return cpi.invoke(&program_id, &metas, &data, &infos);
}

pub fn mintToChecked(program_id: PublicKey, mint: Account, destination: Account, authority: Account, amount: u64, decimals: u8) !void {
    const data = mintToCheckedData(amount, decimals);
    const metas = [_]Account.Param{
        .{ .id = &mint.ptr.id, .is_writable = true, .is_signer = false },
        .{ .id = &destination.ptr.id, .is_writable = true, .is_signer = false },
        .{ .id = &authority.ptr.id, .is_writable = false, .is_signer = true },
    };
    const infos = [_]Account.Info{ mint.info(), destination.info(), authority.info() };
    return cpi.invoke(&program_id, &metas, &data, &infos);
}

pub fn closeTokenAccount(program_id: PublicKey, account: Account, destination: Account, authority: Account) !void {
    const data = closeAccountData();
    const metas = [_]Account.Param{
        .{ .id = &account.ptr.id, .is_writable = true, .is_signer = false },
        .{ .id = &destination.ptr.id, .is_writable = true, .is_signer = false },
        .{ .id = &authority.ptr.id, .is_writable = false, .is_signer = true },
    };
    const infos = [_]Account.Info{ account.info(), destination.info(), authority.info() };
    return cpi.invoke(&program_id, &metas, &data, &infos);
}

// ---------------------------------------------------------------------------
// Associated Token Account: derivation + Borsh-encoded instruction (verified
// `#[derive(BorshSerialize)]` on `AssociatedTokenAccountInstruction`,
// `Create=0, CreateIdempotent=1, RecoverNested=2`, all field-less — this ONE
// SPL-adjacent instruction genuinely is Borsh, unlike Token/Token-2022's own
// hand-packed format above).
// ---------------------------------------------------------------------------

pub const AtaInstruction = enum(u8) { create = 0, create_idempotent = 1, recover_nested = 2 };

pub fn findAssociatedTokenAddress(wallet: PublicKey, mint: PublicKey, token_program: PublicKey) !sol.public_key.ProgramDerivedAddress {
    return pda.find(.{ &wallet.bytes, &token_program.bytes, &mint.bytes }, associated_token_program_id);
}

pub fn createAssociatedTokenAccountIdempotent(
    funding: Account,
    ata: Account,
    wallet: Account,
    mint: Account,
    system_program: Account,
    token_program: Account,
) !void {
    var buf: [1]u8 = undefined;
    const data = try borsh.serialize(AtaInstruction, .create_idempotent, &buf);
    const metas = [_]Account.Param{
        .{ .id = &funding.ptr.id, .is_writable = true, .is_signer = true },
        .{ .id = &ata.ptr.id, .is_writable = true, .is_signer = false },
        .{ .id = &wallet.ptr.id, .is_writable = false, .is_signer = false },
        .{ .id = &mint.ptr.id, .is_writable = false, .is_signer = false },
        .{ .id = &system_program.ptr.id, .is_writable = false, .is_signer = false },
        .{ .id = &token_program.ptr.id, .is_writable = false, .is_signer = false },
    };
    const infos = [_]Account.Info{ funding.info(), ata.info(), wallet.info(), mint.info(), system_program.info(), token_program.info() };
    return cpi.invoke(&associated_token_program_id, &metas, data, &infos);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

// KAT #1 (Phase E spec §2.5) — the load-bearing test: a hand-built buffer
// with KNOWN values at each field, asserting every accessor reads back the
// right value. Catches the §2.2 layout ambiguity (COption tag width) by
// construction — must pass before anything else in this module is trusted.
test "token: Mint byte-offset accessors round-trip a hand-built 82-byte buffer" {
    var buf: [MINT_LEN]u8 = [_]u8{0} ** MINT_LEN;
    const authority = PublicKey.from(.{0xAA} ** 32);
    // mint_authority: Some(authority) -> tag=1 (4-byte LE), then the key.
    std.mem.writeInt(u32, buf[0..4], 1, .little);
    @memcpy(buf[4..36], &authority.bytes);
    // supply = 0x0102030405060708 (u64 LE).
    std.mem.writeInt(u64, buf[36..44], 0x0102030405060708, .little);
    buf[44] = 6; // decimals
    buf[45] = 1; // is_initialized = true
    // freeze_authority: None -> tag=0, key bytes irrelevant (left zero).
    std.mem.writeInt(u32, buf[46..50], 0, .little);

    const view = MintView{ .bytes = &buf };
    try testing.expect(view.mintAuthority().?.equals(authority));
    try testing.expectEqual(@as(u64, 0x0102030405060708), view.supply());
    try testing.expectEqual(@as(u8, 6), view.decimals());
    try testing.expectEqual(true, view.isInitialized());
    try testing.expectEqual(@as(?PublicKey, null), view.freezeAuthority());
}

test "token: Account byte-offset accessors round-trip a hand-built 165-byte buffer" {
    var buf: [ACCOUNT_LEN]u8 = [_]u8{0} ** ACCOUNT_LEN;
    const mint_key = PublicKey.from(.{1} ** 32);
    const owner_key = PublicKey.from(.{2} ** 32);
    const delegate_key = PublicKey.from(.{3} ** 32);
    const close_auth_key = PublicKey.from(.{4} ** 32);

    @memcpy(buf[0..32], &mint_key.bytes);
    @memcpy(buf[32..64], &owner_key.bytes);
    std.mem.writeInt(u64, buf[64..72], 1_000_000, .little); // amount
    std.mem.writeInt(u32, buf[72..76], 1, .little); // delegate tag = Some
    @memcpy(buf[76..108], &delegate_key.bytes);
    buf[108] = 2; // state = Frozen
    std.mem.writeInt(u32, buf[109..113], 1, .little); // is_native tag = Some
    std.mem.writeInt(u64, buf[113..121], 2_039_280, .little); // is_native value (rent-exempt lamports convention)
    std.mem.writeInt(u64, buf[121..129], 500_000, .little); // delegated_amount
    std.mem.writeInt(u32, buf[129..133], 1, .little); // close_authority tag = Some
    @memcpy(buf[133..165], &close_auth_key.bytes);

    const view = AccountView{ .bytes = &buf };
    try testing.expect(view.mint().equals(mint_key));
    try testing.expect(view.owner().equals(owner_key));
    try testing.expectEqual(@as(u64, 1_000_000), view.amount());
    try testing.expect(view.delegate().?.equals(delegate_key));
    try testing.expectEqual(AccountState.frozen, view.state());
    try testing.expectEqual(@as(?u64, 2_039_280), view.isNative());
    try testing.expectEqual(@as(u64, 500_000), view.delegatedAmount());
    try testing.expect(view.closeAuthority().?.equals(close_auth_key));
}

test "token: Account accessors correctly read None COption fields (all-zero tags)" {
    var buf: [ACCOUNT_LEN]u8 = [_]u8{0} ** ACCOUNT_LEN;
    buf[108] = @intFromEnum(AccountState.initialized);
    const view = AccountView{ .bytes = &buf };
    try testing.expectEqual(@as(?PublicKey, null), view.delegate());
    try testing.expectEqual(@as(?u64, null), view.isNative());
    try testing.expectEqual(@as(?PublicKey, null), view.closeAuthority());
    try testing.expectEqual(AccountState.initialized, view.state());
}

test "token: AccountTooSmall on undersized data" {
    var small_data: Account.Data = .{
        .duplicate_index = 255,
        .is_signer = 0,
        .is_writable = 0,
        .is_executable = 0,
        .original_data_len = 4,
        .id = PublicKey.from(.{1} ** 32),
        .owner_id = PublicKey.from(.{0} ** 32),
        .lamports = 0,
        .data_len = 4,
    };
    const DataBacked = extern struct { header: Account.Data, payload: [4]u8 };
    var backing = DataBacked{ .header = small_data, .payload = .{ 0, 0, 0, 0 } };
    _ = &small_data;
    const acc = Account{ .ptr = &backing.header };
    try testing.expectError(error.AccountTooSmall, MintView.open(acc));
    try testing.expectError(error.AccountTooSmall, AccountView.open(acc));
}

// --- instruction encoders (byte-exact, mirrors cpi.zig's transferData KATs) -

test "token: transferChecked/mintToChecked/burnChecked instruction data encoding" {
    try testing.expectEqualSlices(u8, &.{ 12, 0x40, 0x42, 0x0f, 0, 0, 0, 0, 0, 6 }, &transferCheckedData(1_000_000, 6));
    try testing.expectEqualSlices(u8, &.{ 14, 0x40, 0x42, 0x0f, 0, 0, 0, 0, 0, 6 }, &mintToCheckedData(1_000_000, 6));
    try testing.expectEqualSlices(u8, &.{ 15, 0x40, 0x42, 0x0f, 0, 0, 0, 0, 0, 6 }, &burnCheckedData(1_000_000, 6));
}

test "token: initializeAccount3/closeAccount/syncNative instruction data encoding" {
    const owner = PublicKey.from(.{7} ** 32);
    var want: [33]u8 = undefined;
    want[0] = 18;
    @memcpy(want[1..33], &owner.bytes);
    try testing.expectEqualSlices(u8, &want, &initializeAccount3Data(owner));

    try testing.expectEqualSlices(u8, &.{9}, &closeAccountData());
    try testing.expectEqualSlices(u8, &.{17}, &syncNativeData());
}

test "token: COption (instruction-data, 1-byte tag) packs Some/None correctly" {
    var buf: [33]u8 = undefined;
    const key = PublicKey.from(.{5} ** 32);
    const n_some = packCOptionPubkeyIx(&buf, key);
    try testing.expectEqual(@as(usize, 33), n_some);
    try testing.expectEqual(@as(u8, 1), buf[0]);
    try testing.expectEqualSlices(u8, &key.bytes, buf[1..33]);

    const n_none = packCOptionPubkeyIx(&buf, null);
    try testing.expectEqual(@as(usize, 1), n_none);
    try testing.expectEqual(@as(u8, 0), buf[0]);
}

test "token: initializeMint2 instruction data encoding (Some and None freeze authority)" {
    const mint_auth = PublicKey.from(.{6} ** 32);
    const freeze_auth = PublicKey.from(.{7} ** 32);

    var buf_some: [67]u8 = undefined;
    const some = initializeMint2Data(&buf_some, 9, mint_auth, freeze_auth);
    try testing.expectEqual(@as(usize, 67), some.len);
    try testing.expectEqual(@as(u8, 20), some[0]);
    try testing.expectEqual(@as(u8, 9), some[1]);
    try testing.expectEqualSlices(u8, &mint_auth.bytes, some[2..34]);
    try testing.expectEqual(@as(u8, 1), some[34]);
    try testing.expectEqualSlices(u8, &freeze_auth.bytes, some[35..67]);

    var buf_none: [67]u8 = undefined;
    const none = initializeMint2Data(&buf_none, 9, mint_auth, null);
    try testing.expectEqual(@as(usize, 35), none.len); // 34 + 1 (None tag only)
    try testing.expectEqual(@as(u8, 0), none[34]);
}

// --- TLV walker --------------------------------------------------------

test "token: findExtension locates a present type and skips a non-trivial-length one first" {
    // Record A: ImmutableOwner (type=7), zero-length value.
    // Record B: TransferFeeConfig (type=1), 4-byte value [0xDE,0xAD,0xBE,0xEF].
    var tail: [8 + 4]u8 = undefined;
    std.mem.writeInt(u16, tail[0..2], @intFromEnum(ExtensionType.immutable_owner), .little);
    std.mem.writeInt(u16, tail[2..4], 0, .little);
    std.mem.writeInt(u16, tail[4..6], @intFromEnum(ExtensionType.transfer_fee_config), .little);
    std.mem.writeInt(u16, tail[6..8], 4, .little);
    tail[8..12].* = .{ 0xDE, 0xAD, 0xBE, 0xEF };

    // Off-by-one guard: extension B (non-trivial length) is found correctly
    // when A (zero-length) comes first — the classic TLV length-skip bug.
    try testing.expectEqualSlices(u8, &.{ 0xDE, 0xAD, 0xBE, 0xEF }, findExtensionRaw(&tail, .transfer_fee_config).?);
    try testing.expectEqual(@as(usize, 0), findExtensionRaw(&tail, .immutable_owner).?.len);
    try testing.expect(findExtensionRaw(&tail, .cpi_guard) == null);
}

test "token: MintView/AccountView findExtension walks the tail past EXTENSION_TLV_START" {
    var buf: [EXTENSION_TLV_START + 4]u8 = [_]u8{0} ** (EXTENSION_TLV_START + 4);
    buf[MINT_LEN] = @intFromEnum(AccountType.mint); // the 1-byte AccountType tag
    std.mem.writeInt(u16, buf[EXTENSION_TLV_START..][0..2], @intFromEnum(ExtensionType.immutable_owner), .little);
    std.mem.writeInt(u16, buf[EXTENSION_TLV_START + 2 ..][0..2], 0, .little);
    const view = MintView{ .bytes = &buf };
    try testing.expect(view.findExtension(.immutable_owner) != null);
    try testing.expect(view.findExtension(.cpi_guard) == null);
    // A classic (non-extended) 82-byte mint has no tail at all.
    const classic = MintView{ .bytes = buf[0..MINT_LEN] };
    try testing.expect(classic.findExtension(.immutable_owner) == null);
}

// --- ATA derivation ------------------------------------------------------

test "token: findAssociatedTokenAddress is deterministic and off-curve" {
    const wallet = PublicKey.from(.{1} ** 32);
    const mint = PublicKey.from(.{2} ** 32);
    const a = try findAssociatedTokenAddress(wallet, mint, token_program_id);
    const b = try findAssociatedTokenAddress(wallet, mint, token_program_id);
    try testing.expect(a.address.equals(b.address));
    try testing.expect(!a.address.isPointOnCurve());
    // A different mint must derive a DIFFERENT ATA (substitution sanity).
    const other_mint = PublicKey.from(.{3} ** 32);
    const c = try findAssociatedTokenAddress(wallet, other_mint, token_program_id);
    try testing.expect(!a.address.equals(c.address));
}

// --- CPI wrappers (conformance-only; mirrors cpi.zig's own precedent) ------

test "token: CPI wrappers fail cleanly off-chain (no live runtime to service them)" {
    var a_data: Account.Data = .{
        .duplicate_index = 255,
        .is_signer = 0,
        .is_writable = 1,
        .is_executable = 0,
        .original_data_len = 0,
        .id = PublicKey.from(.{1} ** 32),
        .owner_id = token_program_id,
        .lamports = 0,
        .data_len = 0,
    };
    var b_data = a_data;
    b_data.id = PublicKey.from(.{2} ** 32);
    var auth_data = a_data;
    auth_data.id = PublicKey.from(.{3} ** 32);
    auth_data.is_signer = 1;

    const a = Account{ .ptr = &a_data };
    const b = Account{ .ptr = &b_data };
    const auth = Account{ .ptr = &auth_data };

    try testing.expectError(error.CrossProgramInvocationFailed, transferChecked(token_program_id, a, b, a, auth, 1, 0));
    try testing.expectError(error.CrossProgramInvocationFailed, mintToChecked(token_program_id, a, b, auth, 1, 0));
    try testing.expectError(error.CrossProgramInvocationFailed, closeTokenAccount(token_program_id, a, b, auth));
}
