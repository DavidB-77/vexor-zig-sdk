# BUILDING

How to build every artifact in this repo, and — importantly — **which of the two
Zig compilers** each step uses. Getting the compiler wrong is the single most
common failure here, so it is called out explicitly for every command.

> Operating discipline on the build box: every build/test command is pinned with
> `nice -n 19 ionice -c3 taskset -c 28-31` to stay off the live validator's hot
> cores. The pin is harmless anywhere else; keep it in the muscle memory.

---

## The two compilers (read this first)

| Compiler | Path | Version | Targets | Used for |
|---|---|---|---|---|
| **solana-zig** (patched fork) | `./solana-program-sdk-zig/solana-zig/zig` | 0.16.0 | `sbf-solana` (on-chain) **and** native | Building the on-chain `.so` programs (`hello/`, `examples/counter`, `examples/vault`) |
| **vanilla Zig** | `/home/davidb/zig-0.15.2/zig` | 0.15.2 | native only | Host unit tests (`vexor-sdk`) and the `zbpf` conformance runners (`conformance/`) |

The patched compiler is installed on demand (it is **not** vendored — the
`solana-zig/` directory is gitignored):

```bash
cd solana-program-sdk-zig
nice -n 19 ionice -c3 taskset -c 28-31 ./install-solana-zig.sh   # -> ./solana-zig/ (Zig 0.16.0)
cd ..
```

### Why two compilers, and the one place it bites the SDK

`zbpf` (Vexor's standalone VM, used by the conformance runners) targets **vanilla
0.15.2**, while the on-chain programs must be built by the **0.16 solana-zig**
fork. The two are ABI-incompatible as host toolchains, so they are never
co-compiled — the conformance runners load a pre-built `.so` and pin the
program-id / PDA constants offline instead of importing the SDK.

The 0.16 fork also **removed `@Type`-for-structs and added `@Struct`**, while
0.15.2 has only `@Type`. The comptime `Accounts(schema)` generator needs to
reify a struct type and therefore needs *both* spellings — but the two builtins
cannot coexist in one source file (the invalid-builtin error fires at AstGen,
even in an untaken `comptime` branch). The fix:

- `vexor-sdk/src/reify_type.zig`   — the `@Type` implementation (0.15.2).
- `vexor-sdk/src/reify_struct.zig` — the `@Struct` implementation (0.16).
- `vexor-sdk/build.zig` reads `@import("builtin").zig_version` **of the building
  compiler** and wires the matching file in under the import name
  `account_reify`; `accounts.zig` imports that one name and stays
  version-agnostic.

Because `build.zig` runs under whichever compiler invoked it, the selection is
automatic: host tests (0.15.2) get `reify_type.zig`, and the example-program
builds (0.16, which pull `vexor-sdk` in as a dependency) get `reify_struct.zig`.

---

## 1. `hello/` — the Phase-A minimal program (solana-zig)

```bash
cd hello
nice -n 19 ionice -c3 taskset -c 28-31 ../solana-program-sdk-zig/solana-zig/zig build --summary all
readelf -h zig-out/lib/hello_zig.so | grep Machine        # expect 0x107 (EM_SBF)
```

## 2. `examples/counter` and `examples/vault` — real SDK programs (solana-zig)

Both import `vexor-sdk` (which transitively imports the base `solana_program_sdk`)
and compile to an sBPF `.so`.

```bash
ZIG=../../solana-program-sdk-zig/solana-zig/zig

cd examples/counter && nice -n 19 ionice -c3 taskset -c 28-31 $ZIG build && cd ../..
cd examples/vault   && nice -n 19 ionice -c3 taskset -c 28-31 $ZIG build && cd ../..

readelf -h examples/counter/zig-out/lib/counter.so | grep Machine   # 0x107 (EM_SBF)
readelf -h examples/vault/zig-out/lib/vault.so     | grep Machine   # 0x107 (EM_SBF)
```

The solana-zig backend prints a handful of `'-store-imm'/'-jmp-ext' is not a
recognized feature` warnings during the sBPF link — these are benign backend
feature-flag notes, **not** errors; the build exits `0` and the `.so` is valid.

### Keeping `conformance/` fixtures in sync

The conformance runners load `conformance/counter.so` and `conformance/vault.so`.
Whenever you rebuild an example program, refresh its fixture copy:

```bash
cp examples/counter/zig-out/lib/counter.so conformance/counter.so
cp examples/vault/zig-out/lib/vault.so     conformance/vault.so
```

## 3. `vexor-sdk` host tests (vanilla 0.15.2)

`zig build test` is the **canonical host-test entry point** (see `TESTING.md`):

```bash
cd vexor-sdk
nice -n 19 ionice -c3 taskset -c 28-31 /home/davidb/zig-0.15.2/zig build test --summary all
```

## 4. `conformance/` — dual-oracle runs through zbpf (vanilla 0.15.2)

Depends on `zbpf` at `../../zbpf` (path dependency in `conformance/build.zig.zon`).

```bash
cd conformance
ZIG=/home/davidb/zig-0.15.2/zig
nice -n 19 ionice -c3 taskset -c 28-31 $ZIG build conformance   # runs EVERY example .so
# or individually:
nice -n 19 ionice -c3 taskset -c 28-31 $ZIG build run-counter   # (alias: `run`)
nice -n 19 ionice -c3 taskset -c 28-31 $ZIG build run-vault
```

Each runner asserts `r0 == success`, the expected account mutation, **and** a
checked-in exact compute-unit anchor (`counter = 1776`, `vault = 1793`), plus a
negative-path return-code check (unsigned authority -> `8 << 32`). A drift
in any of those fails the build — see `TESTING.md`.

## 5. `zig build idl` — emit + validate the IDLs (vanilla 0.15.2)

Run from the **repo root** with vanilla 0.15.2. IDL generation is an off-chain
activity (it produces JSON, not a program), so it uses the host compiler — the
same one as the unit tests, which is also the one with `@Type`-based struct
reification.

```bash
cd /home/davidb/zig-solana-sdk-spike
nice -n 19 ionice -c3 taskset -c 28-31 /home/davidb/zig-0.15.2/zig build idl
# -> examples/counter/idl.json, examples/vault/idl.json  (regenerated + validated)
```

The root `build.zig` builds the generic `tools/idlgen.zig` once per example (with
the `program` module aliased to that example's `main.zig`), then runs it to
regenerate `examples/<name>/idl.json` in the source tree and cross-check the
emitted JSON against the program's comptime manifest. The run has side effects
(it writes into the repo) but is idempotent — a clean tree stays clean.

> **Why the host compiler can import an on-chain program.** The vendored SDK's
> PDA path references `builtin.cpu.arch == .sbf`, an enum member vanilla 0.15.2
> does not have; a non-test native binary that pulled it in would not compile.
> The example programs therefore gate their sBPF `entrypoint` **export** on
> `builtin.output_mode == .Lib` (see `examples/*/src/main.zig`). When the IDL
> generator imports a program as an *executable* (`.Exe`), the export — and the
> sbf-gated dispatch it would drag in — is omitted, so only the pure-data
> `program_idl` manifest is walked. The emitted on-chain `.so` is byte-identical
> either way (the exported `entrypointImpl` body is unchanged), so the CU anchors
> are unaffected. The repo-root `zig build test` also runs the host unit suite as
> a convenience.

Optional client-side smoke (needs `node`; installs nothing):

```bash
nice -n 19 taskset -c 28-31 node tools/idl_smoke.mjs examples/counter/idl.json examples/vault/idl.json
```

---

## Build order for a clean-tree reproduction

```bash
# 0. patched compiler
(cd solana-program-sdk-zig && ./install-solana-zig.sh)
# 1. example programs (0.16) -> .so
(cd examples/counter && ../../solana-program-sdk-zig/solana-zig/zig build)
(cd examples/vault   && ../../solana-program-sdk-zig/solana-zig/zig build)
# 2. refresh conformance fixtures
cp examples/counter/zig-out/lib/counter.so conformance/counter.so
cp examples/vault/zig-out/lib/vault.so     conformance/vault.so
# 3. host tests (0.15.2)
(cd vexor-sdk && /home/davidb/zig-0.15.2/zig build test)
# 4. conformance (0.15.2)
(cd conformance && /home/davidb/zig-0.15.2/zig build conformance)
# 5. IDL emit + validation (0.15.2, from repo root)
/home/davidb/zig-0.15.2/zig build idl
```
