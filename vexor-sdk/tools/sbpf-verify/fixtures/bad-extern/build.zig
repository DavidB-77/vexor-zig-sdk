//! NEGATIVE FIXTURE: a v3 program that calls a syscall through a plain `extern fn` (what every
//! pre-v3 Zig program does). Under v3 this compiles to `call -1` and recurses at run time.
//! `zig build` here MUST FAIL at the verify step; tools/sbpf-verify/selftest.sh asserts that.
const std = @import("std");
const vexor_sdk = @import("vexor_sdk");

pub fn build(b: *std.Build) void {
    const target = b.resolveTargetQuery(vexor_sdk.sbfTarget(.v3));
    const mod = b.addModule("bad", .{ .root_source_file = b.path("src/main.zig"), .target = target, .optimize = .ReleaseFast });
    const program = b.addLibrary(.{ .name = "bad_extern", .linkage = .dynamic, .root_module = mod });
    vexor_sdk.linkProgram(b, program);
    vexor_sdk.installVerified(b, program, .{});
}
