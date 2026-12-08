#!/bin/bash
# End-to-end test of the verify gate. Needs solana-zig (sbf) + cargo. Run from anywhere:
#   vexor-sdk/tools/sbpf-verify/selftest.sh
# SOLANA_ZIG=<path to the solana-zig `zig`> overrides the default
# (<repo>/solana-program-sdk-zig/solana-zig/zig, installed by install-solana-zig.sh).
set -u
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../../.." && pwd)
ZIG=${SOLANA_ZIG:-$root/solana-program-sdk-zig/solana-zig/zig}
[ -x "$ZIG" ] || { echo "solana-zig not found at $ZIG (run solana-program-sdk-zig/install-solana-zig.sh or set SOLANA_ZIG)"; exit 2; }
fail=0
out=$(mktemp)
expect() { # expect <pass|fail> <label> <dir> <zig args...>
  want=$1; label=$2; dir=$3; shift 3
  rm -rf "$dir/zig-out"
  (cd "$dir" && "$ZIG" build "$@" >"$out" 2>&1); rc=$?
  have=$([ $rc -eq 0 ] && echo pass || echo fail)
  landed=$([ -n "$(ls "$dir"/zig-out/lib/*.so 2>/dev/null)" ] && echo yes || echo no)
  if [ "$want" = "$have" ] && { [ "$want" = pass ] || [ "$landed" = no ]; }; then
    echo "ok   $label: build $have, .so in zig-out: $landed"
  else
    echo "FAIL $label: wanted $want, got $have (rc=$rc, .so landed=$landed)"; tail -5 "$out"; fail=1
  fi
}
expect pass "hello (sbpf v3, verified)"                     "$root/hello" -Dsbpf=v3
expect pass "hello (sbpf v0, no verify step)"       "$root/hello" -Dsbpf=v0
if "$here/target/release/sbpf-verify" "$root/hello/zig-out/lib/hello_zig.so" >/dev/null; then echo "FAIL checker accepted a v0 .so"; fail=1; else echo "ok   checker rejects the v0 .so (testnet needs v3)"; fi
expect fail "extern-fn syscall (call -1) rejected"  "$here/fixtures/bad-extern"
exit $fail
