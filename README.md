# vexor-zig-sdk

**Phase-A feasibility spike for a production-grade Zig SDK for writing Solana on-chain
programs (compiled to sBPF).**

**Status: exploratory / testnet-grade / NOT production.** This repo is a spike, not a
shipping SDK. Phase A answered one narrow question, *"can we compile a Zig program to a
Solana-loadable sBPF `.so` today, and is the community toolchain healthy enough to build
on?"*, and the answer is **yes**. **Phase B built the first original SDK code on top of
that floor: [`vexor-sdk/`](./vexor-sdk), the ergonomic + comptime-safety layer**
(declarative comptime account validation, a typed entrypoint, Borsh, PDA/CPI helpers,
sBPF-safe formatting). **Phase C added comptime Anchor-0.30 IDL generation. Phase D added
variable-length Borsh (`Vec`/`Option`/`String`) and closed the "Codama can consume this"
gate. Phase E (this update) shipped the Anchor-parity constraint DSL
(`has_one`/`seeds`+`bump`/`init`/`close`/`realloc`/`zero`/`rent_exempt`/`constraint`),
first-class SPL Token + Token-2022 bindings, zero-copy account views, a comptime-parameterized
`ContextN(N)` that lifts the fixed 64-account cap, and Rust-style data-enum Borsh/IDL**, see
[Phase D](#phase-d-variable-length-borsh--the-codama-gate) below. Four example
programs (`counter`, `vault`, `memo`, `escrow`) and a live dual-oracle conformance run.
sBPF v3 support merged in [PR #2](https://github.com/DavidB-77/vexor-zig-sdk/pull/2) and is untagged.

See [Phase B: the vexor-sdk layer](#phase-b-the-vexor-sdk-layer) below.
Build and test instructions live in [`BUILDING.md`](./BUILDING.md) and [`TESTING.md`](./TESTING.md).
Security audit and reproducible/verifiable builds remain roadmap, not code, and are called
out honestly below.

If you only read one file, read [`PHASE-A-FINDINGS.md`](./PHASE-A-FINDINGS.md): it is the
authoritative spike writeup this README summarizes and links out from.

---

## Table of contents

- [1. What this is](#1-what-this-is)
- [2. Phase-A result: Zig → sBPF is proven](#2-phase-a-result-zig--sbpf-is-proven)
- [Phase B: the vexor-sdk layer](#phase-b-the-vexor-sdk-layer)
- [Testing and conformance](#testing-and-conformance)
- [3. The full Zig stack: dual-oracle conformance](#3-the-full-zig-stack-dual-oracle-conformance)
- [4. Quickstart: reproduce the spike](#4-quickstart-reproduce-the-spike)
- [5. Repo layout](#5-repo-layout)
- [6. Roadmap to a production SDK](#6-roadmap-to-a-production-sdk)
- [7. Honest positioning](#7-honest-positioning)
- [8. Attribution and license](#8-attribution-and-license)

---

## 1. What this is

Solana on-chain programs run in **sBPF** (Solana's fork of eBPF, a distinct machine type,
`e_machine = 263 / EM_SBF`, not to be confused with generic `EM_BPF = 247`). Today,
programs are written almost exclusively in Rust (`solana-program`, Anchor) or C. Zig is
attractive as a systems language for this niche (no hidden allocations, first-class
comptime metaprogramming, small/no runtime), but as of this spike there is no
production-grade, first-party way to write a Solana program in Zig.

This repo began with **Phase A**, which proved the toolchain and assessed whether
to build or vendor the SDK. The original SDK layer followed in Phase B. The project is
part of a broader "full Zig stack" ambition (see [§3](#3-the-full-zig-stack-dual-oracle-conformance)):

| Layer | Repo | Role | Status |
|---|---|---|---|
| Validator | [Vexor](https://github.com/DavidB-77/vexor) | Independent Zig Solana validator with a Zig sBPF VM | Offline during the Alpenglow rebuild, currently not voting |
| **sBPF VM (standalone)** | [`zbpf`](https://github.com/DavidB-77/zbpf) | Byte/CU-exact sBPF VM extracted from Vexor's validator, embeddable stand-alone (no Bank/AccountsDb/consensus) | Public, initial milestone (load+verify+execute one instruction; KAT'd against **this repo's** `hello_zig.so`) |
| Program-test harness | `vexor-program-test` | In-tree module of the Vexor validator monorepo; drives a `.so` + account snapshots through Vexor's VM and reports `r0`/logs/CU, headless | In-tree, initial milestone, not yet a standalone public repo |
| **This repo — Zig program SDK** | `vexor-zig-sdk` | Write Solana programs in Zig, compiled to sBPF | Exploratory SDK with an original `vexor-sdk/` layer built on a vendored SDK |

Phase A deliberately does the smallest possible thing: clone the community SDK, compile one
"hello world" program, and validate the output ELF byte-by-byte. It does **not** deploy
anything, does not modify the community SDK, and does not touch the Vexor validator, zbpf,
or vexor-program-test trees (this spike ran fully core-pinned to cores 28-31 to stay off the
live validator's cores, per the box's operating discipline).

---

## 2. Phase-A result: Zig → sBPF is proven

**Verdict: YES. A hello-world Zig program compiles to a valid, well-formed Solana sBPF
shared object using the community `solana-zig` toolchain.**

### The toolchain, in one paragraph

Vanilla Zig cannot target Solana. There are two moving pieces, both maintained by
`joncinque`:

1. **[`solana-zig-bootstrap`](https://github.com/joncinque/solana-zig-bootstrap)**: a
   patched **Zig + LLVM** compiler that adds a Solana-specific `sbf` CPU architecture and
   `solana` OS tag (target triple `sbf-solana`), i.e. the actual thing that emits sBPF
   machine code. This is the hard part; nobody should rebuild it (see [§7](#7-honest-positioning)).
2. **[`solana-program-sdk-zig`](https://github.com/joncinque/solana-program-sdk-zig)**:
   the Zig source SDK (entrypoint, account model, allocator, CPI, PDA, logging, sysvars)
   that a program actually imports, vendored into this repo at
   [`solana-program-sdk-zig/`](./solana-program-sdk-zig).

Vanilla Zig 0.15.2 was confirmed on this box to reject the target outright:

```
$ zig build-lib -target sbf-solana ...
error: unknown architecture: 'sbf'
```

The patched compiler (downloaded via `install-solana-zig.sh`, release `solana-v1.53.0`,
itself Zig 0.16.0) is mandatory; there is no cheap vanilla-Zig path to a loadable Solana
object today.

### What got built: `hello/`

[`hello/`](./hello) is a minimal Solana program:

```zig
// hello/src/main.zig
const solana = @import("solana_program_sdk");

export fn entrypoint(_: [*]u8) callconv(.c) u64 {
    solana.log.log("Hello world from Zig!");
    return 0;
}
```

built via a `build.zig` that resolves the SDK's `sbf_target` query, declares a dynamic
library artifact, and calls the SDK's `buildProgram()` helper to apply Solana's linker
script and PIE/strip/stack-size settings. The build produces
[`hello/zig-out/lib/hello_zig.so`](./hello/zig-out/lib/hello_zig.so), **1376 bytes**.

### ELF validation (re-verified against the artifact in this repo)

```
$ nice -n 19 taskset -c 28-31 readelf -h hello/zig-out/lib/hello_zig.so | grep Machine
  Machine:                           <unknown>: 0x107
```

`0x107 = 263 = EM_SBF`. `readelf` doesn't know Solana's private machine constant by name,
but the numeric value is exactly right; this is what distinguishes a Solana sBPF object from
a generic `EM_BPF` (247) one.

| Property | Observed value | Meaning |
|---|---|---|
| `e_machine` | `0x107` = 263 = `EM_SBF` | Solana sBPF machine type, confirmed |
| `e_type` | `DYN` (shared object) | correct — Solana programs are PIE shared objects |
| Entry point | `0x120` | start of `.text` |
| `entrypoint` symbol | `GLOBAL FUNC`, 48 bytes, in `.text`, `Ndx=1` | required export present |
| `sol_log_` symbol | `GLOBAL`, `UND` (undefined) | syscall shim — resolved by the VM's syscall table at load time, not linked at build time |
| `.rel.dyn` | 2 entries, incl. relocation against `sol_log_` (`R_BPF_64_64`-class) | sBPF dynamic relocations present and correctly typed |
| Sections | `.text` `.rodata` `.dynamic` `.dynsym` `.dynstr` `.rel.dyn` `.comment` `.shstrtab` | matches the SDK's custom `bpf.ld` linker script layout |
| `e_flags` | `0x0` | sBPF v0/generic (default `-mcpu=baseline`; this is the Phase A snapshot, `hello` and the examples now build as v3 by default, see [`docs/SBPF-V3.md`](./docs/SBPF-V3.md)) |

This is a well-formed, Solana-loadable program object. **It was not deployed anywhere.**
Phase A stopped at "the compiler produces a correct object," deliberately short of any
network or even local-validator interaction.

### The recipe (fully reproducible)

```bash
# 1. Clone the SDK + install the patched compiler (core-pinned to stay off hot cores)
cd zig-solana-sdk-spike
git clone https://github.com/joncinque/solana-program-sdk-zig
cd solana-program-sdk-zig
nice -n 19 taskset -c 28-31 ./install-solana-zig.sh    # downloads solana-v1.53.0 -> ./solana-zig/ (Zig 0.16.0)

# 2. hello/ already exists in this repo:
#    src/main.zig   — entrypoint calling solana.log.log()
#    build.zig       — resolveTargetQuery(solana.sbf_target), addLibrary(.dynamic),
#                       solana.buildProgram(...), installArtifact(...)
#    build.zig.zon   — path dependency on ../solana-program-sdk-zig

# 3. Build
cd zig-solana-sdk-spike/hello
nice -n 19 taskset -c 28-31 ../solana-program-sdk-zig/solana-zig/zig build --summary all
#  -> zig-out/lib/hello_zig.so
```

The underlying `zig build-lib` invocation the build system issues:

```
zig build-lib -fentry=entrypoint --stack 4096 -fstrip -fPIC -OReleaseFast \
  -target sbf-solana -mcpu baseline -z notext --script <bpf.ld> \
  -Mroot=src/main.zig -Msolana_program_sdk=.../src/root.zig -Mbase58=... -dynamic
```

### The one real gotcha found

`solana.print("...", .{})`, the SDK's formatted-print helper, **fails to build**. Zig's
`std.fmt` generic formatter pulls in `compiler_rt`'s big-integer division routines
(`__udivei4` / `__umodei4`, roughly a 16 KB stack frame) which blows through sBPF's
**4096-byte** stack limit, producing a hard compile error. Workaround used in `hello/`:
`solana.log.log("literal string")`, the plain, non-formatted logging path, works fine.
Formatted on-chain logging needs deliberate handling (bounded integer formatting, or
avoiding the generic `std.fmt` path entirely), flagged as an SDK ergonomics/robustness gap
in [§6](#6-roadmap-to-a-production-sdk).

### Toolchain health assessment

- SDK (`solana-program-sdk-zig`) most recent commit at time of writing ("Bump
  to Zig 0.16"); steady release cadence through tag **v0.18.0**.
- The maintainer rebases onto new upstream Zig releases within weeks of each Zig release
  (`v0.16.3`→Zig 0.14.0, `v0.17.x`→Zig 0.15.0, `v0.18.0`→Zig 0.16.0).
- Compiler release used here, `solana-v1.53.0`, matches this box's `cargo-build-sbf`
  platform-tools version (**v1.53**) and ships Zig 0.16.0, one minor version ahead of the
  box's vanilla Zig 0.15.2, which does not block anything since the patched compiler is
  self-contained.
- Sibling packages exist under the same maintainer namespace: base58, bincode, borsh, SPL,
  mpl-token-metadata, plus a fuller example repo, `solana-helloworld-zig`.
- Solana CLI tooling was present on the build box (`solana 4.0.0-beta.7 (Agave)`,
  `solana-test-validator`, `agave-ledger-tool`, `cargo-build-sbf 4.0.0`) but **not used**,
  reserved for a future Phase-A.2 local-deploy/conformance pass.

Full detail, including the sBPF-version-selection mechanism (`-mcpu generic/v1/v2/v3`) and
syscall-resolution model, is in [`PHASE-A-FINDINGS.md`](./PHASE-A-FINDINGS.md) §1-2.

---

## Phase B: the vexor-sdk layer

Phase A proved the compiler. **Phase B builds the developer-facing layer**, the part that
is actually a *product* rather than a feasibility check, as a new module,
[`vexor-sdk/`](./vexor-sdk), that **wraps and extends** the vendored community
`solana-program-sdk-zig` (it does not rewrite the toolchain). This is the Zig answer to
Anchor, with the key structural difference that everything Anchor does with proc-macros,
`vexor-sdk` does with **`comptime`**: inspectable, debuggable Zig, no macro expansion.

### What Phase B built (`vexor-sdk/src/`, ~660 LoC + tests)

| Module | Purpose |
|---|---|
| [`accounts.zig`](./vexor-sdk/src/accounts.zig) | **The headline.** `Accounts(schema)` — declarative, comptime-generated account validation (the Anchor `#[account(...)]` analog). |
| [`entrypoint.zig`](./vexor-sdk/src/entrypoint.zig) | `run(input, Program)` — hides the raw sBPF input-region parse, typed dispatch, and error→status-code mapping. |
| [`borsh.zig`](./vexor-sdk/src/borsh.zig) | Comptime-derived Borsh (de)serialization from a Zig type (ints/bool/enum/array/struct), no `std.fmt` bigint path. |
| [`pda.zig`](./vexor-sdk/src/pda.zig) | Ergonomic `find`/`create` + `deriveAndVerify` (runtime PDA-substitution guard). |
| [`cpi.zig`](./vexor-sdk/src/cpi.zig) | Typed `invoke`/`invokeSigned` + a `systemTransfer` convenience. |
| [`fmt.zig`](./vexor-sdk/src/fmt.zig) | Stack-bounded integer logging — the fix for the Phase-A `std.fmt`→`__udivei4` 4 KB-stack trap. |

### The comptime-safety mechanism (and the exploit it catches)

You declare a schema, an ordered list of named accounts, each carrying a `Constraint`
(`is_signer`, `is_writable`, `owner == <program>`, `address == <pubkey>`, `executable`, a
data `discriminator`). `Accounts(schema)` reifies a typed struct with one `Account` field
per entry and a `parse(ctx)` method **whose validation body is generated at compile time by
an `inline for` over the schema**. Because the schema is comptime, an account with no
constraints emits *no* branches and a signer account emits *exactly one*, the same
zero-overhead cost model as Anchor's generated code, but there is no reflection, allocation,
or dynamic dispatch at runtime. Each constraint maps to a distinct exploit class:

| Constraint | Exploit prevented | Error on violation |
|---|---|---|
| `is_signer` | missing signer check (the #1 Solana bug) | `MissingRequiredSignature` |
| `is_writable` | write to a read-only account | `AccountNotWritable` |
| `executable` | fake / non-program account | `InvalidAccountExecutableFlag` |
| `owner` | owner confusion | `InvalidAccountOwner` |
| `address` | account substitution | `InvalidAccountAddress` |
| `discriminator` | wrong-type / uninitialized account | `AccountDiscriminatorMismatch` |

> **Compiler note.** The struct reification needs `@Type` on vanilla Zig 0.15.2 (the
> host-test compiler) but `@Struct` on the 0.16 `solana-zig` fork (the on-chain compiler);
> the two builtins are mutually exclusive and can't share a file. `vexor-sdk/build.zig`
> selects `src/reify_type.zig` or `src/reify_struct.zig` by the building compiler's version
> and wires it in under one import name, so `accounts.zig` stays version-agnostic. Details
> in [`BUILDING.md`](./BUILDING.md).

The **deliberate safety violation is caught by a green unit test**
(`accounts.zig` → *"accounts: is_signer NEGATIVE, missing signer is rejected"*): a schema
requires a signer, an account is passed **without** its signature, and `parse` returns
`error.MissingRequiredSignature` at validation time instead of silently executing. This is
one row of an **exhaustive comptime-safety matrix**: every constraint above has both a
positive (valid account passes) and a negative (violation → the *exact* mapped error) test,
plus constraint combinations, multi-account schemas, and the zero-branch guarantee for
unconstrained accounts. `vexor-sdk`'s host test suite was **58/58 passing** at the end of
Phase B, **79/79** after Phase C added the IDL/errors layers, **110/110**
after Phase D added variable-length Borsh (`Vec`/`Option`/`String`) and its IDL
type nodes, **182/182** after Phase E added the constraint DSL, SPL/Token-2022
bindings, zero-copy views, `ContextN(N)`, data-enums, and the vendored-SDK tests now
collected, and **200/200** after Phase F; the full breakdown and the matrix table are in
[`TESTING.md`](./TESTING.md).

### The example programs: `examples/counter/` and `examples/vault/`

Two small but real programs exercise the whole layer, deliberately with **different
constraint sets** so together they cover the full surface:

- [`examples/counter/`](./examples/counter): `entrypoint.run` for dispatch, `borsh` for the
  instruction discriminant + payload, `Accounts(schema)` comptime validation (authority must
  sign; the counter account must be program-owned + writable), `pda.deriveAndVerify` as a
  runtime substitution guard (the counter must be the PDA `["counter", authority]`), a
  `cpi.systemTransfer` on the `fund` path, and `fmt.logKv` to log the new count without the
  bigint stack trap.
- [`examples/vault/`](./examples/vault): adds the **`discriminator` account constraint**: the
  vault account must carry the 8-byte `"VAULTV01"` account-type tag (the Anchor-style
  wrong-type / uninitialized guard) on top of signer/writable/owner, plus a typed
  System-Program transfer CPI on the `withdraw` path. Vault account layout is
  `[8-byte "VAULTV01"][u64 balance]`; `deposit` verifies the vault is the PDA
  `["vault", authority]` and advances the balance.

Both compile to valid sBPF objects (`readelf -h … | grep Machine` → `0x107 = 263 = EM_SBF`)
with the expected undefined syscall shims present (`entrypoint` FUNC, `sol_log_`,
`sol_try_find_program_address`, `sol_invoke_signed_c`).

### Dual-oracle conformance, made real, for both programs

[`conformance/`](./conformance) runs each exact `.so` through **`zbpf`, Vexor's own sBPF
VM** (§3), and asserts the result. This is the differentiator no Rust/Anchor stack offers,
because there is only one VM in that world; here the SDK's output is checked against the
same engine the validator votes with. `zig build conformance` runs both:

```
$ cd conformance && zig build conformance   # built with vanilla zig 0.15.2 (zbpf's target)
=== vexor-sdk counter.so through zbpf (Vexor VM) ===
success      = true
consumed_cu  = 1776 (exact)
  log: counter=5
  mutated f4.. new_state(LE) = 5 0 0 0 0 0 0 0
CONFORMANCE OK: counter 0 -> 5, exact CU = 1776
=== vexor-sdk vault.so through zbpf (Vexor VM) ===
success      = true
consumed_cu  = 1793 (exact)
  log: vault.balance=7
  mutated 58.. new_state = 86 65 85 76 84 86 48 49 7 0 0 0 0 0 0 0   # "VAULTV01" + balance=7
CONFORMANCE OK: vault balance 0 -> 7, exact CU = 1793
```

| Program | Instruction | Result | **Exact CU anchor** |
|---|---|---|---:|
| `counter` | `increment(5)` | count `0 → 5` | **1776** |
| `vault` | `deposit(7)` | balance `0 → 7`, `"VAULTV01"` tag preserved | **1793** |

r0 = 0 in both, the PDA account is mutated as expected, the `fmt.logKv` lines prove the
stack-safe formatter runs on-chain via `sol_log_`, and the VM reports an **exact** CU charge
(the number the live validator would bill). A CI gate fails on any drift in r0, mutation, or
CU. (`zbpf` targets vanilla Zig 0.15.2 while the SDK toolchain is the 0.16 fork, so the two
are not co-compiled; the program-id + PDA constants in each runner are derived offline with
the SDK, exactly as an off-chain client would, and are pinned honest by the reproducibility
KATs in `pda.zig`; see [`TESTING.md`](./TESTING.md).)

### What Phase B did *not* do (deferred to Phase C-E)

Unchanged from the roadmap in [§6](#6-roadmap-to-a-production-sdk); Phase B closes gap **#1**
(the comptime-safety + serialization layer) and lights up gap **#4** (dual-oracle
conformance, now a real passing run rather than "two artifacts that agree"). Still open:

- **Phase C: IDL generation + client parity** (gap #3): **now built, see
  [Phase C](#phase-c-comptime-idl-generation) below.**
- **Phase C: syscall/sysvar completeness + sBPF-version tracking** (gap #2).
- **Phase D: a deployed flagship program** (the counter is an example, not a product) and
  the CU-vs-Anchor benchmark that turns "1776 CU" into a published "cheaper than Anchor"
  claim.
- **Phase E: first-class SPL/Token-2022 bindings + the Anchor-parity constraint DSL +
  zero-copy views + `ContextN(N)` + data-enums: now built** (gap #5, the code half). What
  remains under gap #5 is the **security audit and reproducible/verifiable builds**, still
  open. `vexor-sdk` is testnet-grade exploratory code; **do not deploy it to mainnet**.
- Borsh `Vec`/`Option`/`String` (heap-backed, length-prefixed types) were queued here as
  Phase-C ergonomics work; **now built in Phase D, see [Phase D](#phase-d-variable-length-borsh--the-codama-gate) below.**
  A fuller CPI meta-builder remains open.

---

## Phase C: comptime IDL generation

Phase B made a `vexor-sdk` program *safe*. **Phase C makes it *callable***. It
closes roadmap gap **#3**, the single biggest adoption blocker for any
alternative-language Solana SDK. A JS/TS (`@solana/web3.js` / Solana Kit), Rust,
or wallet/explorer client cannot encode instructions for a program it did not
compile unless the program ships a machine-readable interface. Anchor emits a
JSON *IDL* from its Rust types; [Codama](https://github.com/codama-idl/codama)
fans that IDL out into typed clients in many languages. **Most alternative SDKs
die at exactly this gap.** Phase C emits the **Anchor 0.30+ IDL shape**
(`metadata.spec = "0.1.0"`), the modern interop lingua franca, and
deliberately does NOT emit the legacy pre-0.30 shape (a dead end). Phase C was
built against an internal framework-compatibility study and implements its
MUST-FIX list, including **two real wire-contract bugs found by the study
and fixed here** (below).

### The program is its own IDL (single source of truth)

Everything Anchor derives from proc-macros, `vexor-sdk` derives from **`comptime`**.
A program declares one manifest, `pub const program_idl: vexor.idl.Idl`, that
references the **same** dispatch inputs it already uses: the discriminator bytes
its dispatch checks, the `Args` Borsh structs, the `Accounts(schema)` validators
(whose retained `account_schema` supplies account names, `writable`/`signer`
flags, AND the declared PDA seeds), and the `program_errors` table its entrypoint
returns. [`vexor-sdk/src/idl.zig`](./vexor-sdk/src/idl.zig) **walks that manifest
entirely at comptime** and prints the JSON. Because every field comes from the
real dispatch inputs, and PDA seeds live *in the schema constraint*
(`pda_seeds`), never in a second hand-written description, the IDL cannot
silently drift from behavior, and a validation pass proves it (below). This is
the structural win over Anchor's lossy macro re-parse (the anchor #3947 seed-loss
failure class cannot happen here).

`zig build idl` (repo root, vanilla 0.15.2) regenerates and validates both
example IDLs:

```bash
$ zig build idl
idlgen: wrote examples/counter/idl.json (1268 bytes), validated 2 instruction(s) against source
idlgen: wrote examples/vault/idl.json   (1269 bytes), validated 2 instruction(s) against source
```

The emitted [`examples/counter/idl.json`](./examples/counter/idl.json), the
Anchor-0.30 shape: top-level `address` + `metadata{name,version,spec,description}`,
`accounts[]` as `{name, discriminator}` with layouts in `types[]`, `pubkey`
lowercase, and explicit `discriminator` byte arrays throughout:

```json
{
  "address":"Coun1er1111111111111111111111111111111111111",
  "metadata":{"name":"counter","version":"0.1.0","spec":"0.1.0","description":""},
  "instructions":[
    {"name":"increment","discriminator":[0],"accounts":[{"name":"authority","writable":false,"signer":true},{"name":"counter","writable":true,"signer":false,"pda":{"seeds":[{"kind":"const","value":[99,111,117,110,116,101,114]},{"kind":"account","path":"authority"}]}}],"args":[{"name":"amount","type":"u64"}]},
    {"name":"fund","discriminator":[1],"accounts":[{"name":"authority","writable":true,"signer":true},{"name":"counter","writable":true,"signer":false}],"args":[{"name":"lamports","type":"u64"}]}
  ],
  "accounts":[
    {"name":"CounterState","discriminator":[]}
  ],
  "types":[
    {"name":"CounterState","type":{"kind":"struct","fields":[{"name":"count","type":"u64"}]}}
  ],
  "events":[],
  "errors":[
    {"code":6000,"name":"MissingInstructionTag","msg":"instruction data was empty"},
    {"code":6001,"name":"BadInstructionTag","msg":"unknown instruction discriminant"},
    {"code":6002,"name":"CounterPdaMismatch","msg":"counter is not the PDA for this authority"},
    {"code":6003,"name":"CounterAccountTooSmall","msg":"counter account data is undersized"}
  ],
  "constants":[]
}
```

### The discriminator policy (two modes, one iron rule)

In 0.30+ IDLs the discriminator is **data, not implied**: a byte array on every
instruction and account, legal at any non-zero length (Anchor v1.x itself now
supports custom variable-length discriminators). The iron rule: **the IDL
publishes the ACTUAL bytes the on-chain code checks.**

| Mode | Instruction disc | Account disc | Who decodes it |
|---|---|---|---|
| **Anchor-sighash (recommended default for new programs)** | `sha256("global:<snake_ix>")[0..8]` via `idl.anchorInstructionDiscriminator(...)` | `sha256("account:<Ident>")[0..8]` via `idl.anchorAccountDiscriminator(...)` | everything, incl. legacy tooling that guesses the sighash convention |
| **Custom-tag (what the examples use)** | the 1-byte `enum(u8)` tag dispatch switches on (`increment = 0` → `[0]`) | an explicit ASCII tag (`"VAULTV01"` → `[86,65,85,76,84,86,48,49]`), or empty if untagged (`counter`) | IDL-driven clients — modern Anchor TS and Codama both honor the IDL's explicit bytes and do NOT recompute a sighash |

The sighash helpers are comptime and KAT-tested against verified Anchor vectors
(`"global:initialize"` → `[175,175,109,31,13,152,155,237]`). Whichever mode, the
manifest declares the bytes **from the same constant the runtime checks**
(`&.{@intFromEnum(Tag.increment)}`): one policy, three consumers (dispatch
check, account writer, IDL). Custom-tag caveat: legacy tooling that *guesses*
the sighash convention cannot decode a custom-tag program; clients must be
generated from this IDL. (Also note `increment`'s tag is the single byte `0`,
honest, but all-zero; new programs should prefer sighash mode or a non-zero tag.)

### Two real bugs found by the framework study, fixed in this phase

1. **Borsh enum width.** The Borsh spec (and borsh-rs, hence Anchor) serializes
   an enum as a **1-byte ordinal ALWAYS**; `borsh.zig` previously encoded the
   Zig tag-type width (`enum(u32)` → 4 bytes, not Borsh). Fixed: `enum(u8)`
   encodes as exactly 1 byte, and any wider tag is a **`@compileError`**, loud,
   never a silent mis-encode. (The examples always used `enum(u8)`, so nothing
   on-chain changed.) Regression-tested.
2. **Return-code encoding.** The entrypoint returned a flat `1` on any error,
   which clients decode as a bogus `Custom(1)`. Fixed with the native model
   ([`vexor-sdk/src/errors.zig`](./vexor-sdk/src/errors.zig), codes verified
   against `solana-program-error` v3.0.1): SDK constraint errors → the matching
   **builtin `(code) << 32`** (`MissingRequiredSignature` → `8<<32`,
   `NotEnoughAccountKeys` → `11<<32`, `InvalidAccountOwner` → `23<<32`, ...);
   program errors → **6000-offset `Custom(n)`** in the low 32 bits (`Custom(0)`
   → `1<<32`), declared once as `pub const program_errors` on the Program type,
   the SAME table the IDL's `errors[]` publishes. Proven end-to-end through the
   real VM: the conformance suite now runs a **negative case** (unsigned
   authority) and asserts `r0 == 8<<32` through zbpf.

### Type mapping, and the one subtlety

Zig types map to IDL type tokens at comptime: `u8..u128`/`i8..i128`, `bool`,
`PublicKey → "pubkey"` (lowercase, 0.30 renamed it), `enum(u8) → "u8"`, nested
`struct → {"defined":{"name":"Foo"}}`, and fixed arrays `[N]T → {"array":[<T>,N]}`.
**`[N]u8` maps to an `array`, not the IDL `"bytes"` type**, on purpose:
`"bytes"` is a Borsh `Vec<u8>` (4-byte length prefix + data), while a Zig `[N]u8`
is a *fixed*, unprefixed N-byte array, so emitting `"bytes"` would tell a client
to length-prefix and corrupt the layout. Any type the SDK's Borsh layer cannot
encode raises a `@compileError` naming the type: unsupported types are **loud,
never silently skipped**. Field order = Borsh order = Zig declaration order.

### Proving interop (the whole point)

Three independent checks tie the IDL to real behavior:

1. **12 host unit tests** (`idl.zig`, under `zig build test`) emit a representative
   program, parse it back with the real `std.json`, and assert every field
   against the source: the 0.30 shape markers (spec, no legacy keys),
   `discriminator` == the dispatch bytes, `writable`/`signer` == the comptime
   `account_schema`, PDA seeds == the schema's `pda_seeds`, arg names/types ==
   the Borsh struct (full primitive coverage + the `[N]u8`→array rule),
   `accounts[]`/`types[]` split, 6000-offset errors, and the sighash KATs.
2. **`zig build idl` is itself a gate**: [`tools/idlgen.zig`](./tools/idlgen.zig)
   re-parses the JSON it writes for each **real** example and fails the build on
   any mismatch against that program's dispatch inputs (including the Codama
   structural rule that every `accounts[]` entry has a `types[]` node). A program
   whose IDL would lie cannot produce an `idl.json`.
3. **A `node` smoke** ([`tools/idl_smoke.mjs`](./tools/idl_smoke.mjs), built-in
   JSON only, installs nothing) parses both IDLs from the *client's* side and
   asserts the 0.30 fields a TS client needs to encode an instruction.

### What Phase C does not (yet) do: Phase C.2 / D queue

Called out so the emitted IDL's scope is not overstated:

- **Codama consumption is NOT yet gated.** ~~The IDL is Anchor-0.30-*shaped*,
  but no Codama toolchain runs in this repo~~, **now built, see
  [Phase D](#phase-d-variable-length-borsh--the-codama-gate) below**
  (`tools/codama-gate`).
- ~~**Variable-length Borsh** (`Vec`/`Option`/`String`/data-enums with exact
  prefix widths), the biggest remaining wire gap; today these
  `@compileError`.~~ **`Vec`/`Option`/`String` now built in Phase D** (data-enum
  variants, i.e. Rust-style `enum Foo { A(u32), B { x: u8 } }`, remain a
  separate, deferred gap, see Phase D's own "not done" list below).
- **Events** (`events[]` is emitted empty; the self-CPI / `set_return_data`
  event path is queued).
- **Enum args as `defined` IDL types** with variants (today `enum(u8)` maps to
  `"u8"` on the wire, which is layout-correct but loses variant names).
- **Schema-enforced PDA seeds**: `pda_seeds` is declarative metadata in Phase C
  (the runtime guard is still the handler's `deriveAndVerify`); a future phase
  turns it into an enforced `seeds`+`bump` constraint that subsumes the manual
  call (part of the Anchor-parity constraint DSL, **now built in Phase E**; see the
  Phase D queue section, all delivered).
- A generated TS/Rust client checked into the repo (the Codama gate renders one
  into a gitignored scratch dir as part of its proof, but nothing is committed).

---

## Phase D: variable-length Borsh + the Codama gate

Phase C's IDL emitter could describe a program but not one with any of the
instruction shapes real programs actually use: almost every non-trivial Anchor
program has a `String` (name/memo/URI), a `Vec<T>` (a list of amounts,
pubkeys, or nested records), or an `Option<T>` (an optional referrer/authority)
somewhere in its args or account state, and `borsh.zig` `@compileError`'d on
all three. Phase D closes that gap and, with it, proves the previously
"designed-for, not proven" Codama consumption claim.

### The wire format, and the Zig-type mapping

Verified against the Borsh reference specification
(`github.com/near/borsh`, `README.md`, the same rules borsh-rs, and hence
Anchor, implement):

| Borsh construct | Wire format | Zig type this SDK uses |
|---|---|---|
| `Vec<T>` (`T != u8`) | `u32` LE count, then each element in sequence | `[]const T` / `[]T` (any slice) |
| `Vec<u8>` / `bytes` | `u32` LE count, then raw bytes | `[]const u8` / `[]u8` |
| `String` | `u32` LE **byte**-length, then UTF-8 bytes (wire-identical to `Vec<u8>`) | `borsh.String` (`struct { bytes: []const u8 }`) — a distinct nominal type so the IDL mapper can tell it apart from a raw `Vec<u8>` and emit `"string"` instead of `"bytes"` |
| `Option<T>` | `u8` tag (`0`=None, `1`=Some), then `T` iff Some | `?T` — Zig's native optional, no wrapper needed |

`serializedSize`/`serializeInto`/`serializeAlloc`/`deserializeAlloc` are the
new entry points (`vexor-sdk/src/borsh.zig`); `sizeOf`/`serialize`/
`deserialize` (Phase B/C) are **unchanged**: still zero-allocation, still
fixed-size only, and now `@compileError` by name if handed a type containing
any `Vec`/`Option`/`String`, pointing at the new API instead of falling
through to a generic "unsupported type" message.

### The allocation story (on-chain buffer-based, matching the repo idiom)

Decode is allocation-free wherever it can be: `[]const u8`/`String` decode as a
**zero-copy borrowed slice into the input buffer**, the same idiom
`Account.data()` already uses, proven by a test that checks pointer identity,
not just value equality. `?T` costs only the 1-byte tag. The one case that
truly allocates is `Vec<T>` where `T != u8` (Borsh decodes structs
field-by-field, not by reinterpreting raw bytes, so a fresh `[]T` is needed);
on-chain, pass the base SDK's existing bump allocator
(`sol.allocator.allocator`, 32 KB fixed region at `0x300000000`), see
`examples/memo`. A `Vec<T>` length prefix is bound-checked against a
comptime-known per-element minimum size **before** any `allocator.alloc` call,
so a corrupt/malicious oversized length prefix is rejected as `BorshTruncated`
without ever reaching the allocator. The module doc comment in `borsh.zig`
documents one honest limit: a decode failure partway through nested
allocations (e.g. `Vec<Vec<u8>>`) does not individually free earlier elements,
harmless on-chain (the VM discards its whole heap region when the
instruction ends, success or failure) but something host callers using a
leak-detecting allocator should wrap in an arena.

### The IDL side

`idl.zig`'s type mapper grew four cases, mirroring the Codama Anchor-bridge
node encodings the framework study's §5b predicted (`sizePrefixTypeNode`+u32-LE
for Vec/bytes/string, `arrayTypeNode`+`prefixedCountNode` for a typed `Vec`,
`optionTypeNode`+u8-tag for `Option`), confirmed against the REAL
`@codama/nodes-from-anchor` package, not just the spec doc (see the Codama gate
below): `[]const T` (`T != u8`) → `{"vec": <T>}`; `[]const u8` → `"bytes"`;
`borsh.String` → `"string"`; `?T` → `{"option": <T>}`. These compose: a
`[]const ?u32` field emits `{"vec":{"option":"u32"}}`, tested explicitly.

### `examples/memo`: the new surface, end to end, on the real dispatch path

A third example program (alongside `counter`/`vault`), added specifically to
exercise Phase D on-chain rather than only in host unit tests. `post_memo`
decodes one instruction-args struct combining all four new shapes,
`text: String`, `tags: []const u8`, `scores: []const u32`, `referrer:
?PublicKey`, via a single `vexor.borsh.deserializeAlloc` call, then folds the
result into a small fixed-size account record (account `init`/`realloc`
constraints are a separate, still-queued Phase-D item, see below, so the raw
variable-length payload isn't stored verbatim). It compiles to a real,
loadable sBPF `.so` via the solana-zig toolchain (`readelf -h ... | grep
Machine` → `0x107`, `EM_SBF`, same as `counter`/`vault`), proving the whole
decode path, not just the host `zig build test` suite, targets the actual
on-chain compiler. (It does not yet have a `zbpf` conformance runner/CU anchor
like `counter`/`vault`, a cheap follow-on, not required to close the
variable-length-Borsh gap itself.)

### The Codama gate: the "designed-for, not proven" claim, now proven

Phase C's roadmap named the exact acceptance bar and left it explicitly
unbuilt: "pipe `idl.json` through `@codama/nodes-from-anchor`
`rootNodeFromAnchor()` → `renderers-js` in CI and decode a real account with
the generated client." `tools/codama-gate/` (node/npm, deliberately **not**
wired into `zig build`) builds exactly that, scoped to `examples/memo`'s new
types, against the real, current upstream packages
(`@codama/nodes-from-anchor@1.5.2`, `@codama/renderers-js@2.3.0`,
`codama@1.9.0`, verified against the latest versions on the npm registry
at time of writing):

1. **Structural**: `rootNodeFromAnchor(examples/memo/idl.json)` produces
   exactly the node shapes predicted above for every new type token.
2. **Renders**: `renderVisitor` renders a full Solana Kit (`@solana/kit`) TS
   client from the converted root node without throwing.
3. **Decodes real bytes**, the strongest check: `tools/codama_fixture.zig` (a
   small host tool) writes a real Borsh-encoded byte buffer using THIS SDK's
   own `vexor.borsh.serializeAlloc`; `decode-check.mts` decodes those exact
   bytes with the **Codama-generated** `getPostMemoInstructionDataDecoder()`
   and asserts every field (`text`, `tags`, `scores`, `referrer`) matches.
   Zig-encoded bytes, decoded by Codama-generated JS, values equal, proven,
   not designed-for. All three checks passed
   (`codama-gate: ALL CHECKS PASSED`).

Run it: `zig build codama-fixture && cd tools/codama-gate && npm install &&
npm run gate`, see [`BUILDING.md`](./BUILDING.md) §6 for the full walkthrough.

### Gates

| Layer | Before Phase D | After Phase D |
|---|---:|---:|
| Host unit tests (`zig build test`) | 79/79 | **110/110** (+31: 25 Borsh, 6 IDL) |
| `zig build idl` (examples validated) | 2 (counter, vault) | **3** (+ memo) |
| Dual-oracle conformance (`zig build conformance`) | counter 1776 CU, vault 1793 CU | **unchanged** (Phase D touched neither program) |
| Codama consumption | designed-for, not proven | **proven** (`tools/codama-gate`, 3/3 checks) |

### Phase D's carried-forward queue, now delivered in Phase E

The framework-compatibility study's §4 "Phase D (flagship + SPL)" list was
broader than the variable-length-Borsh P0 Phase D closed. **Phase E shipped the
rest** (each was its own significant unit of work):

- ✅ **Anchor-parity constraint DSL**: `has_one`, `seeds`+`bump` as an *enforced*
  constraint (no longer declarative-only), `init`/`init_if_needed`, `zero`,
  `close`, `realloc`, `rent_exempt`, `constraint = <expr>`. Error band 5000+.
- ✅ **SPL Token + Token-2022(+extensions) bindings**: `token.zig` with
  `MintView`/`AccountView` and a Token-2022 TLV extension walker. (Discovered +
  encoded correctly: SPL `COption` is a **4-byte** tag in account STATE vs a
  **1-byte** tag in instruction data, the two paths are separate.)
- ✅ **Zero-copy accounts**: `zero_copy.zig` `View(T)` byte-offset accessors +
  `pod_layout.zig`; and `ContextN(N)` lifts the fixed `[64]Account` cap
  (`Context` = `ContextN(64)` alias; `TooManyAccounts` check).
- ✅ **Data-enum Borsh/IDL support**: Rust-style `union(enum)` data-enums, with
  IDL enum nodes corrected against the real otter-sec/anchor spec.
- **Still open:** a `run_memo.zig` zbpf conformance runner + checked-in CU anchor
  for the newer examples (matching `counter`/`vault`); Token-2022 extension
  accessors beyond `ImmutableOwner`; and the security audit / reproducible builds.

Two fixes also landed in Phase E's vendored base: `Rent.get()` returned
uninitialized stack memory off-chain (host tests overflowed), now returns
cluster-default rent with a `Rent.test_override` hook for program-test; and the
vendored `solana_program_sdk` module's own file-scope tests were never being
collected (Zig only gathers tests from a test binary's root module), both build
entry points now compile a second test binary for it.

---

## Testing and conformance

Two independent gates guard the repo, full details in [`TESTING.md`](./TESTING.md), build
mechanics in [`BUILDING.md`](./BUILDING.md):

- **Host unit tests**: `zig build test` in [`vexor-sdk/`](./vexor-sdk) (vanilla Zig 0.15.2)
  is the **canonical host-test entry point**: **200/200 passing** (also runnable from the repo
  root). Coverage: the exhaustive
  comptime-safety matrix (each of the six constraints × positive-pass + negative-exact-error,
  plus combinations, multi-account, and the zero-branch guarantee), Borsh round-trip of every
  fixed AND variable-length type (Phase D: `Vec`/`Option`/`String`, incl. nesting and negative
  tests) + the full malformed→error surface, PDA find/create/deriveAndVerify +
  wrong-bump/seed rejection + the fixture-reproducibility KATs, stack-safe `fmt` edge values,
  the `entrypoint` error→status mapping driven against a hand-built input region, and the
  Anchor-0.30 IDL emitter (incl. the Phase D `Vec`/`Option`/`String`/`bytes` type-node mapping).
- **Dual-oracle conformance**: `zig build conformance` in [`conformance/`](./conformance)
  runs every example `.so` through `zbpf` (Vexor's VM), asserting result + mutation + an
  **exact CU anchor** (`counter = 1776`, `vault = 1793`), plus a NEGATIVE run (unsigned
  authority) asserting the native builtin return code `8<<32` through the VM. Any drift
  fails the build. (Vault CU history: 1792 Phase B -> 1793 Phase C return-code model; unchanged
  by Phase D, which touched neither program.)
- **Codama gate** (Phase D, npm-based): `tools/codama-gate` pipes `examples/memo/idl.json`
  through the real `@codama/nodes-from-anchor` → `@codama/renderers-js`, then decodes a
  Zig-encoded Borsh byte buffer with the generated JS codec. See
  [Phase D](#phase-d-variable-length-borsh--the-codama-gate) above.

| Layer | Command | Compiler | Gate |
|---|---|---|---|
| Host unit tests | `cd vexor-sdk && zig build test` | vanilla 0.15.2 | 200/200 tests |
| Conformance | `cd conformance && zig build conformance` | vanilla 0.15.2 + zbpf | r0 + mutation + exact CU |
| Codama gate | `cd tools/codama-gate && npm run gate` | node/npm | 3/3 checks |

---

## 3. The full Zig stack: dual-oracle conformance

The reason this spike matters beyond "Zig can target Solana" is the pairing with a
**second, independent Zig-native sBPF execution engine**: [`zbpf`](https://github.com/DavidB-77/zbpf),
a standalone, byte/CU-exact sBPF VM extracted from the Vexor validator's own production
execution path (no Bank, no AccountsDb, no consensus: load a `.so`, feed it accounts and
instruction data, get back `r0`, logs, consumed compute units, and per-account mutations).

That gives a **dual-oracle conformance** loop that nobody else in the Zig-on-Solana space
currently offers:

```
   Zig source program
          │
          │  compiled by the same solana-zig toolchain this repo validates
          ▼
     hello_zig.so  ───────────────┬───────────────────────────┐
          │                       │                            │
          ▼                       ▼                            ▼
   real Solana runtime      zbpf (Vexor's VM,           (future) Agave's own
   (test-validator /            standalone)              solana-sbpf reference
    mainnet/testnet)                                        interpreter
          │                       │                            │
          └──────── diff r0, logs, per-account bytes, CU ──────┘
```

This is not hypothetical wiring: **`zbpf`'s own initial-milestone gate reuses `hello_zig.so`
built in this repo** as its known-answer test, asserting `r0 == 0`, the exact log line
`"Hello world from Zig!"`, and `consumed_cu == 105`, matching Vexor's in-tree
`vexor-program-test` harness output for identical inputs. The artifact this spike produced
is already load-bearing for the sibling VM project.

Why this is a real differentiator and not just novelty: any Zig program built against this
SDK can be executed through **two independently-implemented sBPF engines** (real Agave, and
Vexor's Zig VM) and the results diffed byte-for-byte and CU-for-CU. Catching a divergence
before it reaches mainnet, whether the bug is in the *program*, the *SDK*, or *either VM*,
is a CI-native conformance guarantee that Anchor/Rust-based tooling doesn't offer, because
there is only one VM implementation in that stack. See [§6 item 4](#6-roadmap-to-a-production-sdk)
for how this gets wired into CI (not done yet, today it's two artifacts that happen to
agree, not an automated gate).

---

## 4. Quickstart: reproduce the spike

Prerequisites: Linux or macOS, `git`, `curl`, and `readelf` (or `objdump`) if you want to
re-verify the ELF yourself.

```bash
# Clone this repo (if you're reading this from elsewhere)
git clone https://github.com/DavidB-77/vexor-zig-sdk.git
cd vexor-zig-sdk

# 1. Install the Solana-patched Zig compiler into solana-program-sdk-zig/solana-zig/
cd solana-program-sdk-zig
./install-solana-zig.sh
cd ..

# 2. Build the sample program
cd hello
../solana-program-sdk-zig/solana-zig/zig build --summary all

# 3. Inspect the result
ls -la zig-out/lib/hello_zig.so
readelf -h zig-out/lib/hello_zig.so | grep Machine   # expect 0x107 (EM_SBF)
readelf -s zig-out/lib/hello_zig.so                  # expect entrypoint + UND sol_log_
```

**Expected output:** a ~1.3 KB `.so`, `e_machine = 0x107`, a `GLOBAL FUNC entrypoint`
symbol, and an undefined `sol_log_` symbol with a matching `.rel.dyn` entry. Nothing is
deployed to any network by this recipe.

**Known gotcha (see [§2](#2-phase-a-result-zig--sbpf-is-proven)):** if you try
`solana.print("{d}", .{42})` or any `std.fmt`-based formatted logging, the build will fail
with a stack-overflow-class compiler error, because `std.fmt`'s generic formatter pulls in
big-integer division helpers that don't fit in sBPF's 4096-byte stack frame. Use
`solana.log.log("a plain string literal")` instead until the SDK grows a
stack-bounded formatting path.

---

## 5. Repo layout

```
zig-solana-sdk-spike/
├── README.md                    — this file
├── BUILDING.md                  — how to build every artifact (+ the two-compiler split)
├── TESTING.md                   — host tests + dual-oracle conformance + IDL validation, in full
├── PHASE-A-FINDINGS.md          — the authoritative spike writeup (read this for full detail)
├── build.zig(.zon)              — Phase C: root `zig build idl` (emit+validate IDLs) and `zig build test`;
│                                   Phase D: `zig build codama-fixture` (Codama-gate fixture)
├── tools/                       — Phase C: IDL generator + smoke; Phase D: Codama gate
│   ├── idlgen.zig               — generic host tool: emit each example's IDL + validate it against source
│   ├── idl_smoke.mjs            — node (built-in JSON) client-side IDL smoke, installs nothing
│   ├── codama_fixture.zig       — Phase D: host tool, writes a real Borsh-encoded byte buffer via this SDK's own serializeAlloc
│   └── codama-gate/             — Phase D: npm-based Codama rootNodeFromAnchor -> renderers-js -> decode gate (NOT wired into `zig build`)
│       ├── package.json         — pins @codama/nodes-from-anchor, @codama/renderers-js, codama (+ @solana/kit, tsx as devDeps)
│       ├── gate.mjs             — `npm run gate`: structural node-shape checks + render + spawns decode-check.mts
│       └── decode-check.mts     — decodes fixture.bin with the Codama-*generated* JS codec, asserts field equality
├── vexor-sdk/                   — Phase B: the ergonomic + comptime-safety SDK layer
│   ├── src/accounts.zig         — comptime Accounts(schema) validation (the headline); retains account_schema for the IDL
│   ├── src/idl.zig              — Phase C: comptime Anchor-0.30 IDL emission; Phase D: Vec/Option/String/bytes type nodes
│   ├── src/errors.zig           — Phase C: Solana-native return-code model (builtin <<32 + 6000-offset Custom)
│   ├── src/reify_type.zig       — struct reification via @Type (vanilla 0.15.2)
│   ├── src/reify_struct.zig     — struct reification via @Struct (0.16 solana-zig)
│   ├── src/entrypoint.zig       — run(input, Program) wrapper
│   ├── src/borsh.zig            — comptime-derived Borsh (de)serialization; Phase D: Vec/Option/String (serializedSize/serializeInto/serializeAlloc/deserializeAlloc)
│   ├── src/pda.zig              — PDA find/create + deriveAndVerify guard
│   ├── src/cpi.zig              — typed invoke/invokeSigned + systemTransfer
│   ├── src/fmt.zig              — sBPF-stack-safe integer logging
│   └── build.zig(.zon)          — module + `zig build test` (200/200 host tests); selects the reify file by compiler version
├── examples/counter/            — Phase B: real program (signer/owner/PDA/CPI); Phase C: program_idl manifest
│   ├── idl.json                 — Phase C: emitted IDL (checked in)
│   └── zig-out/lib/counter.so   — built sBPF object (EM_SBF), kept for reference/conformance
├── examples/vault/               — Phase B: second program (adds the discriminator constraint)
│   ├── idl.json                 — Phase C: emitted IDL (checked in; ASCII "VAULTV01" account discriminator)
│   └── zig-out/lib/vault.so     — built sBPF object (EM_SBF)
├── examples/memo/                — Phase D: third program — String/Vec<u8>/Vec<u32>/Option<pubkey> end to end
│   ├── idl.json                 — Phase D: emitted IDL (checked in; "string"/"bytes"/{"vec":"u32"}/{"option":"pubkey"})
│   └── zig-out/lib/memo.so      — built sBPF object (EM_SBF)
├── conformance/                 — Phase B: runs each example .so through zbpf (Vexor's VM)
│   ├── src/run_counter.zig      — `zig build run-counter` -> r0/logs/mutations/exact CU 1776 + negative-path return-code check
│   ├── src/run_vault.zig        — `zig build run-vault`   -> r0/logs/mutations/exact CU 1793
│   ├── counter.so               — the counter fixture the runner loads
│   └── vault.so                 — the vault fixture the runner loads
├── hello/                       — minimal working Zig Solana program (Phase A)
│   ├── src/main.zig             — entrypoint, calls solana.log.log()
│   ├── build.zig                — wires the SDK's sbf_target + buildProgram()
│   ├── build.zig.zon            — path-dependency on ../solana-program-sdk-zig
│   └── zig-out/lib/hello_zig.so — built artifact (1376 bytes), kept for reference/reuse
│       (compiler + build caches under hello/ are gitignored)
└── solana-program-sdk-zig/      — vendored snapshot of joncinque/solana-program-sdk-zig
    ├── src/                     — entrypoint, account, allocator, CPI, PDA, logging,
    │                              clock/rent/slot_hashes sysvars, blake3/hash, bpf glue
    ├── program-test/            — SDK's own Rust-shell-out test harness (not the Vexor one)
    ├── install-solana-zig.sh    — downloads the patched compiler to ./solana-zig/ (gitignored)
    └── LICENSE                  — Apache-2.0 (upstream, unmodified)
```

---

## 6. Roadmap to a production SDK

This spike proves the *floor*: the compiler works. Getting from here to a production-grade
SDK requires real, currently-unbuilt work. In priority order (mirrors
[`PHASE-A-FINDINGS.md`](./PHASE-A-FINDINGS.md) §4's "top 5 gaps", itself scoped against a
Phase B-E "100% production" bar from the broader exploration doc):

1. **Serialization + comptime safety layer, the Anchor-parity moat.** Borsh/bincode exist
   as separate `joncinque/*` packages, but there is no unified, comptime-enforced
   account-validation model (automatic signer/owner/discriminator/account-substitution
   checks, the thing that makes Anchor's `#[derive(Accounts)]` valuable). This is the
   single biggest adoption argument for a Zig SDK and it does not exist yet. Bundled with
   this: fix the `std.fmt` → bigint-division stack-overflow trap (§2/§4) as part of a
   hardened, CU-bounded logging/formatting story.

2. **Syscall/sysvar completeness + sBPF-version tracking.** The vendored SDK currently
   shims roughly nine syscalls. Production needs the full modern surface: keccak,
   secp256k1, poseidon, alt_bn128/curve ops, `sol_get_stack_height`,
   `sol_remaining_compute_units`, `get_epoch_schedule`/`epoch_rewards`/`last_restart_slot`,
   `set_return_data`/`get_return_data`, plus a committed policy for tracking newly-activated
   syscalls each time Agave ships an sBPF/feature-gate upgrade (v0→v3 is selectable today
   via `-mcpu`, but staying current is an ongoing cost, not a one-time build).

3. **IDL generation + client parity, make-or-break, Phase C. ✅ BUILT. Vec/Option/String +
   the Codama gate, Phase D. ✅ BUILT.**
   A comptime IDL emitter ([`vexor-sdk/src/idl.zig`](./vexor-sdk/src/idl.zig)) walks a
   program's manifest and emits an Anchor-0.30-shaped JSON IDL (`zig build idl`), so JS/TS
   (`@solana/web3.js`) clients, wallets, and explorers can call a Zig-built program without
   hand-rolled encoding. Zig's comptime turned out to be exactly the structural advantage
   expected: the IDL is generated from the program's own type information, cross-validated
   against its real dispatch. See [Phase C](#phase-c-comptime-idl-generation). Phase D closed
   the two items this section used to list as deferred: `Vec`/`Option`/`String` types are now
   built (`vexor-sdk/src/borsh.zig`), and the **Codama consumption gate**
   (`rootNodeFromAnchor()` → `renderers-js`, then decoding a real Zig-encoded byte buffer with
   the generated client) now runs and passes (`tools/codama-gate`), see
   [Phase D](#phase-d-variable-length-borsh--the-codama-gate). Still not shipped: a generated
   TS/Rust client checked into the repo (the gate renders one into a gitignored scratch dir as
   proof, but nothing is committed), and data-enum Borsh/IDL support.

4. **Test/conformance harness + dual-oracle wiring.** The upstream SDK ships a
   `program-test/` directory that shells out to Rust's `solana-program-test`. The
   differentiator described in [§3](#3-the-full-zig-stack-dual-oracle-conformance), running
   the same program through **both** Vexor's `zbpf` VM and real Agave, then diffing
   byte- and CU-for-CU, is not wired into this repo or into CI yet; today it's two
   artifacts (`hello_zig.so` here, `zbpf`'s KAT there) that happen to agree by construction,
   not an automated regression gate. LiteSVM/bankrun/`solana-test-validator` integration for
   fast local dev loops is also missing.

5. **Production hardening.** No independent security audit. No `solana-verify`-style
   reproducible/verifiable build support (table stakes for on-chain trust: anyone deploying
   a program should be able to prove the on-chain bytes match a public source tree). SPL
   Token / Token-2022 (with extensions) typed bindings exist only as a separate, early-stage
   `joncinque/*` repo, not as first-class citizens here. An Anchor-parity constraint DSL
   (`has_one`, enforced `seeds`+`bump`, `init`/`close`/`realloc`) and zero-copy accounts are
   also still open, see [Phase D's "not done" list](#what-phase-d-does-not-yet-do--carried-forward-phase-d-queue).
   Compute-unit-determinism guarantees and benchmarks against an equivalent Anchor program,
   the "this could be cheaper" pitch, are entirely unmeasured.

Of the above, item **#3 (IDL generation, then variable-length Borsh + the Codama gate) is now
built**, see [Phase C](#phase-c-comptime-idl-generation) and
[Phase D](#phase-d-variable-length-borsh--the-codama-gate); items #1-2 in part landed with
Phase B (the comptime-safety layer and `std.fmt` fix). The rest, syscall completeness,
dual-oracle CI wiring, the constraint DSL, SPL bindings, and production hardening (#4-5), is
not started in this repo today. This README
exists to make that boundary explicit, not to imply otherwise.

---

## 7. Honest positioning

**`solana-program-sdk-zig` already exists and works.** This spike's contribution is not
"discovering that Zig can target Solana": `joncinque`'s toolchain already proved that, is
actively maintained, and tracks upstream Zig releases responsibly. Framing this project as
a novel toolchain would be dishonest.

The recommendation coming out of Phase A (detailed in
[`PHASE-A-FINDINGS.md`](./PHASE-A-FINDINGS.md) §3) is:

- **Do not rebuild the compiler.** `solana-zig-bootstrap` (the patched LLVM/Zig sBPF
  backend) is the hard, thankless, and already-solved part of this problem. It tracks
  `platform-tools` versioning and gets rebased onto new Zig releases within weeks.
  Reinventing it burns scarce LLVM-backend expertise for zero product differentiation.
  Consume its prebuilt releases; only fork it if the maintainer goes dark or a needed sBPF
  version isn't shipped.
- **Vendor/contribute to the SDK layer**, not replace it. `solana-program-sdk-zig` plus its
  sibling packages (borsh/bincode/SPL/mpl-token-metadata) is small (~13 source files under
  `src/`, tens of KB) and permissively licensed, a tractable surface to harden and extend.
  This is where a comptime-safety layer, syscall completeness, and IDL generation actually
  differentiate a fork from the upstream project.
- **The unique edge is the VM pairing, not the toolchain.** Vexor's own sBPF VM
  (`zbpf`, [§3](#3-the-full-zig-stack-dual-oracle-conformance)) as a built-in conformance
  oracle, diffing byte output and compute-unit accounting against real Agave, is
  orthogonal to which compiler emits the `.so` and is the thing no purely-toolchain fork can
  offer on its own.

So: **our wedge is production-grade quality, a comptime-enforced safety layer, and the
full-Zig-stack dual-oracle conformance story, not the existence of a Zig-to-sBPF compiler,
which the community already built.** Anyone evaluating this repo should treat it as
pre-production and testnet-grade exploratory work, not a shipping alternative to Anchor.

---

## 8. Attribution and license

**Toolchain and SDK base**: this spike builds entirely on work by
[`joncinque`](https://github.com/joncinque):

- [`solana-program-sdk-zig`](https://github.com/joncinque/solana-program-sdk-zig): the Zig
  SDK vendored in [`solana-program-sdk-zig/`](./solana-program-sdk-zig) of this repo, with a
  small number of post-vendor modifications made here (see the Phase E note above for what
  changed and why: an off-chain `Rent.get()` fix and a file-scope test-collection fix).
  Licensed **Apache-2.0** (see [`solana-program-sdk-zig/LICENSE`](./solana-program-sdk-zig/LICENSE),
  unmodified from upstream; only the source, not the license file, changed).
- [`solana-zig-bootstrap`](https://github.com/joncinque/solana-zig-bootstrap): the patched
  Zig+LLVM compiler that actually emits sBPF. Not vendored in this repo (downloaded on
  demand by `install-solana-zig.sh` into a gitignored `solana-zig/` directory); see its own
  repository for license terms.
- [`solana-helloworld-zig`](https://github.com/joncinque/solana-helloworld-zig) and the
  sibling `joncinque/*` packages (base58, bincode, borsh, SPL, mpl-token-metadata) referenced
  throughout this README and `PHASE-A-FINDINGS.md` as the broader ecosystem this SDK layer
  sits in.

**This repo's own content**, the Phase-A `hello/` sample, `PHASE-A-FINDINGS.md`, this
README, **and the Phase-B original SDK code** ([`vexor-sdk/`](./vexor-sdk), the
`examples/counter` + `examples/vault` programs, and the `conformance/` runners), is
licensed **Apache-2.0** (see the top-level [`LICENSE`](./LICENSE) and [`NOTICE`](./NOTICE)),
matching the upstream SDK and the rest of the Vexor ecosystem. Phase B is the first
original authorship in this repo (the comptime-safety layer, Borsh/PDA/CPI/fmt
helpers, and the dual-oracle runners are new work; the vendored
`solana-program-sdk-zig/` carries a small number of post-vendor modifications
made in this repo, see the Phase E note above, and keeps its own, separate
upstream `LICENSE` file unchanged; see `solana-program-sdk-zig/LICENSE` and the
top-level `NOTICE` for that distinction).

**Sibling Vexor-stack projects referenced above**: [`zbpf`](https://github.com/DavidB-77/zbpf)
is a separate, independently-licensed public repository (Apache-2.0); `vexor-program-test`
is an in-tree module of the Vexor validator monorepo, not yet extracted to a
standalone public repo. Neither is vendored into or governed by this repository; they are
linked here only to document the "full Zig stack" architecture this spike is one layer of.

---

Apache-2.0. Part of the Vexor ecosystem, vexornode.xyz.
