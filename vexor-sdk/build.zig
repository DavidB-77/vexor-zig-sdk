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

    // Syscall feature gates (see src/sys.zig). Off by default: these syscalls are NOT active on
    // Solana testnet (2026-12-07), and a v3 program that references one will not deploy there.
    const all_syscalls = b.option(bool, "all-syscalls", "enable every syscall binding (local validator / cluster with all features)") orelse false;
    const cfg = b.addOptions();
    cfg.addOption(bool, "enable_blake3", b.option(bool, "enable-blake3", "sol_blake3 (inactive on testnet)") orelse all_syscalls);
    cfg.addOption(bool, "enable_big_mod_exp", b.option(bool, "enable-big-mod-exp", "sol_big_mod_exp (inactive on testnet)") orelse all_syscalls);
    cfg.addOption(bool, "enable_remaining_cu", b.option(bool, "enable-remaining-cu", "sol_remaining_compute_units (inactive on testnet)") orelse all_syscalls);

    // Export the vexor_sdk module.
    const vexor_mod = b.addModule("vexor_sdk", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    vexor_mod.addImport("solana_program_sdk", sol_mod);
    vexor_mod.addOptions("vexor_sdk_config", cfg);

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

// ---------------------------------------------------------------------------------------------
// Consumer-side build helpers (use from a program's build.zig via @import("vexor_sdk")).
// ---------------------------------------------------------------------------------------------

/// Re-exports so a program build.zig needs only `@import("vexor_sdk")` for targets.
pub const SbpfVersion = solana.SbpfVersion;
pub const sbfTarget = solana.sbfTarget;
/// Apply the sBPF linker setup (v0 or v3 static layout chosen from the target), PIC, strip,
/// 4 KB stack, `entrypoint` entry. Unlike `solana.buildProgram` it adds no module imports, so the
/// consumer only needs `vexor_sdk` in its build.zig.zon.
pub const linkProgram = solana.linkSolanaProgram;

const solana = @import("solana_program_sdk");

pub const VerifyOptions = struct {
    /// "testnet": only syscalls registered on testnet (2026-12-07). "all": every Agave syscall.
    profile: []const u8 = "testnet",
    /// Extra syscall names to treat as registered (match any -Denable-* you passed to vexor_sdk).
    enable: []const []const u8 = &.{},
    /// Prebuilt checker binary. Default: build tools/sbpf-verify with cargo (offline, toolchain
    /// pinned by its rust-toolchain.toml). Also settable on the command line: -Dsbpf-verify=<path>.
    checker: ?[]const u8 = null,
};

var verify_opt_builder: ?*std.Build = null;
var verify_opt_declared: ?[]const u8 = null;

/// Install `program` ONLY after it passes the Agave loader + verifier check (`tools/sbpf-verify`,
/// Anza solana-sbpf 0.27, strict ELF parser + RequisiteVerifier + syscall registry). A program that
/// fails does not land in zig-out and the build fails. Any previous copy of the program is removed
/// before the compile, so a failed build never leaves a stale `.so` behind. Safe to call once per
/// program, any number of times per build.zig; also registers `zig build verify`.
pub fn installVerified(b: *std.Build, program: *std.Build.Step.Compile, opts: VerifyOptions) void {
    if (verify_opt_builder != b) {
        verify_opt_builder = b;
        verify_opt_declared = b.option([]const u8, "sbpf-verify", "path to a prebuilt sbpf-verify binary");
    }
    const dep = b.dependencyFromBuildZig(@This(), .{});
    const verify_step = if (b.top_level_steps.get("verify")) |tls| &tls.step else b.step("verify", "Load + verify every program with Agave's sBPF loader");

    var checker: []const u8 = opts.checker orelse verify_opt_declared orelse "";
    var build_checker: ?*std.Build.Step = null;
    if (checker.len == 0) {
        const target_dir = b.pathResolve(&.{ b.build_root.path orelse ".", b.cache_root.path orelse ".zig-cache", "sbpf-verify-target" });
        const cargo = b.addSystemCommand(&.{ "cargo", "build", "--offline", "--release", "--quiet", "--target-dir", target_dir });
        cargo.setCwd(dep.path("tools/sbpf-verify"));
        cargo.has_side_effects = true;
        build_checker = &cargo.step;
        checker = b.pathJoin(&.{ target_dir, "release", "sbpf-verify" });
    }

    // `zig build verify`: check only, installs nothing.
    const check = checkCommand(b, program, opts, checker, build_checker);
    verify_step.dependOn(&check.step);

    // Default install: remove the old copy first (so a failed compile or check leaves nothing),
    // then compile, check, install.
    const installed = b.getInstallPath(.lib, program.out_filename);
    // Plain `rm`, not the checker: the old file must go even when the checker is missing or
    // cannot be built.
    const stale = if (@import("builtin").os.tag == .windows)
        b.addSystemCommand(&.{ "cmd", "/c", "del", "/f", "/q", installed })
    else
        b.addSystemCommand(&.{ "rm", "-f", installed });
    stale.has_side_effects = true;
    program.step.dependOn(&stale.step);
    const gate = checkCommand(b, program, opts, checker, build_checker);
    const install = b.addInstallArtifact(program, .{});
    install.step.dependOn(&gate.step);
    b.getInstallStep().dependOn(&install.step);
}

fn checkCommand(b: *std.Build, program: *std.Build.Step.Compile, opts: VerifyOptions, checker: []const u8, build_checker: ?*std.Build.Step) *std.Build.Step.Run {
    const run = b.addSystemCommand(&.{ checker, "--profile", opts.profile });
    for (opts.enable) |name| run.addArgs(&.{ "--enable", name });
    run.addArg("--list");
    run.addFileArg(program.getEmittedBin());
    run.has_side_effects = true;
    if (build_checker) |bc| run.step.dependOn(bc);
    return run;
}
