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
nice -n 19 ionice -c3 taskset -c 28-31 zig build test --summary all
# -> Build Summary: 6/6 steps succeeded; 208/208 tests passed
```

`vexor-sdk/src/root.zig` uses `std.testing.refAllDecls(@This())`, so a single
`zig build test` pulls in and runs the tests from **every** module. Current
count: **208 tests** (182 through Phase E, 18 more in Phase F: the
runtime-arg-seeded PDA (`Seed.arg`) work and the additional syscall bindings,
and 8 for the sBPF v3 work: the murmur3 syscall hashes and the binding table)
across two test binaries — one for `vexor-sdk` itself (192), one collecting the
16 vendored `solana_program_sdk` file-scope tests. The sBPF v3 build and the
verify gate are covered by `vexor-sdk/tools/sbpf-verify/selftest.sh` and the
`sbpf-v3` CI job, not by `zig build test`. The module-by-module
breakdown below is an earlier (pre-Phase-E) snapshot, not a live total. The
same suite also runs from the repo root via `zig build test`.

| Module | Tests | What it proves |
|---|---:|---|
| `accounts.zig` | 22 | the comptime-safety matrix (below) + `pda_seeds` zero-runtime metadata proof |
| `borsh.zig` | 44 | fixed-type round-trips (Phase B/C, unchanged) + **Phase D**: `Vec<T>`/`Option<T>`/`String` KATs (byte vectors cited against the Borsh reference spec), round-trips incl. nesting (`Vec<String>`, `Option<Vec<u8>>`, a struct mixing all four shapes), zero-copy-decode proofs, and negative tests (truncated, oversized length prefix rejected BEFORE allocating, nested truncation, bad UTF-8, bad `Option` tag) |
| `idl.zig` | 17 | Anchor-0.30 IDL emission: parseable JSON + every field cross-checked against the source + sighash KATs (below) + **Phase D**: `Vec`/`Option`/`String`/`bytes` IDL type-node snapshots incl. a nested `{"vec":{"option":...}}` composition |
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

**Fixed-size (Phase B/C, unchanged):** round-trip for every supported type —
unsigned/signed ints at every width (incl. negatives / two's-complement), bool,
`enum` (u8 tag; u32 is a `@compileError`, the MUST-FIX 5b regression test),
fixed arrays, flat and nested structs — plus little-endian byte-order
assertions and the malformed surface: truncated int/array/struct, empty input,
bad enum tag, serialize-into-undersized-buffer.

**Variable-length (Phase D):** `Vec<T>`/`Option<T>`/`String` — the gap the
`@compileError` above used to block, closed via `serializedSize`/
`serializeInto`/`serializeAlloc`/`deserializeAlloc`:

- **KATs cited against the spec** — byte vectors for `Vec<u32>([1,2,3])`,
  `Vec<u8>`/bytes, `String("hi")`, `Option<u64>::None`/`Some(7)` are hand-derived
  from the Borsh reference specification (`github.com/near/borsh`, `README.md`
  "Specification" section, re-verified via `gh`/WebFetch 2026-07-14 — the same
  rules borsh-rs, and hence Anchor, implement) and asserted byte-for-byte.
- **Round-trips**, including nesting: `Vec<struct>`, `Vec<String>`,
  `Option<Vec<u8>>`, and a struct mixing a fixed field + `String` + `Vec<u8>` +
  `Vec<u32>` + `Option<u64>` all at once.
- **Zero-copy proof** — a test asserts the decoded `[]const u8`/`String`
  pointer is literally `bytes[offset..]` of the INPUT slice (`@intFromPtr`
  equality), not a fresh allocation — the on-chain-idiom claim made in the
  module doc comment, checked, not just asserted in prose.
- **Negative tests**: truncated mid-element, an oversized/malicious length
  prefix rejected via `minEncodedSize` BEFORE any `allocator.alloc` call (so a
  `Vec<u32>` declaring `len = 0xFFFFFFFF` against an 8-byte buffer never
  reaches the allocator), nested truncation (`Vec<String>` whose second
  element's `String` is truncated), invalid UTF-8 in a `String`, and an
  `Option` tag byte other than 0/1.
- **`isFixedSize`/`sizeOf` gating** — `sizeOf`/`serialize`/`deserialize` still
  `@compileError` on any type containing `Vec`/`Option`/`String` (loud, never
  silent); `isFixedSize` is the predicate that gate is built on, itself tested.

See `vexor-sdk/src/borsh.zig`'s module doc comment for the full wire-format
citation and the allocation-story rationale (why decode is zero-allocation for
`bytes`/`String`/`Option`-of-fixed, and the documented decode-error
partial-allocation trade-off for `Vec<T>` where `T` itself allocates).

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
- **Phase D type-node snapshots** — a `String` field emits the bare `"string"`
  primitive; `[]const u8` emits `"bytes"` (NOT `{"array":["u8",N]}` — that
  stays reserved for fixed `[N]u8`); `[]const u32` emits `{"vec":"u32"}`;
  `?PublicKey` emits `{"option":"pubkey"}`; and a `[]const ?u32` field composes
  to `{"vec":{"option":"u32"}}`, proving the mapper nests correctly, not just
  handles each shape in isolation.

Beyond the unit tests, `zig build idl` itself is a gate: `tools/idlgen.zig`
re-parses the JSON it writes for each REAL example and fails the build on any
mismatch against that program's source (see §3 below).

---

## 2. Dual-oracle conformance — `zig build conformance`

```bash
cd conformance
nice -n 19 ionice -c3 taskset -c 28-31 zig build conformance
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
nice -n 19 ionice -c3 taskset -c 28-31 zig build idl
# -> idlgen: wrote .../examples/counter/idl.json (... bytes), validated 2 instruction(s) against source
# -> idlgen: wrote .../examples/vault/idl.json   (... bytes), validated 2 instruction(s) against source
# -> idlgen: wrote .../examples/memo/idl.json    (... bytes), validated 1 instruction(s) against source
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
run Codama itself — that acceptance gate is §4 below (Phase D, now built).

---

## 4. Codama gate — `tools/codama-gate` (Phase D, npm-based, NOT wired into `zig build`)

Closes the gap the Phase-C roadmap explicitly left open ("Codama consumption is
NOT yet gated... treat 'a Codama client can consume this' as designed-for, not
proven"). Scoped to `examples/memo`'s new types (`String`/`Vec<u8>`/`Vec<u32>`/
`Option<pubkey>`) since those are what Phase D adds.

```bash
zig build codama-fixture   # writes tools/codama-gate/fixture.bin
cd tools/codama-gate && npm install && npm run gate
```

Three checks (see `BUILDING.md` §6 for the full breakdown and package
versions): (1) `rootNodeFromAnchor` produces the predicted Codama node shapes
for every new IDL type token; (2) `renderVisitor` renders a full Solana Kit TS
client without throwing; (3) `decode-check.mts` decodes a REAL Borsh byte
buffer this SDK's own `vexor.borsh.serializeAlloc` wrote
(`tools/codama_fixture.zig`) using the **Codama-generated** decoder and asserts
every field matches — Zig encode → Codama/JS decode, byte-for-byte. All three
passed as of this phase (`codama-gate: ALL CHECKS PASSED`), using
`@codama/nodes-from-anchor@1.5.2`, `@codama/renderers-js@2.3.0`,
`codama@1.9.0` (current latest on npm, re-verified 2026-07-14).

Not run as part of `zig build test`/`zig build idl` (it needs `npm install`,
which the Zig build steps deliberately never do) — run it explicitly, or wire
it into CI as its own job.

---

## Running everything

```bash
# host tests (0.15.2)
(cd vexor-sdk   && zig build test)
# IDL emit + validation (0.15.2, from repo root)
zig build idl
# conformance   (0.15.2 + zbpf); rebuild+refresh fixtures first if a .so changed
(cd conformance && zig build conformance)
```

If you changed an example program, rebuild its `.so` with **solana-zig** and copy
it into `conformance/` before running conformance (see `BUILDING.md` §2).
