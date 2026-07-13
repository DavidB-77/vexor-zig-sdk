# TESTING

Two independent test layers guard this repo:

1. **Host unit tests** (`vexor-sdk`, vanilla Zig 0.15.2) — the comptime-safety
   matrix, Borsh, PDA, CPI, fmt, and entrypoint logic, run natively on the build
   box. Entry point: `zig build test`.
2. **Dual-oracle conformance** (`conformance/`, vanilla 0.15.2 + `zbpf`) — each
   example `.so` executed through Vexor's own sBPF VM, asserting result +
   per-account mutation + an exact compute-unit anchor.

All commands are core-pinned (`nice -n 19 ionice -c3 taskset -c 28-31`); see
`BUILDING.md` for the two-compiler split.

---

## 1. Host unit tests — `zig build test` (the canonical entry point)

```bash
cd vexor-sdk
nice -n 19 ionice -c3 taskset -c 28-31 /home/davidb/zig-0.15.2/zig build test --summary all
# -> Build Summary: 3/3 steps succeeded; 58/58 tests passed
```

`vexor-sdk/src/root.zig` uses `std.testing.refAllDecls(@This())`, so a single
`zig build test` pulls in and runs the tests from **every** module. Current
count: **58 tests**.

| Module | Tests | What it proves |
|---|---:|---|
| `accounts.zig` | 21 | the comptime-safety matrix (below) |
| `borsh.zig` | 18 | round-trip of every supported type + malformed→error |
| `pda.zig` | 7 | find/create/deriveAndVerify + wrong-bump/seed rejection + the two conformance-fixture KATs |
| `cpi.zig` | 4 | System-transfer encoding + off-chain invoke fails cleanly |
| `fmt.zig` | 4 | stack-safe decimal formatting at edge values (cross-checked vs `std.fmt`) |
| `entrypoint.zig` | 3 | `run()` error→status mapping, driven against a hand-built input region |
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
| `vault` | `deposit(7)` into the vault PDA | balance `0 → 7`, `"VAULTV01"` discriminator preserved, `log: vault.balance=7` | **1792** |

Individual runners: `zig build run-counter` (alias `run`) and `zig build
run-vault`.

The `vault` run additionally exercises the `discriminator` account constraint at
runtime through the real VM (the vault account must carry the 8-byte `"VAULTV01"`
tag), so the two runners together cover the whole constraint surface against the
actual execution engine — not just the host unit tests.

### Why this is the differentiator

The same `.so` the SDK produced is executed by the same VM the Vexor validator
votes with. A single number — the exact CU — ties the SDK's output to the
validator's billing. If the SDK, the program, or the VM drifts, one of the two
gates (host tests / conformance) goes red. See `README.md` §3 for the full
dual-oracle story.

---

## Running everything

```bash
# host tests (0.15.2)
(cd vexor-sdk   && /home/davidb/zig-0.15.2/zig build test)
# conformance   (0.15.2 + zbpf); rebuild+refresh fixtures first if a .so changed
(cd conformance && /home/davidb/zig-0.15.2/zig build conformance)
```

If you changed an example program, rebuild its `.so` with **solana-zig** and copy
it into `conformance/` before running conformance (see `BUILDING.md` §2).
