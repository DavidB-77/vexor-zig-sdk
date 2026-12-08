const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Export self as a module
    const solana_mod = b.addModule("solana_program_sdk", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    const base58_dep = b.dependency("base58", .{
        .target = target,
        .optimize = optimize,
    });
    const base58_mod = base58_dep.module("base58");
    solana_mod.addImport("base58", base58_mod);

    const lib_unit_tests = b.addTest(.{
        .root_module = solana_mod,
    });

    lib_unit_tests.root_module.addImport("base58", base58_mod);

    const run_lib_unit_tests = b.addRunArtifact(lib_unit_tests);

    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_lib_unit_tests.step);
}

// General helper function to do all the tricky build steps, by adding the
// solana-sdk module, adding the BPF link script
pub fn buildProgram(b: *std.Build, program: *std.Build.Step.Compile, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *std.Build.Module {
    const solana_dep = b.dependency("solana_program_sdk", .{
        .target = target,
        .optimize = optimize,
    });
    const solana_mod = solana_dep.module("solana_program_sdk");
    program.root_module.addImport("solana_program_sdk", solana_mod);
    linkSolanaProgram(b, program);
    return solana_mod;
}

pub const sbf_target: std.Target.Query = .{
    .cpu_arch = .sbf,
    .os_tag = .solana,
};

/// sBPF v2 (SIMD-0166/0173/0174). Solana testnet no longer accepts NEW deployments of v0-v2
/// (SIMD-0500, feature B8JJXCy5amZy..., active since epoch 1097; checked 2026-12-07).
/// On mainnet-beta the feature is inactive (checked 2026-12-07). Kept for local
/// validators and older clusters. NOTE: the CPU model is `v2`
/// (the 0.16 solana-zig fork renamed `sbfv2` -> `v2`; the old name no longer exists).
pub const sbfv2_target: std.Target.Query = .{
    .cpu_arch = .sbf,
    .cpu_model = .{
        .explicit = &std.Target.sbf.cpu.v2,
    },
    .os_tag = .solana,
};

/// sBPF v3, as Agave's loader (Anza `solana-sbpf` 0.27, the version Agave 4.5.0-rc.1 links)
/// defines it. We start from the compiler's `v3` CPU model (it is what makes LLVM write
/// `e_flags = 3` and use the v3 call/jump encodings) and SUBTRACT the features that the
/// solana-zig 0.16 `v3` model inherits from the older "v2 + static syscalls" ISA but that the
/// runtime's V3 does not have (all are `SBPFVersion::V2`-only in solana-sbpf program.rs):
///   dynamic_frames (SIMD-0166, r10 writes -> verifier rejects)   no_lddw (SIMD-0173, emits HOR64
///   0xf7 -> UnknownOpCode)   mem_encoding / callx_reg_src / explicit_sext / no_neg / pqr_instr /
///   reverse_sub (SIMD-0173/0174, all V2-only). V3 keeps the v0 encodings and adds static
///   syscalls (SIMD-0178), strict ELF + lower rodata vaddr (SIMD-0189), jmp32 + callx-dst (SIMD-0377).
/// Evidence: docs/SBPF-V3.md. `zig build` of a v3 program should always be followed by the
/// `verify` step (vexor-sdk build helper), which loads the .so with Agave's own loader.
pub const sbf_v3_target: std.Target.Query = .{
    .cpu_arch = .sbf,
    .cpu_model = .{ .explicit = &std.Target.sbf.cpu.v3 },
    .cpu_features_sub = std.Target.sbf.featureSet(&.{
        .dynamic_frames,
        .no_lddw,
        .mem_encoding,
        .callx_reg_src,
        .explicit_sext,
        .no_neg,
        .pqr_instr,
        .reverse_sub,
    }),
    .os_tag = .solana,
};

pub const SbpfVersion = enum { v0, v2, v3 };

/// Target query for an sBPF version.
pub fn sbfTarget(version: SbpfVersion) std.Target.Query {
    return switch (version) {
        .v0 => sbf_target,
        .v2 => sbfv2_target,
        .v3 => sbf_v3_target,
    };
}

/// True when `target` is compiled for sBPF v3 (static syscalls => strict ELF layout).
pub fn isV3(target: std.Build.ResolvedTarget) bool {
    return target.result.cpu.arch == .sbf and
        std.Target.sbf.featureSetHas(target.result.cpu.features, .static_syscalls);
}

pub const bpf_target: std.Target.Query = .{
    .cpu_arch = .bpfel,
    .os_tag = .freestanding,
    .cpu_features_add = std.Target.bpf.featureSet(&.{.solana}),
};

/// sBPF v3 static linker script (SIMD-0189 strict ELF). The loader accepts exactly:
///   phdr[0] PT_LOAD PF_R  vaddr 0            (rodata, always present, see below)
///   phdr[1] PT_LOAD PF_X  vaddr 0x1_0000_0000 (bytecode)
/// each p_offset immediately after the previous segment (rodata right after the program
/// header table), p_filesz == p_memsz, sizes multiples of 8 (hence the ALIGN(8) padding that
/// ends .rodata), entry inside the text segment.
/// A program with no read-only data would leave the rodata segment empty and the linker drops it,
/// which moves `.text` off the offset the loader expects (`InvalidProgramHeader`); the script pads
/// an empty `.rodata` to 8 bytes so phdr[0] always exists.
/// Extra program headers (dynamic/data) are ignored by the strict parser, so nothing placed there is
/// ever mapped: v3 has no writable data. A mutable global (`.data`/`.bss`) would read and write the
/// stack region, so the link fails on it (the ASSERT below) instead of producing a program that
/// loads and misbehaves. Use constants, or keep state in accounts. No relocations are processed in
/// v3, so everything must be fully resolved at link time (pic, no GOT use).
pub const v3_linker_script =
    \\PHDRS
    \\{
    \\rodata PT_LOAD FLAGS(4);
    \\text PT_LOAD FLAGS(1);
    \\data PT_LOAD FLAGS(4);
    \\dynamic PT_DYNAMIC;
    \\}
    \\SECTIONS
    \\{
    \\. = 0x000000000;
    \\.rodata : { *(.rodata*) *(.data.rel.ro*) . = ALIGN(8); . = (. == ADDR(.rodata)) ? . + 8 : .; } :rodata
    \\. = 0x100000000;
    \\.text : { *(.text*) } :text
    \\. = 0x200000000;
    \\.dynamic : { *(.dynamic) } :dynamic
    \\.dynsym : { *(.dynsym) } :data
    \\.dynstr : { *(.dynstr) } :data
    \\.rel.dyn : { *(.rel.dyn) } :data
    \\.data : { *(.data .data.* .sdata .sdata.*) } :data
    \\.bss : { *(.bss .bss.* .sbss .sbss.* COMMON) } :data
    \\/DISCARD/ : { *(.eh_frame*) *(.gnu.hash*) *(.hash*) }
    \\}
    \\ASSERT(SIZEOF(.data) + SIZEOF(.bss) == 0, "sBPF v3 has no writable data: remove mutable globals (.data/.bss)")
;

pub fn linkSolanaProgram(b: *std.Build, lib: *std.Build.Step.Compile) void {
    const write_file_step = b.addWriteFiles();
    if (isV3(lib.root_module.resolved_target.?)) {
        lib.step.dependOn(&write_file_step.step);
        lib.setLinkerScript(write_file_step.add("bpf_v3.ld", v3_linker_script));
        lib.stack_size = 4096;
        lib.link_z_notext = true;
        lib.root_module.pic = true;
        lib.root_module.strip = true;
        lib.entry = .{ .symbol_name = "entrypoint" };
        return;
    }
    const linker_script = write_file_step.add("bpf.ld",
        \\PHDRS
        \\{
        \\text PT_LOAD  ;
        \\rodata PT_LOAD ;
        \\data PT_LOAD ;
        \\dynamic PT_DYNAMIC ;
        \\}
        \\
        \\SECTIONS
        \\{
        \\. = SIZEOF_HEADERS;
        \\.text : { *(.text*) } :text
        \\.rodata : { *(.rodata*) } :rodata
        \\.data.rel.ro : { *(.data.rel.ro*) } :rodata
        \\.dynamic : { *(.dynamic) } :dynamic
        \\.dynsym : { *(.dynsym) } :data
        \\.dynstr : { *(.dynstr) } :data
        \\.rel.dyn : { *(.rel.dyn) } :data
        \\/DISCARD/ : {
        \\*(.eh_frame*)
        \\*(.gnu.hash*)
        \\*(.hash*)
        \\}
        \\}
    );

    lib.step.dependOn(&write_file_step.step);

    lib.setLinkerScript(linker_script);
    lib.stack_size = 4096;
    lib.link_z_notext = true;
    lib.root_module.pic = true;
    lib.root_module.strip = true;
    lib.entry = .{ .symbol_name = "entrypoint" };
}
