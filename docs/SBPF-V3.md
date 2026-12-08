# Building sBPF v3 programs

Solana testnet rejects new deployments of sBPF v0, v1 and v2 programs (SIMD-0500, feature
`B8JJXCy5amZyWG9r7EnUYLwzXSXTxG7GZ1qZ1qggo83g`, active since epoch 1097; checked 2026-12-07). On
mainnet-beta the feature is inactive (checked 2026-12-07). Only v3 loads on testnet. This SDK
builds v3 programs and checks that each one loads before it reaches `zig-out`.

## Quick start

```zig
// build.zig
const std = @import("std");
const vexor_sdk = @import("vexor_sdk");

pub fn build(b: *std.Build) void {
    const target = b.resolveTargetQuery(vexor_sdk.sbfTarget(.v3));
    const sdk = b.dependency("vexor_sdk", .{ .target = target, .optimize = .ReleaseFast });
    const mod = b.addModule("prog", .{ .root_source_file = b.path("src/main.zig"), .target = target, .optimize = .ReleaseFast });
    mod.addImport("vexor_sdk", sdk.module("vexor_sdk"));
    const program = b.addLibrary(.{ .name = "prog", .linkage = .dynamic, .root_module = mod });
    vexor_sdk.linkProgram(b, program);          // v3 linker script, PIC, strip, entrypoint
    vexor_sdk.installVerified(b, program, .{}); // load + verify with Agave's loader, then install
}
```

Build with the solana-zig 0.16 fork (`zig build`). Host unit tests still use vanilla Zig 0.15.2.

## What v3 changes for a Zig program

| Area | v0-v2 | v3 | What the SDK does |
|---|---|---|---|
| Syscalls | `extern fn`, patched at load from a relocation | `call imm`, imm = murmur3_32(name); no relocation | `solana_program_sdk.syscall.bind(name, Fn)` returns `@ptrFromInt(hash)` for v3 and `@extern` otherwise |
| memcpy/memset/memmove/memcmp | resolved by the loader | the compiler leaves `call sol_mem*_` unresolved, which becomes `call -1` and recurses | `syscall.zig` defines hidden `sol_mem*_` wrappers that forward to the syscall by hash |
| ELF layout | any | strict: phdr[0] R at vaddr 0, phdr[1] X at 0x1_0000_0000, contiguous, 8-byte multiples | `v3_linker_script` in `solana-program-sdk-zig/build.zig` (pads `.rodata` to 8) |
| CPU model | | the runtime's V3 | `sbf_v3_target` (below) |

## CPU flags

`std.Target.sbf.cpu.v3` in solana-zig 0.16 is the older "v2 plus static syscalls" ISA. Agave 4.5.0-rc.1
links Anza `solana-sbpf` 0.27.0, whose `SBPFVersion::V3` keeps the v0 encodings and adds only static
syscalls (SIMD-0178), the strict ELF layout and lower rodata vaddr (SIMD-0189), jmp32 and callx-dst
(SIMD-0377). The v2-only features have to come off (`solana-sbpf/src/program.rs`):

| feature | symptom if left on |
|---|---|
| `dynamic_frames` | verifier rejects the r10 write at insn 0 |
| `no_lddw` | emits HOR64 (opcode 0xf7), `UnknownOpCode(247)` |
| `mem_encoding`, `callx_reg_src`, `explicit_sext`, `no_neg`, `pqr_instr`, `reverse_sub` | v2-only encodings, rejected or wrong at run time |

The CPU model stays `v3` because that is what makes LLVM write `e_flags = 3`. With `generic` plus
`static_syscalls` the loader answers `UnsupportedSBPFVersion`. `sbf_v3_target` is `v3` minus the
eight features above. Evidence: `hello` built with plain `v3` fails `UnknownOpCode(247, 1)`; with the
subtraction it passes `tools/sbpf-verify`.

Known limits of the solana-zig 0.16 LLVM:

- Its LLVM has no `jmp-32` / `callx-reg-dst` (platform-tools v1.54 does). Zig will never emit jmp32.
  Indirect calls (`callx`) from function pointers use the v3 dst encoding only if the LLVM `v3` CPU
  does; the verify step checks the callx register, so a bad one fails the build.
- The compiler prints `'+jmp-ext' is not a recognized feature` and `compiler_rt.udivmodei4 ...
  overflows the maximum allowed frame space` diagnostics. They do not fail the build (exit code 0).
  Do not use 256-bit-or-wider integer division/modulo in a program: those compiler_rt routines
  exceed the 4 KB frame.

## Syscall bindings (`vexor_sdk.sys`)

Raw bindings, all via `syscall.bind`: abort, sol_panic_, sol_log_, sol_log_64_, sol_log_pubkey,
sol_log_compute_units_, sol_log_data, sol_memcpy_/memmove_/memset_/memcmp_, sol_set_return_data,
sol_get_return_data, sol_sha256, sol_keccak256, sol_sha512, sol_blake3*, sol_secp256k1_recover,
sol_poseidon, sol_curve_validate_point, sol_curve_group_op, sol_curve_multiscalar_mul,
sol_alt_bn128_group_op, sol_alt_bn128_compression, sol_big_mod_exp*, sol_remaining_compute_units*,
sol_get_epoch_stake, sol_get_stack_height, sol_get_sysvar, the clock/rent/epoch-schedule/
epoch-rewards/last-restart sysvars, sol_create_program_address, sol_try_find_program_address.

`*` not active on testnet. Referencing one is a compile error unless built with
`-Denable-blake3`, `-Denable-big-mod-exp`, `-Denable-remaining-cu` (or `-Dall-syscalls`).

Testnet status, 2026-12-07, from `solana -u testnet feature status` and feature-account lookups:
inactive: `blake3_syscall_enabled`, `enable_big_mod_exp_syscall`, `remaining_compute_units_syscall_enabled`
(and `invoke_signed_v2`, no activation record). Activated: sha512 (slot 416540256), get_sysvar
(316748256), last_restart_slot (283916256), get_epoch_stake (322796256), poseidon (280892257).
`sol_get_fees_sysvar` is not registered (`disable_fees_sysvar` is active).

### Hash check

`vexor-sdk/src/syscall_table.zig` is generated by `tools/sbpf-verify/gen-hashes.sh` from
`solana_sbpf::ebpf::hash_symbol_name` (0.27.0), over every name in Agave 4.5.0-rc.1
`syscalls/src/lib.rs`. Host tests assert that the comptime murmur3 in `syscall.zig` reproduces all 44
entries and that every name `sys.zig` binds is in the table. `murmur3_32` is a port of Vexor's
`vex_bpf/murmur3.zig` (`Murmur3_32.hashWithSeed(key, 0)`), written out so it does not depend on `std`
internals; the four known ids from Vexor's test (0x207559bd sol_log_, 0x11f49d86 sol_sha256,
0xd7449092 sol_invoke_signed_rust, 0x83f00e8f sol_alloc_free_) are tests too.

## The verify step

`vexor_sdk.installVerified(b, program, opts)` runs `tools/sbpf-verify` on the compiled `.so` and only
then installs it. `zig build verify` runs the same check. A failing program does not land in
`zig-out` and the build exits non-zero.

`tools/sbpf-verify` is a small Rust binary on Anza's `solana-sbpf` 0.27.0 (the version in the
Agave 4.5.0-rc.1 `Cargo.lock`), built `--offline` on Rust 1.99.1 (pinned by `rust-toolchain.toml`).
It does what Agave's deploy path does:

1. strict ELF parser (`Executable::from_elf`) with `reject_broken_elfs`, versions V3..=V3,
   `reject_unregistered_static_syscalls`;
2. `RequisiteVerifier` over the bytecode;
3. an independent scan: every static syscall hash must map to a name that is registered under the
   chosen profile (`testnet` by default, `all` for a local validator), and no `call -1`
   (unresolved extern: v3 does no relocation).

Options: `-Dsbpf-verify=<path>` for a prebuilt checker; `VerifyOptions.profile`/`.enable`.
CLI: `sbpf-verify [--profile testnet|all] [--enable n,..] [--disable n,..] [--list] [--hashes] a.so ...`.

`tools/sbpf-verify/selftest.sh` checks the gate end to end: hello (v3) installs, a v0 `.so` is
rejected, a program that calls a syscall through `extern fn` fails the build and installs nothing.

Not done: Vexor's own loader rules are not run as a second check; Anza's crate is the ground truth.
