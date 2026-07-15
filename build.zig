//! Root build — the `zig build idl` step (Phase C).
//!
//! Runs on the HOST with vanilla Zig 0.15.2 (same compiler as the host unit
//! tests and the zbpf conformance runners), NOT the on-chain solana-zig fork:
//! IDL generation is an off-chain activity that produces JSON, and 0.15.2 is the
//! compiler that has `@Type`-based struct reification (`reify_type.zig`).
//!
//! For each example it builds the generic `tools/idlgen.zig` with the `program`
//! module aliased to that example's `main.zig`, then runs it to (re)generate and
//! VALIDATE `examples/<name>/idl.json` in the source tree. The run has side
//! effects (writes into the repo) and doubles as an interop gate — see
//! `tools/idlgen.zig`.
//!
//!   nice -n 19 ionice -c3 taskset -c 28-31 \
//!     /home/davidb/zig-0.15.2/zig build idl

const std = @import("std");

pub fn build(b: *std.Build) void {
    // Force the native host target; the on-chain sbf target is never used here
    // (this step emits JSON, not a program). Run this with vanilla Zig 0.15.2,
    // the same host compiler as the unit tests. The example programs gate their
    // sBPF `entrypoint` export on `output_mode == .Lib`, so importing them into
    // THIS executable omits the sbf-gated dispatch — letting 0.15.2 (which has
    // no `.sbf` arch) walk the program's comptime manifest cleanly.
    const target = b.resolveTargetQuery(.{});
    const optimize: std.builtin.OptimizeMode = .Debug;

    // Base community SDK (path dependency, same as vexor-sdk/build.zig).
    const sol_dep = b.dependency("solana_program_sdk", .{});
    const sol_mod = sol_dep.module("solana_program_sdk");

    // The vexor_sdk module (root.zig), rebuilt here with the host reify file.
    const vexor_mod = b.createModule(.{
        .root_source_file = b.path("vexor-sdk/src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    vexor_mod.addImport("solana_program_sdk", sol_mod);

    // Struct reification: vanilla 0.15.2 uses `@Type` (reify_type.zig); the 0.16
    // solana-zig fork uses `@Struct`. IDL generation always runs on the host, so
    // select by the building compiler exactly as vexor-sdk/build.zig does.
    const reify_file = if (@import("builtin").zig_version.minor >= 16)
        "vexor-sdk/src/reify_struct.zig"
    else
        "vexor-sdk/src/reify_type.zig";
    const reify_mod = b.createModule(.{
        .root_source_file = b.path(reify_file),
        .target = target,
        .optimize = optimize,
    });
    vexor_mod.addImport("account_reify", reify_mod);

    const idl_step = b.step("idl", "Emit + validate examples/<name>/idl.json from each program's comptime manifest");

    const Example = struct { name: []const u8, main: []const u8, out: []const u8 };
    const examples = [_]Example{
        .{ .name = "counter", .main = "examples/counter/src/main.zig", .out = "examples/counter/idl.json" },
        .{ .name = "vault", .main = "examples/vault/src/main.zig", .out = "examples/vault/idl.json" },
        // Phase D: exercises the new Vec/String/Option IDL type nodes.
        .{ .name = "memo", .main = "examples/memo/src/main.zig", .out = "examples/memo/idl.json" },
        // Phase E: exercises the constraint DSL (has_one/seeds/init/close)
        // and the union(enum) data-enum IDL type node end to end.
        .{ .name = "escrow", .main = "examples/escrow/src/main.zig", .out = "examples/escrow/idl.json" },
    };

    for (examples) |ex| {
        // The example program module (imports vexor_sdk).
        const program_mod = b.createModule(.{
            .root_source_file = b.path(ex.main),
            .target = target,
            .optimize = optimize,
        });
        program_mod.addImport("vexor_sdk", vexor_mod);

        // The generic generator, with `program` aliased to THIS example.
        const gen_mod = b.createModule(.{
            .root_source_file = b.path("tools/idlgen.zig"),
            .target = target,
            .optimize = optimize,
        });
        gen_mod.addImport("vexor_sdk", vexor_mod);
        gen_mod.addImport("program", program_mod);

        const exe = b.addExecutable(.{
            .name = b.fmt("idlgen-{s}", .{ex.name}),
            .root_module = gen_mod,
        });

        const run = b.addRunArtifact(exe);
        run.addArg(b.pathFromRoot(ex.out)); // absolute path into the source tree
        run.has_side_effects = true; // always regenerate (writes into the repo)

        idl_step.dependOn(&run.step);
    }

    // Phase D: emit the Codama-gate fixture (a real Borsh-encoded byte buffer
    // for examples/memo's instruction shape) that tools/codama-gate/decode-
    // check.mts decodes with the Codama-*generated* JS codec — see
    // tools/codama_fixture.zig for the full rationale.
    const fixture_mod = b.createModule(.{
        .root_source_file = b.path("tools/codama_fixture.zig"),
        .target = target,
        .optimize = optimize,
    });
    fixture_mod.addImport("vexor_sdk", vexor_mod);
    const fixture_exe = b.addExecutable(.{
        .name = "codama-fixture",
        .root_module = fixture_mod,
    });
    const run_fixture = b.addRunArtifact(fixture_exe);
    run_fixture.addArg(b.pathFromRoot("tools/codama-gate/fixture.bin"));
    run_fixture.has_side_effects = true;
    const fixture_step = b.step("codama-fixture", "Emit tools/codama-gate/fixture.bin (a real Borsh-encoded byte buffer for the Codama decode gate)");
    fixture_step.dependOn(&run_fixture.step);

    // Convenience: `zig build test` from the repo root runs the same vexor-sdk
    // host unit suite as `cd vexor-sdk && zig build test` (the canonical entry
    // point), so the root build is self-sufficient. 0.15.2 only.
    const unit_tests = b.addTest(.{ .root_module = vexor_mod });
    const run_unit_tests = b.addRunArtifact(unit_tests);
    const test_step = b.step("test", "Run vexor-sdk host unit tests (incl. IDL tests)");
    test_step.dependOn(&run_unit_tests.step);

    // The vendored solana_program_sdk is a separate module, and Zig only
    // collects tests from a test compilation's root module — its file-scope
    // tests (e.g. rent.zig's off-chain Rent.get() coverage) need their own
    // test binary to run at all.
    const sol_tests = b.addTest(.{ .root_module = sol_mod });
    const run_sol_tests = b.addRunArtifact(sol_tests);
    test_step.dependOn(&run_sol_tests.step);

    // `zig build` with no step also generates the IDLs.
    b.default_step = idl_step;
}
