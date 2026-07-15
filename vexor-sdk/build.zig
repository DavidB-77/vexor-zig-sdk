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

    // Struct reification for the comptime `Accounts(schema)` type differs by
    // compiler: vanilla Zig 0.15.2 (host tests) uses `@Type`, the 0.16
    // solana-zig fork (on-chain build) uses `@Struct`, and the two builtins
    // cannot share a source file. Select the matching implementation by the
    // BUILDING compiler's version (this same build.zig runs under both), and
    // wire it in under a single import name that accounts.zig depends on.
    const reify_file = if (@import("builtin").zig_version.minor >= 16)
        "src/reify_struct.zig"
    else
        "src/reify_type.zig";
    const reify_mod = b.createModule(.{
        .root_source_file = b.path(reify_file),
        .target = target,
        .optimize = optimize,
    });
    vexor_mod.addImport("account_reify", reify_mod);

    // Host-side unit tests (native target; is_bpf_program == false).
    const unit_tests = b.addTest(.{ .root_module = vexor_mod });
    const run_unit_tests = b.addRunArtifact(unit_tests);
    const test_step = b.step("test", "Run vexor-sdk unit tests");
    test_step.dependOn(&run_unit_tests.step);

    // The vendored solana_program_sdk is a separate module, and Zig only
    // collects tests from a test compilation's root module — its file-scope
    // tests (e.g. rent.zig's off-chain Rent.get() coverage) need their own
    // test binary to run at all.
    const sol_tests = b.addTest(.{ .root_module = sol_mod });
    const run_sol_tests = b.addRunArtifact(sol_tests);
    test_step.dependOn(&run_sol_tests.step);
}
