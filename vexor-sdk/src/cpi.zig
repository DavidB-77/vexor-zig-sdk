//! Typed cross-program-invocation (CPI) helpers.
//!
//! CPI is language-agnostic at the ABI: a Zig program calls a Rust/Anchor/SPL
//! program through the same `sol_invoke_signed_c` contract (an `Instruction` =
//! program id + account metas + data, plus `Account.Info`s and optional signer
//! seeds). The vendored SDK exposes that raw call on `Instruction`; this module
//! wraps it so a call is one typed, checked function instead of hand-assembled
//! parallel arrays — and folds in a `systemTransfer` convenience for the most
//! common CPI (System Program lamport transfer).

const std = @import("std");
const sol = @import("solana_program_sdk");
const Account = sol.account.Account;
const PublicKey = sol.public_key.PublicKey;
const Instruction = sol.instruction.Instruction;

/// The System Program id (`11111111111111111111111111111111`).
pub const system_program_id = PublicKey.comptimeFromBase58("11111111111111111111111111111111");

/// Invoke `program_id` with the given account metas and instruction data.
/// `infos` must contain an `Account.Info` for every account referenced by the
/// callee (order-independent; the runtime matches by key).
pub fn invoke(
    program_id: *const PublicKey,
    metas: []const Account.Param,
    data: []const u8,
    infos: []const Account.Info,
) !void {
    const ix = Instruction.from(.{ .program_id = program_id, .accounts = metas, .data = data });
    return ix.invoke(infos);
}

/// Like `invoke`, but signs for one or more PDAs. `signer_seeds` is the nested
/// `[]const []const []const u8` shape the runtime expects: one seed-set per PDA
/// signer, each a list of seed byte-slices (bump included).
pub fn invokeSigned(
    program_id: *const PublicKey,
    metas: []const Account.Param,
    data: []const u8,
    infos: []const Account.Info,
    signer_seeds: []const []const []const u8,
) !void {
    const ix = Instruction.from(.{ .program_id = program_id, .accounts = metas, .data = data });
    return ix.invokeSigned(infos, signer_seeds);
}

/// System Program `Transfer` instruction data: 4-byte little-endian tag `2`
/// followed by the u64 lamport amount.
fn transferData(lamports: u64) [12]u8 {
    var buf: [12]u8 = undefined;
    std.mem.writeInt(u32, buf[0..4], 2, .little); // SystemInstruction::Transfer
    std.mem.writeInt(u64, buf[4..12], lamports, .little);
    return buf;
}

/// System Program `CreateAccount` instruction data (tag `0`): 4-byte LE tag,
/// then `lamports:u64, space:u64, owner:[32]u8` — same legacy fixed-field
/// packing `transferData` uses (NOT Borsh). Used by `accounts.zig`'s `init`
/// constraint (Phase E, item 1) for a fresh (zero-lamport) target account.
pub fn createAccountData(lamports: u64, space: u64, owner: PublicKey) [52]u8 {
    var buf: [52]u8 = undefined;
    std.mem.writeInt(u32, buf[0..4], 0, .little); // SystemInstruction::CreateAccount
    std.mem.writeInt(u64, buf[4..12], lamports, .little);
    std.mem.writeInt(u64, buf[12..20], space, .little);
    @memcpy(buf[20..52], &owner.bytes);
    return buf;
}

/// System Program `Assign` instruction data (tag `1`): 4-byte LE tag, then
/// `owner:[32]u8`. Used by `init`'s pre-funded-account path (three-CPI
/// Transfer+Allocate+Assign sequence, since `CreateAccount` itself refuses a
/// non-zero-lamport target).
pub fn assignData(owner: PublicKey) [36]u8 {
    var buf: [36]u8 = undefined;
    std.mem.writeInt(u32, buf[0..4], 1, .little); // SystemInstruction::Assign
    @memcpy(buf[4..36], &owner.bytes);
    return buf;
}

/// System Program `Allocate` instruction data (tag `8`): 4-byte LE tag, then
/// `space:u64`. Used by `init`'s pre-funded-account path.
pub fn allocateData(space: u64) [12]u8 {
    var buf: [12]u8 = undefined;
    std.mem.writeInt(u32, buf[0..4], 8, .little); // SystemInstruction::Allocate
    std.mem.writeInt(u64, buf[4..12], space, .little);
    return buf;
}

/// Transfer `lamports` from `from` to `to` via the System Program. `from` must
/// be a signer (or a PDA signed via `invokeSigned` — use `invokeSigned`
/// directly for that case). Both accounts must be writable.
pub fn systemTransfer(from: Account, to: Account, lamports: u64) !void {
    const data = transferData(lamports);
    const metas = [_]Account.Param{
        .{ .id = &from.ptr.id, .is_writable = true, .is_signer = true },
        .{ .id = &to.ptr.id, .is_writable = true, .is_signer = false },
    };
    const infos = [_]Account.Info{ from.info(), to.info() };
    return invoke(&system_program_id, &metas, &data, &infos);
}

const testing = std.testing;

test "cpi: system transfer instruction data encoding" {
    const data = transferData(1_000_000);
    try testing.expectEqualSlices(u8, &.{ 2, 0, 0, 0, 0x40, 0x42, 0x0f, 0, 0, 0, 0, 0 }, &data);
}

test "cpi: system transfer encoding at boundaries (0 and max)" {
    try testing.expectEqualSlices(u8, &.{ 2, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 }, &transferData(0));
    try testing.expectEqualSlices(
        u8,
        &.{ 2, 0, 0, 0, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff },
        &transferData(std.math.maxInt(u64)),
    );
}

test "cpi: createAccount instruction data encoding (tag 0 + lamports + space + owner)" {
    const owner = PublicKey.from(.{7} ** 32);
    const data = createAccountData(890_880, 82, owner);
    var want: [52]u8 = undefined;
    want[0..4].* = .{ 0, 0, 0, 0 }; // tag 0
    std.mem.writeInt(u64, want[4..12], 890_880, .little);
    std.mem.writeInt(u64, want[12..20], 82, .little);
    @memcpy(want[20..52], &owner.bytes);
    try testing.expectEqualSlices(u8, &want, &data);
}

test "cpi: assign instruction data encoding (tag 1 + owner)" {
    const owner = PublicKey.from(.{9} ** 32);
    const data = assignData(owner);
    var want: [36]u8 = undefined;
    want[0..4].* = .{ 1, 0, 0, 0 };
    @memcpy(want[4..36], &owner.bytes);
    try testing.expectEqualSlices(u8, &want, &data);
}

test "cpi: allocate instruction data encoding (tag 8 + space)" {
    const data = allocateData(165);
    try testing.expectEqualSlices(u8, &.{ 8, 0, 0, 0, 165, 0, 0, 0, 0, 0, 0, 0 }, &data);
}

test "cpi: system program id" {
    try testing.expectFmt("11111111111111111111111111111111", "{f}", .{system_program_id});
    // The System Program id is the all-zero key.
    try testing.expectEqualSlices(u8, &(.{0} ** 32), &system_program_id.bytes);
}

// On the host (is_bpf_program == false) there is no runtime to service a CPI, so
// invoke/invokeSigned/systemTransfer must fail cleanly rather than pretend to
// succeed. (The real dispatch is proven on-chain via the conformance runner.)
test "cpi: invoke paths fail cleanly off-chain" {
    var from_data: Account.Data = .{
        .duplicate_index = 255,
        .is_signer = 1,
        .is_writable = 1,
        .is_executable = 0,
        .original_data_len = 0,
        .id = PublicKey.from(.{1} ** 32),
        .owner_id = PublicKey.from(.{0} ** 32),
        .lamports = 10,
        .data_len = 0,
    };
    var to_data = from_data;
    to_data.id = PublicKey.from(.{2} ** 32);
    to_data.is_signer = 0;
    const from = Account{ .ptr = &from_data };
    const to = Account{ .ptr = &to_data };
    try testing.expectError(error.CrossProgramInvocationFailed, systemTransfer(from, to, 1));

    const metas = [_]Account.Param{.{ .id = &from_data.id, .is_writable = true, .is_signer = true }};
    const infos = [_]Account.Info{from.info()};
    try testing.expectError(error.CrossProgramInvocationFailed, invoke(&system_program_id, &metas, &.{}, &infos));
    try testing.expectError(error.CrossProgramInvocationFailed, invokeSigned(&system_program_id, &metas, &.{}, &infos, &.{}));
}
