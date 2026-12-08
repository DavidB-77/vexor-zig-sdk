//! POSITIVE FIXTURE: a v3 program with no read-only data at all (no strings, no const tables).
//! It must still link into an ELF the strict loader accepts.
const std = @import("std");
const vexor_sdk = @import("vexor_sdk");

pub fn build(b: *std.Build) void {
    const target = b.resolveTargetQuery(vexor_sdk.sbfTarget(.v3));
    const mod = b.addModule("p", .{ .root_source_file = b.path("src/main.zig"), .target = target, .optimize = .ReleaseFast });
    mod.addImport("vexor_sdk", b.dependency("vexor_sdk", .{ .target = target, .optimize = .ReleaseFast }).module("vexor_sdk"));
    const program = b.addLibrary(.{ .name = "no_rodata", .linkage = .dynamic, .root_module = mod });
    vexor_sdk.linkProgram(b, program);
    vexor_sdk.installVerified(b, program, .{});
}
