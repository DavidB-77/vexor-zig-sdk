# Phase-A Feasibility Spike — Zig → Solana sBPF SDK

**Date:** 2026-07-12
**Box:** live-validator host (heavy work core-pinned to 28-31; validator/vexor-next/forensics untouched)
**Question answered:** *Can we compile a Zig program to a Solana-loadable sBPF `.so` today, and what is the state of the community `solana-zig` toolchain?*

**Verdict: YES.** A hello-world Zig program was compiled to a valid sBPF `.so` (`e_machine = 263 / EM_SBF`, correct entrypoint, syscall relocations) using the community `solana-zig` compiler. Toolchain is **actively maintained** and healthy.

---

## 1. `solana-zig` toolchain — state, versions, how it works

### Two repos, two roles
- **`joncinque/solana-program-sdk-zig`** — the SDK (Zig source library: entrypoint, account model, CPI, PDA, logging, sysvars). This is the thing we would fork/contribute to.
- **`joncinque/solana-zig-bootstrap`** — a **patched Zig+LLVM compiler** that adds the Solana `sbf` backend. Ships prebuilt releases (~71 MB tarball). This is the thing that actually emits sBPF.

### How it produces sBPF (the mechanism)
- The bootstrap compiler patches LLVM/Zig to expose a new CPU arch `sbf` and OS tag `solana`, i.e. the target triple **`sbf-solana`**. Vanilla Zig does **not** have this (confirmed below).
- The SDK's `build.zig` exposes target queries:
  - `sbf_target`   → `.cpu_arch = .sbf, .os_tag = .solana`  (analogue of `cargo build-sbf`)
  - `sbfv2_target` → same, cpu_model sbfv2                    (analogue of `cargo build-sbf --arch sbfv2`)
  - `bpf_target`   → `.cpu_arch = .bpfel` (deprecated, `cargo build-bpf`)
- `linkSolanaProgram()` does the Solana-specific link: a custom **`bpf.ld` linker script** (PHDRS for text/rodata/data/dynamic; DISCARDs `.eh_frame`/`.gnu.hash`/`.hash`), `stack_size = 4096`, `pic = true`, `strip = true`, `link_z_notext = true`, and `entry = "entrypoint"`.
- **sBPF version is selected by `-mcpu`**: the compiler now exposes sbf CPU models **`generic` / `v1` / `v2` / `v3`** (i.e. sBPF v0…v3 are all targetable). Our default (`baseline`/generic) build produced a classic sBPF object (`R_BPF_64_64` relocations, `e_flags = 0x0`).
- Syscalls are `extern fn` shims left as **undefined dynamic symbols** (e.g. `sol_log_`), resolved by the VM's syscall table at load/run time — exactly like the Rust SDK.

### Maintenance state — HEALTHY / actively tracked
- SDK last commit **2026-07-04** ("Bump to Zig 0.16"). Steady release cadence, tags through **v0.18.0**.
- The maintainer rebases onto new upstream Zig releases within weeks:
  | SDK tag | `minimum_zig_version` |
  |---|---|
  | v0.16.3 | 0.14.0 |
  | v0.17.0 / v0.17.1 | **0.15.0** |
  | v0.18.0 (HEAD) | **0.16.0** |
- Compiler release used: **`solana-v1.53.0`** (keyed to platform-tools versioning — matches this box's `cargo-build-sbf` platform-tools **v1.53**). It ships **Zig 0.16.0**.
- Sister packages exist (base58, bincode, borsh, SPL, mpl-token-metadata — all under `joncinque/*`), and a full example repo `solana-helloworld-zig`.

### Version alignment vs our vanilla Zig 0.15.2
- We have vanilla **Zig 0.15.2** at `/home/davidb/zig-0.15.2/zig`.
- **You never build programs with vanilla Zig** — it has no `sbf` arch (see §2). You use the downloaded patched compiler, which is currently **Zig 0.16.0**.
- So the practical "gap" is one minor version between our vanilla (0.15.2) and their current compiler (0.16.0). It does **not** block anything: the patched compiler is self-contained. It only matters if we (a) want to build the SDK's *host-side* unit tests with our own Zig, or (b) fork the bootstrap and rebase it ourselves.

---

## 2. Did `hello.so` build? — YES. Exact recipe + ELF validation

### Recipe (reproducible)
```bash
# 1. Get the SDK + patched compiler (core-pinned on this box)
cd /home/davidb/zig-solana-sdk-spike
git clone https://github.com/joncinque/solana-program-sdk-zig
cd solana-program-sdk-zig
./install-solana-zig.sh            # downloads solana-v1.53.0 compiler -> ./solana-zig/ (Zig 0.16.0)

# 2. Minimal program (see hello/ in this repo)
#    src/main.zig:
#      const solana = @import("solana_program_sdk");
#      export fn entrypoint(_: [*]u8) callconv(.c) u64 {
#          solana.log.log("Hello world from Zig!");
#          return 0;
#      }
#    build.zig: resolveTargetQuery(solana.sbf_target), addLibrary(.dynamic),
#               solana.buildProgram(...), installArtifact(...)
#    build.zig.zon: path dependency on ../solana-program-sdk-zig

# 3. Build
cd /home/davidb/zig-solana-sdk-spike/hello
../solana-program-sdk-zig/solana-zig/zig build --summary all
#  -> zig-out/lib/hello_zig.so   (1376 bytes)
```
The underlying compile line the build system issues:
```
zig build-lib -fentry=entrypoint --stack 4096 -fstrip -fPIC -OReleaseFast \
  -target sbf-solana -mcpu baseline -z notext --script <bpf.ld> \
  -Mroot=src/main.zig -Msolana_program_sdk=.../src/root.zig -Mbase58=... -dynamic
```

### ELF validation of `hello_zig.so`
| Property | Value | Meaning |
|---|---|---|
| `e_machine` | **0x107 = 263 = EM_SBF** | Solana sBPF machine (EM_BPF=247 is the generic one; Solana uses 263) ✅ |
| `e_type` | DYN (shared object), static-pie | correct — programs are PIE shared objects ✅ |
| Entry point | `0x120` | start of `.text` ✅ |
| `entrypoint` sym | GLOBAL FUNC, 48 bytes, `.text` | required export present ✅ |
| `sol_log_` sym | GLOBAL, **UND** (undefined) | syscall shim, VM-resolved ✅ |
| `.rel.dyn` | 2 entries incl. `R_BPF_64_64` against `sol_log_` | sBPF dynamic relocations ✅ |
| Sections | `.text`(0x30) `.rodata` `.dynamic` `.dynsym` `.rel.dyn` | matches `bpf.ld` layout ✅ |
| `e_flags` | 0x0 | sBPF v0/generic (default; `-mcpu v1/v2/v3` selects newer) |

This is a well-formed, Solana-loadable program object. (Not deployed anywhere, per instructions.)

### One real gotcha found
- `solana.print("...", .{})` (the README's formatted-print) **fails to build**: Zig's `std.fmt` pulls in `compiler_rt` big-integer division (`__udivei4`/`__umodei4`, ~16 KB frame) which **overflows the 4096-byte sBPF stack frame** → hard compile error. Plain `solana.log.log("literal")` works. Formatted logging on-chain needs care (bounded int types / avoid the generic formatter path). Worth flagging as an SDK ergonomics/robustness item.

### Vanilla Zig 0.15.2 cannot do this
`/home/davidb/zig-0.15.2/zig build-lib -target sbf-solana …` → **`error: unknown architecture: 'sbf'`**. Vanilla exposes `bpfel`/`bpfeb` but not Solana's `sbf`. Confirms the patched bootstrap compiler is mandatory; there is no cheap vanilla-Zig path to a loadable Solana object today.

### Solana CLI present on box (noted, not used to deploy)
`solana 4.0.0-beta.7 (Agave)`, `solana-test-validator`, `agave-ledger-tool`, `cargo-build-sbf 4.0.0` (platform-tools **v1.53**). Available for a future Phase-A.2 conformance run (deploy hello.so to a *local* test-validator + run through Vexor's VM as dual oracle) — deliberately NOT done tonight.

---

## 3. Verdict: fork/contribute vs build-own

**Recommendation: CONTRIBUTE-on-top / soft-fork, do NOT build our own toolchain.**

- **Do not rebuild the compiler.** `solana-zig-bootstrap` is the hard, thankless part (patched LLVM sBPF backend, rebased per Zig release). It works, is maintained, and tracks platform-tools versions. Reinventing it burns the exact scarce resource (LLVM/backend time) with zero product differentiation. Consume its prebuilt releases; only fork it if the maintainer goes dark or we need an sBPF version they haven't shipped.
- **Fork/vendor the SDK layer** (`solana-program-sdk-zig` + borsh/bincode/SPL siblings) as our production base. It is small (~13 source files, ~50 KB) and MIT/Apache — a very tractable surface to harden, extend, and put our name on. This is where our sBPF/VM + comptime expertise actually differentiates (safety-by-comptime, CU determinism, dual-oracle conformance — the moat in the exploration doc).
- **Our unique edge remains intact:** Vexor's VM as a built-in conformance oracle (byte + CU diff vs real Agave) is orthogonal to the toolchain choice and is the thing no one else can offer.

Rationale in one line: **the community solved the *compiler* problem; the un-solved problem is a *production-grade SDK + tooling + conformance* — which is exactly the layer we should own.**

---

## 4. Top 5 gaps to a production SDK

(Relative to the exploration doc's Phase B–E "100% production" bar. The current SDK covers: entrypoint/deserialization, account model, allocator/heap, CPI (`sol_invoke_signed_c`), PDA (`create_program_address`/`try_find_program_address`), logging, clock/rent/slot_hashes sysvars, blake3/hash.)

1. **Serialization + safety-by-comptime layer (the Anchor-parity moat).** Borsh/bincode exist as separate `joncinque/*` repos but there is no unified, comptime-enforced account-validation model (auto signer/owner/discriminator/account-substitution checks). This is the single biggest adoption argument and it is absent. Also fix the `std.fmt`→bigint-div stack-overflow trap as part of a hardened, CU-bounded logging/format story.

2. **Syscall/sysvar completeness + sBPF-version tracking.** Current shims are a subset (~9 syscalls). Production needs the full modern set: keccak/secp256k1/poseidon/alt_bn128/curve ops, `sol_get_stack_height`, `sol_remaining_compute_units`, `get_epoch_schedule/epoch_rewards/last_restart_slot`, `set_return_data`/`get_return_data`, and a committed policy for tracking new syscalls each sBPF upgrade (v0→v3 selectable today; must stay current with each Agave feature-gate).

3. **IDL generation + client parity (make-or-break, Phase C).** No Codama/Anchor-compatible IDL emission → JS/TS (`@solana/web3.js`) and Rust clients/wallets/explorers cannot call our programs without hand-rolling. Most SDKs die here. Comptime is a genuine advantage (generate IDL from the program's comptime type info) but none of it is built.

4. **Test/conformance harness + dual-oracle wiring.** The SDK has a `program-test/` dir that shells out to Rust `solana-program-test`, but our differentiator — running the same program through **Vexor's VM AND Agave** and diffing byte + CU — is not wired. This is our unique conformance edge and needs to become the SDK's CI gate. LiteSVM/bankrun/`solana-test-validator` integration for fast local loops also missing.

5. **Production hardening: security audit + verifiable builds + SPL/Token-2022 bindings day-one.** No audit, no `solana-verify`-style reproducible-build support (table stakes for on-chain trust), and SPL Token / Token-2022(+extensions) typed bindings are a separate WIP repo, not first-class. Plus CU-determinism guarantees/benchmarks vs an equivalent Anchor program (the "lower fees" selling point) are unmeasured.

---

## 5. Files + commits written

Workspace: `/home/davidb/zig-solana-sdk-spike/` (git, local only — no GitHub).

- `solana-program-sdk-zig/` — cloned SDK snapshot (v0.18.0/HEAD, nested `.git` removed; downloaded `solana-zig/` compiler is gitignored).
- `hello/` — minimal working program: `src/main.zig`, `build.zig`, `build.zig.zon`, and built artifact `zig-out/lib/hello_zig.so` (the compiler + caches are gitignored; the `.so` is small, kept for reference).
- `PHASE-A-FINDINGS.md` — this document.

Commits are plain-message, no AI attribution (see `git log`).
