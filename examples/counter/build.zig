const std = @import("std");
const solana = @import("solana_program_sdk");
const vexor_sdk = @import("vexor_sdk");

pub fn build(b: *std.Build) !void {
    // sBPF v3 by default: Solana testnet rejects new v0/v1/v2 deployments (SIMD-0500). Pass
    // -Dsbpf=v0 (or v2) for a local validator or an older cluster; v0 builds are not verified.
    const ver = b.option(solana.SbpfVersion, "sbpf", "sBPF version: v0|v2|v3 (default v3)") orelse .v3;
    const target = b.resolveTargetQuery(solana.sbfTarget(ver));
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
    // v3: installed only if Agave's loader + verifier accept it (`zig build verify` runs the same check).
    if (ver == .v3) vexor_sdk.installVerified(b, program, .{}) else b.installArtifact(program);
}
