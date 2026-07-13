const std = @import("std");

pub fn build(b: *std.Build) void {
    // Host target: this runner executes the .so inside zbpf on the build box.
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const mod = b.createModule(.{
        .root_source_file = b.path("src/run_counter.zig"),
        .target = target,
        .optimize = optimize,
    });

    const zbpf_dep = b.dependency("zbpf", .{ .target = target, .optimize = optimize });
    mod.addImport("zbpf", zbpf_dep.module("zbpf"));

    const exe = b.addExecutable(.{ .name = "run_counter", .root_module = mod });
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    if (b.args) |args| run_cmd.addArgs(args);
    const run_step = b.step("run", "Run counter.so through the Vexor (zbpf) VM");
    run_step.dependOn(&run_cmd.step);
}
