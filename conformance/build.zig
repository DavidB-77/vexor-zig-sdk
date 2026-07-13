const std = @import("std");

pub fn build(b: *std.Build) void {
    // Host target: these runners execute the .so inside zbpf on the build box.
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const zbpf_dep = b.dependency("zbpf", .{ .target = target, .optimize = optimize });
    const zbpf_mod = zbpf_dep.module("zbpf");

    // `zig build conformance` runs EVERY example .so through the Vexor (zbpf)
    // VM and asserts result + the checked-in exact compute-unit anchor. Each
    // program also gets its own `run-<name>` step for isolation.
    const conformance_step = b.step("conformance", "Run every example .so through the Vexor (zbpf) VM");

    const Runner = struct { step: []const u8, src: []const u8, desc: []const u8 };
    const runners = [_]Runner{
        .{ .step = "run-counter", .src = "src/run_counter.zig", .desc = "Run counter.so through the Vexor (zbpf) VM" },
        .{ .step = "run-vault", .src = "src/run_vault.zig", .desc = "Run vault.so through the Vexor (zbpf) VM" },
    };

    // Kept so `zig build run` still runs the counter conformance (back-compat).
    var counter_run: ?*std.Build.Step = null;

    for (runners) |r| {
        const mod = b.createModule(.{
            .root_source_file = b.path(r.src),
            .target = target,
            .optimize = optimize,
        });
        mod.addImport("zbpf", zbpf_mod);

        const exe = b.addExecutable(.{ .name = r.step, .root_module = mod });
        b.installArtifact(exe);

        const run_cmd = b.addRunArtifact(exe);
        if (b.args) |args| run_cmd.addArgs(args);
        b.step(r.step, r.desc).dependOn(&run_cmd.step);
        conformance_step.dependOn(&run_cmd.step);
        if (std.mem.eql(u8, r.step, "run-counter")) counter_run = &run_cmd.step;
    }

    const run_alias = b.step("run", "Alias for `run-counter`");
    run_alias.dependOn(counter_run.?);
}
