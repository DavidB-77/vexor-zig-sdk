const std = @import("std");
const solana = @import("solana_program_sdk");
const vexor_sdk = @import("vexor_sdk");

pub fn build(b: *std.Build) !void {
    // -Dsbpf=v3 is the default: Solana testnet rejects new v0/v1/v2 deployments (SIMD-0500, active on
    // testnet; inactive on mainnet-beta; both checked 2026-12-07).
    const ver = b.option(solana.SbpfVersion, "sbpf", "sBPF version: v0|v2|v3 (default v3)") orelse .v3;
    const target = b.resolveTargetQuery(solana.sbfTarget(ver));
    const optimize = .ReleaseFast;
    const mod = b.addModule("hello", .{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    const program = b.addLibrary(.{
        .name = "hello_zig",
        .linkage = .dynamic,
        .root_module = mod,
    });
    _ = solana.buildProgram(b, program, target, optimize);
    // v3: installed only if Agave's loader + verifier accept it (`zig build verify` runs the same check).
    if (ver == .v3) vexor_sdk.installVerified(b, program, .{}) else b.installArtifact(program);
}
