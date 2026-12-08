//! NEGATIVE FIXTURE: a v3 program with a mutable global (.data/.bss). Agave's v3 loader maps only
//! the rodata and text segments, so a writable global would read and write stack memory.
//! `zig build` here MUST FAIL (linker assertion); selftest.sh asserts that.
const std = @import("std");
const vexor_sdk = @import("vexor_sdk");

pub fn build(b: *std.Build) void {
    const target = b.resolveTargetQuery(vexor_sdk.sbfTarget(.v3));
    const mod = b.addModule("bad", .{ .root_source_file = b.path("src/main.zig"), .target = target, .optimize = .ReleaseFast });
    mod.addImport("vexor_sdk", b.dependency("vexor_sdk", .{ .target = target, .optimize = .ReleaseFast }).module("vexor_sdk"));
    const program = b.addLibrary(.{ .name = "bad_global", .linkage = .dynamic, .root_module = mod });
    vexor_sdk.linkProgram(b, program);
    vexor_sdk.installVerified(b, program, .{});
}
