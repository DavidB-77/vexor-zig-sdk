const std = @import("std");
const solana = @import("solana_program_sdk");

pub fn build(b: *std.Build) !void {
    const target = b.resolveTargetQuery(solana.sbf_target);
    const optimize = .ReleaseFast;

    const mod = b.addModule("counter", .{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });

    // The vexor-sdk layer (which itself re-exports solana_program_sdk).
    const vexor_dep = b.dependency("vexor_sdk", .{ .target = target, .optimize = optimize });
    mod.addImport("vexor_sdk", vexor_dep.module("vexor_sdk"));

    const program = b.addLibrary(.{
        .name = "counter",
        .linkage = .dynamic,
        .root_module = mod,
    });

    // Apply Solana's linker script / PIE / strip / 4KB stack, and wire the
    // base SDK import that vexor_sdk depends on transitively.
    _ = solana.buildProgram(b, program, target, optimize);
    b.installArtifact(program);
}
