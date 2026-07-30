# Roadmap

This SDK is a working spike: 200/200 host tests pass, programs compile to sBPF, and the
constraint DSL, IDL generation, and SPL bindings exist today. What follows is the build order
for taking it from spike to something you would use for real work. Items are ordered by how
much developer pain they remove, not by effort.

## 1. Program test harness (next up)

The biggest gap in Solana program development is not writing programs, it is testing them.
Existing harnesses run your program against a simulated runtime that meters compute units
approximately or not at all. We plan to ship a harness in the Mollusk/LiteSVM style that
executes programs through a real sBPF virtual machine with exact compute-unit metering, so a
test failure tells you the true CU cost of the instruction, not an estimate. The design is
done and the first milestone is small (about 200 lines). It needs no Bank or ledger, just the
VM, which keeps it fast enough to run in a normal test loop.

## 2. Complete the syscall surface

The SDK currently binds about 13 syscalls, enough for the showcase programs but short of what
ported production programs need. Missing today: `secp256k1_recover`, the Poseidon hash,
`alt_bn128` operations, curve group operations, `big_mod_exp`, return-data syscalls, and
`get_stack_height`. Most of the underlying cryptography already exists in Zig, so this is
wiring work rather than new implementation.

## 3. Missing sysvars

Add bindings for `epoch_schedule`, `epoch_rewards`, `stake_history`, `last_restart_slot`, and
the `instructions` sysvar. Small and mechanical; they unblock programs that reason about
epochs, rewards, or introspect the current transaction.

## 4. A documented end-to-end deploy

The SDK has compiled deployable programs but the repository has never walked through a deploy
from `zig build` to a live program id on testnet. One honest, reproducible deploy document
closes that gap and doubles as the acceptance test for the toolchain story.

## 5. Workspace tooling

A scaffold command that lays out a new program workspace (build.zig, test skeleton, IDL
output) the way `anchor init` does for Rust. Useful, but it earns its place only after the
harness and the syscall surface exist, so it comes last.

Progress lands here as it happens. If one of these matters to you more than the order shown,
open an issue and say so; the order is a plan, not a promise.
