//! Codama-gate fixture emitter (Phase D, host tool).
//!
//! Writes a real Borsh-encoded byte buffer for a `[u8 discriminator][String]
//! [Vec<u8>][Vec<u32>][Option<pubkey>]` instruction payload — the SAME shape
//! `examples/memo`'s `post_memo` instruction decodes — using THIS SDK's own
//! `vexor.borsh.serializeAlloc`. `tools/codama-gate/decode-check.mts` reads
//! the file this writes and decodes it with the Codama-*generated* JS codec
//! (rendered from `examples/memo/idl.json` via `@codama/renderers-js`),
//! asserting the decoded values match what was encoded here.
//!
//! This is the strongest form of the "Codama rootNodeFromAnchor gate": actual
//! Zig-encoded bytes, decoded by actual Codama-generated JS, values compared
//! — not just a structural node-shape assertion.

const std = @import("std");
const vexor = @import("vexor_sdk");
const PublicKey = vexor.PublicKey;

/// Field-for-field identical to `examples/memo`'s private `PostMemoArgs`,
/// with the 1-byte instruction-tag prefix folded in as `discriminator` (the
/// generated `getPostMemoInstructionDataDecoder()` decodes exactly this
/// struct shape — see `postMemo.ts`'s `getStructDecoder([["discriminator",
/// fixDecoderSize(getBytesDecoder(), 1)], ["text", ...], ...])`).
const PostMemoIx = struct {
    discriminator: u8,
    text: vexor.borsh.String,
    tags: []const u8,
    scores: []const u32,
    referrer: ?PublicKey,
};

/// The fixture value. Kept in sync (by hand, cross-checked in
/// `decode-check.mts`) with the expectations the JS side asserts.
const fixture_value: PostMemoIx = .{
    .discriminator = 0,
    .text = .{ .bytes = "hello vexor" },
    .tags = "phase-d",
    .scores = &.{ 10, 20, 30 },
    .referrer = PublicKey.comptimeFromBase58("Memo111111111111111111111111111111111111111"),
};

pub fn main() !void {
    var gpa_state: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa_state.deinit();
    const gpa = gpa_state.allocator();

    const args = try std.process.argsAlloc(gpa);
    defer std.process.argsFree(gpa, args);
    if (args.len < 2) {
        std.debug.print("usage: codama_fixture <output.bin>\n", .{});
        return error.MissingOutputPath;
    }

    const bytes = try vexor.borsh.serializeAlloc(PostMemoIx, fixture_value, gpa);
    defer gpa.free(bytes);

    const file = try std.fs.cwd().createFile(args[1], .{});
    defer file.close();
    try file.writeAll(bytes);

    std.debug.print("codama_fixture: wrote {d} bytes to {s}\n", .{ bytes.len, args[1] });
}
