const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Base community SDK dependency (wraps/extends, does not rewrite it).
    const sol_dep = b.dependency("solana_program_sdk", .{
        .target = target,
        .optimize = optimize,
    });
    const sol_mod = sol_dep.module("solana_program_sdk");

    // Export the vexor_sdk module.
    const vexor_mod = b.addModule("vexor_sdk", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    vexor_mod.addImport("solana_program_sdk", sol_mod);

    // Host-side unit tests (native target; is_bpf_program == false).
    const unit_tests = b.addTest(.{ .root_module = vexor_mod });
    const run_unit_tests = b.addRunArtifact(unit_tests);
    const test_step = b.step("test", "Run vexor-sdk unit tests");
    test_step.dependOn(&run_unit_tests.step);
}
