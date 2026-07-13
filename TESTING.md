# TESTING

Two independent test layers guard this repo:

1. **Host unit tests** (`vexor-sdk`, vanilla Zig 0.15.2) — the comptime-safety
   matrix, Borsh, PDA, CPI, fmt, entrypoint, and **IDL emission** logic, run
   natively on the build box. Entry point: `zig build test`.
2. **Dual-oracle conformance** (`conformance/`, vanilla 0.15.2 + `zbpf`) — each
   example `.so` executed through Vexor's own sBPF VM, asserting result +
   per-account mutation + an exact compute-unit anchor.
3. **IDL interop validation** (Phase C) — `zig build idl` regenerates each
   example's `idl.json` from its comptime manifest and, in the same step,
   cross-checks the emitted JSON against the program's real dispatch inputs
   (enum tags, `Accounts(schema)` constraints, Borsh arg structs). An optional
   `node` smoke (`tools/idl_smoke.mjs`) parses the JSON from the client side.

All commands are core-pinned (`nice -n 19 ionice -c3 taskset -c 28-31`); see
`BUILDING.md` for the two-compiler split.

---

## 1. Host unit tests — `zig build test` (the canonical entry point)

```bash
cd vexor-sdk
nice -n 19 ionice -c3 taskset -c 28-31 /home/davidb/zig-0.15.2/zig build test --summary all
# -> Build Summary: 3/3 steps succeeded; 79/79 tests passed
```

`vexor-sdk/src/root.zig` uses `std.testing.refAllDecls(@This())`, so a single
`zig build test` pulls in and runs the tests from **every** module. Current
count: **79 tests** (58 from Phase B + 21 added in Phase C: IDL emission, the
Solana-native error/return-code model, the Borsh enum-width fix, and the
declarative `pda_seeds` metadata). The same suite also runs from the repo root
via `zig build test`.

| Module | Tests | What it proves |
|---|---:|---|
| `accounts.zig` | 22 | the comptime-safety matrix (below) + `pda_seeds` zero-runtime metadata proof |
| `borsh.zig` | 19 | round-trip of every supported type + malformed→error + the 1-byte-enum regression tests |
| `idl.zig` | 12 | Anchor-0.30 IDL emission: parseable JSON + every field cross-checked against the source + sighash KATs (below) |
| `pda.zig` | 7 | find/create/deriveAndVerify + wrong-bump/seed rejection + the two conformance-fixture KATs |
| `errors.zig` | 6 | the native return-code model: builtin `(code)<<32` values vs `solana-program-error` v3.0.1, `Custom(0)` special case, custom-table resolution, `INVALID_ARGUMENT` fallback |
| `entrypoint.zig` | 5 | `run()` error→status mapping against a hand-built input region: success 0, builtin codes, 6000-offset `Custom`, unmapped→`INVALID_ARGUMENT` |
| `cpi.zig` | 4 | System-transfer encoding + off-chain invoke fails cleanly |
| `fmt.zig` | 4 | stack-safe decimal formatting at edge values (cross-checked vs `std.fmt`) |
| `root.zig` | (agg) | `refAllDecls` aggregator |

### The comptime-safety matrix (`accounts.zig`)

The headline feature is exhaustively covered: **each** constraint has a POSITIVE
case (a valid account passes) and a NEGATIVE case (a violation returns the EXACT
error mapped to that exploit class), plus combinations, multi-account schemas,
and the zero-branch guarantee for unconstrained accounts.

| Constraint | Exploit blocked | Error on violation | Positive | Negative |
|---|---|---|:---:|:---:|
| `is_signer` | missing signer check (#1 Solana bug) | `MissingRequiredSignature` | ✅ | ✅ |
| `is_writable` | write to a read-only account | `AccountNotWritable` | ✅ | ✅ |
| `executable` | fake / non-program account | `InvalidAccountExecutableFlag` | ✅ | ✅ (both directions) |
| `owner` | owner confusion | `InvalidAccountOwner` | ✅ | ✅ |
| `address` | account substitution | `InvalidAccountAddress` | ✅ | ✅ |
| `discriminator` | wrong-type / uninitialized read | `AccountDiscriminatorMismatch` | ✅ | ✅ (wrong tag **and** too-short data) |

Plus: a full-combo account (all six constraints on one account) passing; a combo
where exactly one constraint is violated surfacing *that* constraint's error and
not a satisfied one; positional multi-account bind (3 accounts) and a violation
caught on the *second* account; the zero-validation behavioral proof (a maximally
hostile account with an empty constraint still parses); mixed constrained +
unconstrained; and arity (too-few rejected, surplus ignored).

### Borsh (`borsh.zig`)

Round-trip for every supported fixed type — unsigned/signed ints at every width
(incl. negatives / two's-complement), bool, `enum` (u8 and u32 tags), fixed
arrays, flat and nested structs — plus little-endian byte-order assertions and
the full **malformed** surface: truncated int/array/struct, empty input, bad enum
tag, and serialize-into-undersized-buffer. Heap-backed `Vec`/`Option`/`String`
are intentionally out of scope and `@compileError` at build time (documented
Phase-C gap).

### PDA (`pda.zig`)

`find` determinism + off-curve; a known-answer vector (`["hello"]` under System);
`deriveAndVerify` accepting the true PDA and rejecting both a fake address and a
right-address/wrong-seed substitution; a non-canonical bump deriving a different
address; and — the load-bearing ones — **the two conformance fixtures are
reproduced from the live SDK derivation**: `["counter", authority]` under `Coun1er…`
and `["vault", authority]` under `Vau1t…`. These KATs are what keep the offline
constants pinned in the conformance runners honest.

### IDL emission (`idl.zig`)

The 12 IDL tests emit a representative program to JSON, parse it back with the
REAL `std.json` parser, and assert every field matches the program's actual
dispatch inputs — so the IDL cannot silently drift from behavior:

- **Anchor-0.30 shape** — top-level `address` + `metadata{name,version,spec:"0.1.0",
  description}` + all six section arrays; legacy top-level `name`/`version` and
  legacy `isMut`/`isSigner` keys are asserted ABSENT.
- **discriminator == the dispatch bytes** — each instruction's `discriminator`
  array equals the bytes the program's `switch` checks (incl. a non-positional
  tag, `configure = 3`).
- **writable/signer == the comptime schema** — walked in lockstep against the
  retained `Accounts(schema).account_schema`, so the client-facing account
  metadata is the same the on-chain validator enforces.
- **arg layout == the Borsh struct** — arg names/types match the `Args` struct
  fields, covering the full primitive mapping (`u64`, `bool`, `pubkey`
  (lowercase, 0.30), `i32`, `u16`) and the fixed-`[N]u8`→`{"array":["u8",N]}`
  rule (NOT `"bytes"`).
- **PDA seeds from the schema** — `const` + `account` seed kinds are emitted for
  accounts whose constraint declares `pda_seeds` (single source, never a copy).
- **accounts[]/types[] split** — `accounts[]` entries carry only
  `{name, discriminator}`; the layout is a `types[]` struct node under the same
  name (the Codama structural requirement).
- **account discriminator** — an explicit ASCII tag (`"VAULTV01"`) is emitted as
  its real bytes; an untagged account emits an empty discriminator.
- **errors** — the 6000-offset codes are published verbatim.
- **sighash KATs** — `anchorInstructionDiscriminator("initialize")` ==
  `[175,175,109,31,13,152,155,237]` and `anchorAccountDiscriminator("NewAccount")`
  == `[176,95,4,118,91,177,125,232]` (verified Anchor vectors).

Beyond the unit tests, `zig build idl` itself is a gate: `tools/idlgen.zig`
re-parses the JSON it writes for each REAL example and fails the build on any
mismatch against that program's source (see §3 below).

---

## 2. Dual-oracle conformance — `zig build conformance`

```bash
cd conformance
nice -n 19 ionice -c3 taskset -c 28-31 /home/davidb/zig-0.15.2/zig build conformance
```

Runs **every** example `.so` through `zbpf` (Vexor's standalone sBPF VM) and, for
each, asserts: `success`, the expected account mutation, and an **exact
compute-unit anchor**. Any drift in result, mutation, or CU fails the build.

| Program | Instruction | Asserted result | **Exact CU anchor** |
|---|---|---|---:|
| `counter` | `increment(5)` against the counter PDA | count `0 → 5`, `log: counter=5` | **1776** |
| `vault` | `deposit(7)` into the vault PDA | balance `0 → 7`, `"VAULTV01"` discriminator preserved, `log: vault.balance=7` | **1793** |

Individual runners: `zig build run-counter` (alias `run`) and `zig build
run-vault`.

The `counter` runner additionally runs a **negative case through the real VM**:
the same instruction with the authority NOT signing must fail with the exact
native builtin return code `MISSING_REQUIRED_SIGNATURES = 8 << 32`
(`34359738368`) — proving the Phase-C return-code model end-to-end, not just on
the host. The `vault` run exercises the `discriminator` account constraint at
runtime (the vault account must carry the 8-byte `"VAULTV01"` tag), so the two
runners together cover the whole constraint surface against the actual
execution engine — not just the host unit tests.

CU-anchor history: `vault` moved 1792 → **1793** with the Phase-C return-code
model (the entrypoint's error block grew, shifting branch layout by one executed
jump on the happy path); `counter` stayed at **1776**. Semantics unchanged —
the anchors are drift detectors, re-pinned deliberately and documented in
`conformance/src/run_vault.zig`.

### Why this is the differentiator

The same `.so` the SDK produced is executed by the same VM the Vexor validator
votes with. A single number — the exact CU — ties the SDK's output to the
validator's billing. If the SDK, the program, or the VM drifts, one of the two
gates (host tests / conformance) goes red. See `README.md` §3 for the full
dual-oracle story.

---

## 3. IDL interop validation — `zig build idl` (Phase C)

Run from the repo root with **vanilla 0.15.2** (IDL generation is an off-chain
activity; see `BUILDING.md` §5):

```bash
nice -n 19 ionice -c3 taskset -c 28-31 /home/davidb/zig-0.15.2/zig build idl
# -> idlgen: wrote .../examples/counter/idl.json (... bytes), validated 2 instruction(s) against source
# -> idlgen: wrote .../examples/vault/idl.json   (... bytes), validated 2 instruction(s) against source
```

For each example, `tools/idlgen.zig` emits the IDL, then **re-parses the bytes it
wrote and cross-checks them against the program's real source** — every
instruction `discriminator` == the exact dispatch bytes, every account
`writable`/`signer` == the comptime `Accounts(schema)`, PDA seeds present exactly
where the schema declares them, every arg name == the Borsh struct field, every
`accounts[]` entry backed by a `types[]` node, and the `errors[]` codes == the
program's 6000-offset `program_errors` table.
A drift fails the build (exit 1), so a program whose IDL would lie about its own
behavior cannot produce an `idl.json`. The step is idempotent: re-running it
leaves the checked-in `examples/*/idl.json` byte-identical.

### Optional client-side smoke (`node`, no npm)

If `node` is present, parse the emitted IDLs from the consumer's side with only
built-in JSON (installs nothing):

```bash
node tools/idl_smoke.mjs examples/counter/idl.json examples/vault/idl.json
# -> OK ... counter ... 2 ix [increment#[0], fund#[1]], 1 account type(s), 4 error(s)
# -> OK ... vault   ... 2 ix [deposit#[0], withdraw#[1]], 1 account type(s), 4 error(s)
# -> IDL SMOKE OK
```

This asserts the exact 0.30-shape fields a hand-rolled or IDL-driven TS client
needs to encode an instruction (a non-empty `discriminator` byte array,
`writable`/`signer` per account, arg name/type, PDA seeds, the
`accounts[]`→`types[]` layout split, and 6000-offset error codes). It does NOT
run Codama itself — that (npm-installed) acceptance gate is planned for Phase D.

---

## Running everything

```bash
# host tests (0.15.2)
(cd vexor-sdk   && /home/davidb/zig-0.15.2/zig build test)
# IDL emit + validation (0.15.2, from repo root)
/home/davidb/zig-0.15.2/zig build idl
# conformance   (0.15.2 + zbpf); rebuild+refresh fixtures first if a .so changed
(cd conformance && /home/davidb/zig-0.15.2/zig build conformance)
```

If you changed an example program, rebuild its `.so` with **solana-zig** and copy
it into `conformance/` before running conformance (see `BUILDING.md` §2).
