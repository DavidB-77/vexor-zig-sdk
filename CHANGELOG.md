# Changelog

All notable changes to this project will be documented in this file.

Please follow the [guidance](#adding-to-this-changelog) at the bottom of this file when making changes.
The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/).
This project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

This repo is an exploratory spike, not a shipping SDK — `0.x` versions track
its phased development; `1.0.0` is reserved for a production-grade,
security-audited release with reproducible/verifiable builds. Entries here
stay at the level a downstream program author would notice (SDK API,
generated IDL shape, toolchain/build behavior); see the phase write-ups in
[`README.md`](./README.md) and [`PHASE-A-FINDINGS.md`](./PHASE-A-FINDINGS.md)
for full narrative detail.

## Unreleased

### SDK / build
- sBPF v3 target (`sbfTarget(.v3)`), static syscalls by murmur3 hash (`syscall.bind`), a v3
  linker script that rejects mutable globals, and `vexor_sdk.installVerified`, which installs a
  program only after Anza's loader and verifier accept it. `hello` and the examples build v3 by
  default; `-Dsbpf=v0` keeps the old output. See `docs/SBPF-V3.md`.
- Behavior change: `sdk.syscalls.remainingComputeUnits()` is a compile error on-chain unless the
  `vexor_sdk` dependency is built with `enable-remaining-cu` (the syscall is not active on testnet).
  `sol_blake3` and `sol_big_mod_exp` bindings are gated the same way.

## 0.6.0 — Phase F: runtime-arg-seeded PDAs, missing syscall bindings
### SDK
#### Changes
* The constraint DSL's `Seed` type gained an `.arg(name)` variant that
  references an instruction argument by name, resolved when the account is
  parsed or initialized — so a program can express `seeds = [.literal(...),
  .arg("epoch")]` and have `init`'s CPI signer-seeds assembly handle it,
  instead of hand-rolling PDA derivation and a manual signed CPI. The
  generated IDL emits the matching Anchor seed-kind shape for tooling that
  consumes it.
* Added bindings for three previously-missing syscalls: remaining
  compute-unit introspection, SHA-256, and Keccak-256, following the
  existing hashing-syscall binding pattern.
* Host test suite: 182 → 200 tests (18 new), verified in this repo's own
  test run.

## 0.5.0 — Phase E: Anchor-parity constraint DSL, SPL/Token-2022, zero-copy views
### SDK
#### Changes
* Added an Anchor-parity constraint DSL: `has_one`, `seeds`+`bump` as an
  enforced (not just declarative) constraint, `init`/`init_if_needed`,
  `zero`, `close`, `realloc`, and free-form `constraint = <expr>`.
* Added first-class SPL Token and Token-2022 bindings, including a
  Token-2022 TLV extension walker, with the two different `COption` tag
  widths used on the instruction-data vs. account-state wire formats
  encoded correctly.
* Added zero-copy account views (byte-offset accessors over raw account
  data) and a comptime-parameterized account-context type that lifts the
  previous fixed 64-account cap.
* Added Rust-style data-enum support to the Borsh and IDL layers.
* Fixed `Rent.get()` returning uninitialized memory when called off-chain
  (affected host tests only; on-chain behavior was unaffected), and fixed
  the vendored community SDK's own tests not being collected by either
  build entry point.
* Host test suite: 110 → 182 tests.

## 0.4.0 — Phase D: variable-length Borsh, the Codama client-generation gate
### SDK
#### Changes
* Added `Vec<T>`, `Option<T>`, and `String` support to the Borsh
  (de)serialization layer and the IDL type emitter, matching the reference
  Borsh wire format (length/tag prefixes) verified against the upstream
  Borsh specification. Fixed-size (de)serialization is unchanged and still
  zero-allocation; the new variable-length paths are separate entry points.
* Added a third example program (`memo`) exercising all three new wire
  types end-to-end through a real on-chain build.
* Proved, rather than merely designed for, downstream client generation:
  a Codama-based gate converts an emitted IDL into a generated TypeScript
  client and decodes real SDK-encoded bytes with it, asserting field
  equality.
* Host test suite: 79 → 110 tests (+31: Borsh variable-length coverage,
  IDL type-node mapping).

## 0.3.0 — Phase C: comptime Anchor-0.30 IDL generation
### SDK
#### Changes
* Added comptime-derived IDL generation in the modern Anchor 0.30+ shape,
  generated directly from each program's existing dispatch declarations
  (discriminators, argument structs, account schema, PDA seeds, error
  table) so the IDL cannot drift from the program's actual on-chain
  behavior the way a hand-written or macro-reparsed IDL can.
* Added a native Solana return-code model: SDK constraint errors map to
  the matching builtin error code, and program-defined errors map to the
  standard `Custom(n)` encoding at the conventional offset — the same
  table the generated IDL's error list publishes.
* Fixed a Borsh enum-encoding bug (an `enum(u8)` value was encoded at its
  full tag width instead of the Borsh-mandated single byte) found during
  IDL/client-framework compatibility research.
* A `zig build idl` step regenerates and validates each example program's
  IDL against its own source as a build gate.
* Host test suite: 58 → 79 tests.

## 0.2.0 — Phase B: the SDK layer (comptime account validation, Borsh, PDA, CPI)
### SDK
#### Changes
* Added the first original SDK code in this repo: a comptime-driven
  account-validation layer (the Anchor `#[account(...)]` analog) generating
  zero-overhead validation code per account schema — signer, writability,
  ownership, address, executable-flag, and data-discriminator constraints,
  each with an exact mapped error on violation.
* Added comptime-derived Borsh (de)serialization for fixed-size types, an
  entrypoint wrapper (typed dispatch + error-to-status-code mapping),
  ergonomic PDA find/create/verify helpers, and typed CPI `invoke`/
  `invokeSigned` wrappers.
* Added a stack-bounded integer-formatting helper, working around a
  Phase-A finding that Zig's generic `std.fmt` formatter overflows sBPF's
  4096-byte stack via its big-integer division routines.
* Added two example programs (`counter`, `vault`) and wired them through
  this project's own sBPF VM ([`zbpf`](https://github.com/DavidB-77/zbpf))
  as a dual-oracle conformance check — asserting exact result, account
  mutation, and compute-unit cost for each example, independent of
  whatever the real cluster reports.
* Host test suite: 58 tests (new).

## 0.1.0 — Phase A: Zig-to-sBPF feasibility spike
### Toolchain
#### Changes
* Established that a Zig program compiles to a valid, Solana-loadable sBPF
  shared object using the community-maintained patched Zig/LLVM toolchain
  and Zig source SDK, validated byte-for-byte at the ELF level (correct
  machine type, entry point, symbol table, and relocations).
* Vendored the community Zig Solana program SDK for evaluation (no
  modifications).
* Documented one toolchain gotcha: `std.fmt`-based formatted logging fails
  to build on-chain because of sBPF's small stack limit (see 0.2.0's
  stack-bounded logging fix).
* Assessed toolchain health (release cadence, upstream-Zig tracking,
  sibling packages) as healthy enough to build on.

<a name="adding-to-this-changelog"></a>
## Adding to this changelog
When you make a user-facing change (SDK API, generated IDL shape, or
toolchain/build behavior a downstream program author would notice), add a
bullet to the `## Unreleased` block at the top, under a matching subsystem
heading (e.g. `### SDK`, `### Toolchain`), inside `#### Breaking`,
`#### Deprecations`, or `#### Changes`. On release, the `## Unreleased`
block is renamed to the version number. Keep entries at the developer-facing
level; deep phase narrative and rationale belong in `README.md` /
`PHASE-A-FINDINGS.md`, not here.
