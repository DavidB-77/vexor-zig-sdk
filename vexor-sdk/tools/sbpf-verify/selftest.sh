#!/bin/bash
# End-to-end test of the verify gate. Needs the solana-zig 0.16 toolchain (sbf target), cargo and
# python3. Run from anywhere; paths are relative to this repo:
#   vexor-sdk/tools/sbpf-verify/selftest.sh
# SOLANA_ZIG=<path to the solana-zig `zig`> overrides the default
# (<repo>/solana-program-sdk-zig/solana-zig/zig, installed by install-solana-zig.sh).
set -u
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../../.." && pwd)
ZIG=${SOLANA_ZIG:-$root/solana-program-sdk-zig/solana-zig/zig}
[ -x "$ZIG" ] || { echo "solana-zig not found at $ZIG (run solana-program-sdk-zig/install-solana-zig.sh or set SOLANA_ZIG)"; exit 2; }
(cd "$here" && cargo build --offline --release --quiet) || { echo "cannot build the checker (cargo fetch once, online)"; exit 2; }
checker="$here/target/release/sbpf-verify"
fail=0
out=$(mktemp)
# expect <pass|fail> <label> <dir> <zig args...>
#   pass: build must succeed and a .so must land in zig-out/lib
#   fail: build must fail and NO .so may be left in zig-out/lib
expect() {
  want=$1; label=$2; dir=$3; shift 3
  rm -rf "$dir/zig-out"
  (cd "$dir" && "$ZIG" build "$@" >"$out" 2>&1); rc=$?
  have=$([ $rc -eq 0 ] && echo pass || echo fail)
  landed=$([ -n "$(ls "$dir"/zig-out/lib/*.so 2>/dev/null)" ] && echo yes || echo no)
  ok=0
  [ "$want" = pass ] && [ "$have" = pass ] && [ "$landed" = yes ] && ok=1
  [ "$want" = fail ] && [ "$have" = fail ] && [ "$landed" = no ] && ok=1
  if [ $ok = 1 ]; then
    echo "ok   $label: build $have, .so in zig-out: $landed"
  else
    echo "FAIL $label: wanted $want, got $have (rc=$rc, .so landed=$landed)"; tail -5 "$out"; fail=1
  fi
}
expect pass "hello (sbpf v3, verified)"          "$root/hello" -Dsbpf=v3
cp "$root/hello/zig-out/lib/hello_zig.so" "$out.v3.so"
expect pass "hello (sbpf v0, no verify step)"    "$root/hello" -Dsbpf=v0
if "$checker" "$root/hello/zig-out/lib/hello_zig.so" >/dev/null; then echo "FAIL checker accepted a v0 .so"; fail=1; else echo "ok   checker rejects the v0 .so (testnet needs v3)"; fi
expect fail "extern-fn syscall (call -1) rejected"      "$here/fixtures/bad-extern"
grep -q "unresolved external call" "$out" && echo "ok   bad-extern fails with the unresolved-call message" || { echo "FAIL bad-extern: wrong error"; tail -5 "$out"; fail=1; }
expect fail "mutable global rejected at link"           "$here/fixtures/bad-global"
grep -q "no writable data" "$out" && echo "ok   bad-global fails with the writable-data message" || { echo "FAIL bad-global: wrong error"; tail -5 "$out"; fail=1; }
expect pass "program with no rodata links and verifies" "$here/fixtures/no-rodata"
expect pass "two programs in one build.zig"             "$here/fixtures/two-programs"
n=$(ls "$here"/fixtures/two-programs/zig-out/lib/*.so 2>/dev/null | wc -l); [ "$n" = 2 ] && echo "ok   both programs installed" || { echo "FAIL two-programs installed $n"; fail=1; }
# A checker that is missing or cannot run must also fail the build and leave no old .so.
d="$here/fixtures/no-rodata"
(cd "$d" && "$ZIG" build >"$out" 2>&1) || { echo "FAIL no-rodata baseline build"; fail=1; }
(cd "$d" && "$ZIG" build -Dsbpf-verify=/nonexistent/sbpf-verify >"$out" 2>&1) && { echo "FAIL build passed with a missing checker"; fail=1; }
[ -e "$d/zig-out/lib/no_rodata.so" ] && { echo "FAIL a missing checker left the old .so in zig-out"; fail=1; } || echo "ok   a missing checker fails the build and removes the old .so"
# A failed build must not leave a previous .so of the same program: seed one under the program's
# own output name and require the failed build to remove it.
d="$here/fixtures/bad-extern"; rm -rf "$d/zig-out"; mkdir -p "$d/zig-out/lib"; echo stale > "$d/zig-out/lib/bad_extern.so"
(cd "$d" && "$ZIG" build >"$out" 2>&1) && { echo "FAIL bad-extern built"; fail=1; }
[ -e "$d/zig-out/lib/bad_extern.so" ] && { echo "FAIL a failed verify left the old .so in zig-out"; fail=1; } || echo "ok   a failed verify removes the old .so"
# The checker itself rejects a writable PT_LOAD (flip PF_W on the last PT_LOAD of a good v3 .so).
python3 - "$out.v3.so" "$out.rw.so" <<'PY'
import struct, sys
b = bytearray(open(sys.argv[1], 'rb').read())
phoff = struct.unpack_from('<Q', b, 0x20)[0]
phentsize, phnum = struct.unpack_from('<H', b, 0x36)[0], struct.unpack_from('<H', b, 0x38)[0]
loads = [phoff + i * phentsize for i in range(phnum) if struct.unpack_from('<I', b, phoff + i * phentsize)[0] == 1]
o = loads[-1]
struct.pack_into('<I', b, o + 4, struct.unpack_from('<I', b, o + 4)[0] | 2)
open(sys.argv[2], 'wb').write(b)
PY
if "$checker" "$out.rw.so" | grep -q "writable PT_LOAD"; then echo "ok   checker rejects a writable PT_LOAD"; else echo "FAIL checker accepted a writable PT_LOAD"; fail=1; fi
rm -f "$out" "$out.v3.so" "$out.rw.so"
exit $fail
