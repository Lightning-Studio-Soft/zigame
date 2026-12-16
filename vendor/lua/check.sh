#!/usr/bin/env bash
# On a Lua bump (vendor/lua/PORTING.md): builds stock Lua and zigame's patched
# Lua from the same tarball, and checks that the patched count hook fires
# where stock's does, with the script the engine's test runs
# (src/scripting/lua_patch_exact.lua) and with the C hooks the engine never
# sets (check_hooks.c: yielding hooks, line hooks). Prints stock's digest of
# the script, the one lua_patch_tests.zig pins.
#
#   vendor/lua/check.sh <lua root>      e.g. zig-pkg/N-V-__8AAKEzFAAA695b9LXBhUSVK5MAV_VKSm1mEj3Acbze
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
lua_root=$(cd "${1:?usage: vendor/lua/check.sh <lua root (the folder holding src/lvm.c)>}" && pwd)
zig="$repo/tools/zig"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

for kind in stock patched; do
  mkdir -p "$work/$kind"
  cp "$lua_root"/src/*.c "$lua_root"/src/*.h "$work/$kind/"
done
"$zig" run "$here/apply_patch.zig" -- "$here/zigame.patch" "$lua_root" "$work/patched" ldebug.c ldo.c lvm.c

for kind in stock patched; do
  (
    cd "$work/$kind"
    library=$(ls *.c | grep -v '^lua\.c$' | grep -v '^luac\.c$')
    # shellcheck disable=SC2086 # one word per file
    "$zig" cc -std=gnu99 -O2 -o lua lua.c $library -lm
    # shellcheck disable=SC2086
    "$zig" cc -std=gnu99 -O2 -I. -o check_hooks "$here/check_hooks.c" $library -lm
    (cd "$repo/src/scripting" && "$work/$kind/lua" -e 'io.write(dofile("lua_patch_exact.lua"))') > exact.txt
    ./check_hooks > hooks.txt
  )
done

status=0
for out in exact.txt hooks.txt; do
  if cmp -s "$work/stock/$out" "$work/patched/$out"; then
    echo "same as stock: $out ($(wc -l < "$work/stock/$out") lines)"
  else
    echo "DIFFERS from stock: $out"
    diff "$work/stock/$out" "$work/patched/$out" | head -20
    status=1
  fi
done
echo "stock digest of lua_patch_exact.lua: $(sha256sum < "$work/stock/exact.txt" | cut -c1-64)"
exit $status
