const std = @import("std");
const solana = @import("solana_program_sdk");

pub fn build(b: *std.Build) !void {
    const target = b.resolveTargetQuery(solana.sbf_target);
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
    b.installArtifact(program);
}
