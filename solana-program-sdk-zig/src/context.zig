const std = @import("std");

const Account = @import("account.zig").Account;
const ACCOUNT_DATA_PADDING = @import("account.zig").ACCOUNT_DATA_PADDING;
const allocator = @import("allocator.zig").allocator;
const PublicKey = @import("public_key.zig").PublicKey;

/// Errors `ContextN(N).load` can raise beyond a straight parse. Kept in its
/// own error set (rather than folded anonymously) so callers can
/// `catch |err| switch (err) { error.TooManyAccounts => ..., else => ... }`.
pub const LoadError = error{
    /// The input region's account count exceeds `max_accounts` — the
    /// caller-chosen ceiling on `ContextN(max_accounts)`. Raised BEFORE any
    /// out-of-bounds write into the fixed `accounts` array (closes a latent
    /// OOB-write risk that existed even at the historical fixed 64 cap: the
    /// old code trusted `num_accounts` unconditionally).
    TooManyAccounts,
};

/// Parsed sBPF input region: up to `max_accounts` accounts, the instruction
/// data slice, and the executing program id. `max_accounts` is comptime so a
/// program that only ever sees a handful of accounts doesn't pay for a
/// larger-than-needed stack array; `Context` (below) is the historical
/// 64-account default and is what every existing call site names.
pub fn ContextN(comptime max_accounts: usize) type {
    return struct {
        num_accounts: u64,
        accounts: [max_accounts]Account,
        data: []const u8,
        program_id: *align(1) PublicKey,

        const Self = @This();

        pub fn load(input: [*]u8) !Self {
            var ptr: [*]u8 = input;

            const num_accounts: *u64 = @ptrCast(@alignCast(ptr));
            ptr += @sizeOf(u64);

            if (num_accounts.* > max_accounts) return LoadError.TooManyAccounts;

            var i: usize = 0;
            var accounts: [max_accounts]Account = undefined;
            while (i < num_accounts.*) {
                const data: *Account.Data = @ptrCast(@alignCast(ptr));
                if (data.duplicate_index != std.math.maxInt(u8)) {
                    ptr += @sizeOf(u64);
                    accounts[i] = accounts[data.duplicate_index];
                } else {
                    accounts[i] = Account.fromDataPtr(data);
                    ptr += Account.DATA_HEADER + data.data_len + ACCOUNT_DATA_PADDING + @sizeOf(u64);
                    ptr = @ptrFromInt(std.mem.alignForward(u64, @intFromPtr(ptr), @alignOf(u64)));
                }
                i += 1;
            }

            const data_len: *u64 = @ptrCast(@alignCast(ptr));
            ptr += @sizeOf(u64);

            const data = ptr[0..data_len.*];
            ptr += data_len.*;

            const program_id = @as(*align(1) PublicKey, @ptrCast(ptr));

            return Self{
                .num_accounts = num_accounts.*,
                .accounts = accounts,
                .data = data,
                .program_id = program_id,
            };
        }
    };
}

/// The historical fixed-64-account context. Every pre-Phase-E call site names
/// this bare type (`sol.context.Context`) — kept as a CONCRETE alias (not a
/// function) so none of them need to change. Programs that expect more than
/// 64 accounts in one instruction should use `ContextN(N)` directly (see
/// vexor-sdk's `ContextN` re-export in `root.zig`).
pub const Context = ContextN(64);

// ---------------------------------------------------------------------------
// Tests (Phase E, item 4 — lift the 64-account cap).
// ---------------------------------------------------------------------------

const testing = std.testing;

/// Write one NON-duplicate account entry (header + zero-length data + the
/// fixed padding + trailing 8 bytes) at `off`, returning the next offset.
/// Mirrors exactly what `ContextN(_).load`'s non-duplicate branch consumes.
fn writeAccountHeader(buf: []u8, off: usize, id_byte: u8) usize {
    const header: Account.Data = .{
        .duplicate_index = 255,
        .is_signer = 0,
        .is_writable = 0,
        .is_executable = 0,
        .original_data_len = 0,
        .id = PublicKey.from(.{id_byte} ** 32),
        .owner_id = PublicKey.from(.{0} ** 32),
        .lamports = 0,
        .data_len = 0,
    };
    @memcpy(buf[off..][0..Account.DATA_HEADER], std.mem.asBytes(&header));
    return off + Account.DATA_HEADER + ACCOUNT_DATA_PADDING + @sizeOf(u64);
}

/// Write one duplicate-account entry (1-byte index into an EARLIER account +
/// 7 padding bytes = 8 bytes total), returning the next offset.
fn writeDuplicateEntry(buf: []u8, off: usize, dup_of: u8) usize {
    buf[off] = dup_of;
    @memset(buf[off + 1 ..][0..7], 0);
    return off + @sizeOf(u64);
}

// KAT: Context(64) (the default alias) is unaffected — it is exercised by
// every existing accounts.zig/entrypoint.zig host test unmodified, proving
// the generic rewrite is byte-for-byte behavior-compatible with the historical
// fixed-64 struct for the default case.

test "context: ContextN(255) parses more than 64 accounts, including a duplicate" {
    const n_real: usize = 99;
    const n_total: usize = 100; // 99 real accounts + 1 duplicate entry.
    const size = @sizeOf(u64) // num_accounts
        + n_real * (Account.DATA_HEADER + ACCOUNT_DATA_PADDING + @sizeOf(u64))
        + @sizeOf(u64) // the duplicate entry
        + @sizeOf(u64) // data_len
        + 32; // program_id

    const buf = try testing.allocator.alignedAlloc(u8, .@"8", size);
    defer testing.allocator.free(buf);

    std.mem.writeInt(u64, buf[0..8], n_total, .little);
    var off: usize = 8;
    var i: usize = 0;
    while (i < n_real) : (i += 1) {
        off = writeAccountHeader(buf, off, @intCast(i + 1));
    }
    // account[99] duplicates account[3].
    off = writeDuplicateEntry(buf, off, 3);
    std.mem.writeInt(u64, buf[off..][0..8], 0, .little); // data_len = 0
    off += 8;
    @memset(buf[off..][0..32], 0); // program_id
    off += 32;
    try testing.expectEqual(size, off);

    const Ctx255 = ContextN(255);
    const ctx = try Ctx255.load(buf.ptr);
    try testing.expectEqual(@as(u64, n_total), ctx.num_accounts);
    try testing.expect(ctx.accounts[0].id().equals(PublicKey.from(.{1} ** 32)));
    try testing.expect(ctx.accounts[98].id().equals(PublicKey.from(.{99} ** 32)));
    // account[99] is a duplicate of account[3] → identical key.
    try testing.expect(ctx.accounts[99].id().equals(ctx.accounts[3].id()));
}

test "context: ContextN(N) rejects an input region claiming more accounts than N" {
    var buf: [8]u8 align(8) = undefined;
    std.mem.writeInt(u64, &buf, 300, .little); // claims 300 accounts
    // load() must bail on the count check BEFORE reading any account bytes
    // past the 8-byte prefix — this buffer intentionally has nothing else.
    try testing.expectError(LoadError.TooManyAccounts, ContextN(64).load(&buf));
    try testing.expectError(LoadError.TooManyAccounts, ContextN(255).load(&buf));
}

test "context: ContextN(255)'s accounts array stays well under the 4KB sBPF stack wall" {
    // Account is a single pointer (8 bytes on a 64-bit target): 255 * 8 = 2040
    // bytes, comfortably under the 4096-byte stack limit this repo already hit
    // once (README's std.fmt incident). A sanity FLOOR, not a guarantee — the
    // on-chain build's real LLVM frame layout for load()'s full local state
    // should still be spot-checked via readelf if this ceiling is raised further.
    try testing.expect(@sizeOf(ContextN(255)) < 4096);
}
