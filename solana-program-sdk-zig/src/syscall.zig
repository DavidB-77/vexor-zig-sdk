//! Syscall binding for both sBPF generations.
//!
//! * sBPF v0-v2: a syscall is an ordinary `extern fn`; the loader patches the
//!   `call` immediate from a relocation against the symbol name.
//! * sBPF v3 (SIMD-0178 static syscalls, the only version Solana testnet accepts
//!   for new deployments): there is NO relocation processing. A syscall is a
//!   `call imm` whose immediate IS the murmur3_32 hash of the syscall name
//!   (seed 0). The compiler emits that instruction when the callee is a constant
//!   address and the CPU has the `static_syscalls` feature. So a v3 program must
//!   call `@ptrFromInt(murmur3_32(name))`, never an `extern fn` (which becomes
//!   `call -1` and recurses until the call-depth limit).
//!
//! `bind` picks the right form from the compilation target, so call sites are
//! identical for both:
//!
//!     const sol_log_ = syscall.bind("sol_log_", fn (ptr: [*]const u8, len: u64) callconv(.c) void);
//!     sol_log_(msg.ptr, msg.len);
//!
//! The hash function is a byte-exact port of Vexor's `vex_bpf/murmur3.zig`
//! (`std.hash.Murmur3_32.hashWithSeed(key, 0)`), written out here so it is
//! comptime-evaluable on every compiler this repo uses without depending on `std`
//! internals. Every name used by this SDK is checked against Anza's
//! `solana-sbpf` registry in `vexor-sdk/src/syscalls.zig` tests.

const std = @import("std");
const builtin = @import("builtin");

/// True when the program is being compiled for sBPF v3 (static syscalls).
pub const static_syscalls = blk: {
    // `.sbf` does not exist in vanilla 0.15.2 (host tests), so compare by tag name.
    if (!std.mem.eql(u8, @tagName(builtin.cpu.arch), "sbf")) break :blk false;
    break :blk std.Target.sbf.featureSetHas(builtin.cpu.features, .static_syscalls);
};

/// murmur3_32, seed 0 -- the sBPF syscall-name hash (`ebpf::hash_symbol_name`).
pub fn murmur3_32(comptime key: []const u8) u32 {
    @setEvalBranchQuota(200_000);
    const c1: u32 = 0xcc9e2d51;
    const c2: u32 = 0x1b873593;
    var h: u32 = 0;
    const nblocks = key.len / 4;
    var i: usize = 0;
    while (i < nblocks) : (i += 1) {
        var k: u32 = @as(u32, key[4 * i]) |
            (@as(u32, key[4 * i + 1]) << 8) |
            (@as(u32, key[4 * i + 2]) << 16) |
            (@as(u32, key[4 * i + 3]) << 24);
        k *%= c1;
        k = std.math.rotl(u32, k, 15);
        k *%= c2;
        h ^= k;
        h = std.math.rotl(u32, h, 13);
        h = h *% 5 +% 0xe6546b64;
    }
    const tail = key[nblocks * 4 ..];
    var k1: u32 = 0;
    if (tail.len >= 3) k1 ^= @as(u32, tail[2]) << 16;
    if (tail.len >= 2) k1 ^= @as(u32, tail[1]) << 8;
    if (tail.len >= 1) {
        k1 ^= @as(u32, tail[0]);
        k1 *%= c1;
        k1 = std.math.rotl(u32, k1, 15);
        k1 *%= c2;
        h ^= k1;
    }
    h ^= @as(u32, @intCast(key.len));
    h ^= h >> 16;
    h *%= 0x85ebca6b;
    h ^= h >> 13;
    h *%= 0xc2b2ae35;
    h ^= h >> 16;
    return h;
}

/// Bind syscall `name` with function type `Fn`. See the module doc.
pub fn bind(comptime name: [:0]const u8, comptime Fn: type) *align(1) const Fn {
    if (static_syscalls) {
        return @ptrFromInt(murmur3_32(name));
    } else {
        return @extern(*align(1) const Fn, .{ .name = name });
    }
}

test "murmur3_32 known syscall ids (Agave/sbpf, as pinned by Vexor murmur3.zig)" {
    try std.testing.expectEqual(@as(u32, 0x207559bd), comptime murmur3_32("sol_log_"));
    try std.testing.expectEqual(@as(u32, 0x11f49d86), comptime murmur3_32("sol_sha256"));
    try std.testing.expectEqual(@as(u32, 0xd7449092), comptime murmur3_32("sol_invoke_signed_rust"));
    try std.testing.expectEqual(@as(u32, 0x83f00e8f), comptime murmur3_32("sol_alloc_free_"));
}

test "murmur3_32 equals std Murmur3_32 on every tail length" {
    const s = "abcdefghijklmnopqrstuvwxyz0123456789_";
    inline for (0..s.len + 1) |n| {
        try std.testing.expectEqual(
            std.hash.Murmur3_32.hashWithSeed(s[0..n], 0),
            comptime murmur3_32(s[0..n]),
        );
    }
}

// ---------------------------------------------------------------------------------------------
// Implicit libcalls. LLVM lowers memcpy/memmove/memset/memcmp (from `@memcpy`, struct copies,
// `@memset`, `std.mem.eql`, ...) to calls of the *symbols* `sol_memcpy_`/`sol_memmove_`/
// `sol_memset_`/`sol_memcmp_`. Under v3 the loader does no relocation, so an undefined symbol
// stays `call -1` (src=1 imm=-1: a call to itself) and the program dies with "exceeded max BPF to
// BPF call depth" the first time it copies memory. The solana-zig 0.16 LLVM does not hash these
// names itself the way platform-tools' LLVM does, so a v3 program must DEFINE them. Each wrapper
// forwards to the real syscall through its static (hash) call. Hidden visibility makes the
// linker resolve the libcall to the local function at link time.
// ---------------------------------------------------------------------------------------------
fn libcallCopy(comptime name: [:0]const u8) *const fn ([*]u8, [*]const u8, u64) callconv(.c) void {
    return struct {
        fn f(dst: [*]u8, src: [*]const u8, n: u64) callconv(.c) void {
            bind(name, fn ([*]u8, [*]const u8, u64) callconv(.c) void)(dst, src, n);
        }
    }.f;
}

fn libcallSet(dst: [*]u8, c: u64, n: u64) callconv(.c) void {
    bind("sol_memset_", fn ([*]u8, u64, u64) callconv(.c) void)(dst, c, n);
}

fn libcallCmp(a: [*]const u8, b: [*]const u8, n: u64, result: *i32) callconv(.c) void {
    bind("sol_memcmp_", fn ([*]const u8, [*]const u8, u64, *i32) callconv(.c) void)(a, b, n, result);
}

comptime {
    if (static_syscalls) {
        @export(libcallCopy("sol_memcpy_"), .{ .name = "sol_memcpy_", .visibility = .hidden });
        @export(libcallCopy("sol_memmove_"), .{ .name = "sol_memmove_", .visibility = .hidden });
        @export(&libcallSet, .{ .name = "sol_memset_", .visibility = .hidden });
        @export(&libcallCmp, .{ .name = "sol_memcmp_", .visibility = .hidden });
    }
}
