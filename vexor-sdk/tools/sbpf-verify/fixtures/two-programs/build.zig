//! POSITIVE FIXTURE: two programs in one build.zig, both through installVerified.
const std = @import("std");
const vexor_sdk = @import("vexor_sdk");

pub fn build(b: *std.Build) void {
    const target = b.resolveTargetQuery(vexor_sdk.sbfTarget(.v3));
    inline for (.{ "prog_a", "prog_b" }) |name| {
        const mod = b.createModule(.{ .root_source_file = b.path("src/main.zig"), .target = target, .optimize = .ReleaseFast });
        mod.addImport("vexor_sdk", b.dependency("vexor_sdk", .{ .target = target, .optimize = .ReleaseFast }).module("vexor_sdk"));
        const program = b.addLibrary(.{ .name = name, .linkage = .dynamic, .root_module = mod });
        vexor_sdk.linkProgram(b, program);
        vexor_sdk.installVerified(b, program, .{});
    }
}
