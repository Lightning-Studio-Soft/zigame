#!/usr/bin/env bash
# Tests for tools/warm.sh and its use in tools/zig, with a stand-in for the compiler: what is kept, which
# first builds start from it, and that a tree's own cache is never touched.
#
#   bash tools/ci/warm_test.sh
set -uo pipefail
cd "$(dirname "$0")/../.." || exit 2

repo="$(mktemp -d)"
trap 'rm -rf "$repo"' EXIT
stock="0.99.0-dev.7+abc"
zig="$repo/home/.zig/zig-$stock/zig-x86_64-linux-$stock/zig"
mkdir -p "$(dirname "$zig")"
# `build libraries` compiles one library into the cache; any other build says what it found there. Like the real
# one, it makes `tmp` when it compiles the build script and only expects it when that was in the cache.
cat > "$zig" <<ZIG
#!/bin/sh
[ "\$1" = version ] && { echo "$stock"; exit; }
cache="\${ZIG_LOCAL_CACHE_DIR:-.zig-cache}"
if [ -e "\$cache/h" ] && [ ! -d "\$cache/tmp" ]; then echo "error: configuration failed: FileNotFound"; exit 1; fi
if [ -e "\$cache/h/456.txt" ] && [ "\$2" != libraries ] && [ ! -e "\$cache/o/123/libjoltc.a" ]; then echo "error: libjoltc.a: file not found"; exit 1; fi
if [ "\$2" = libraries ]; then
    [ -z "\${BROKEN:-}" ] || exit 1
    mkdir -p "\$cache/tmp" "\$cache/h" "\$cache/o/123" "\$cache/c"; echo checked > "\$cache/h/456.txt"; echo kept > "\$cache/c/789"; sleep "\${SLOW:-0}"
    echo jolt > "\$cache/o/123/libjoltc.a"; echo "\$*" >> "$repo/filled"
else echo "library: \$(cat "\$cache/o/123/libjoltc.a" 2>/dev/null || echo none)"; fi
ZIG
chmod +x "$zig"
tree() { # <name>: a worktree
    mkdir -p "$repo/$1/tools" "$repo/$1/vendor/zmath"
    cp tools/zig tools/warm.sh "$repo/$1/tools/"
    echo "$stock" > "$repo/$1/.zigversion"
    echo "${2:-pins}" | tee "$repo/$1/build.zig.zon" > "$repo/$1/vendor/zmath/build.zig.zon"
}
export HOME="$repo/home" ZIGAME_WARM="$repo/warm" ZIG_INSTALL_ROOT=
unset CI ZIG_PINNED ZIGAME_OWN_ZIG ZIG_LOCAL_CACHE_DIR

passed=0
failed=0
expect() { # <name> <exit code> <words its output holds> <command...>
    local name="$1" want="$2" words="$3" out code
    shift 3
    out="$("$@" 2>&1)"
    code=$?
    if [ "$code" = "$want" ] && [[ "$out" == *"$words"* ]]; then
        passed=$((passed + 1))
    else
        echo "FAIL $name: exit $code (want $want), without \"$words\":"
        sed 's/^/  | /' <<< "$out" | tail -5
        failed=$((failed + 1))
    fi
}
in_tree() { local tree="$1"; shift; (cd "$repo/$tree" && "$@"); }

for name in first second third fourth fifth sixth; do tree "$name"; done
expect "nothing is kept yet" 0 "library: none" in_tree first tools/zig build zigame
expect "a word that is no option" 64 "tools/warm.sh" in_tree first tools/warm.sh zigame
expect "filling the store" 0 "kept: $repo/warm/" in_tree first tools/warm.sh -Dtarget=x86_64-windows-gnu
expect "for the target asked for" 0 "build libraries -Dtarget=x86_64-windows-gnu" cat "$repo/filled"
expect "the first build of the next tree" 0 "library: jolt" in_tree second tools/zig build zigame
expect "its manifests are its own" 0 "" sh -c "echo mine > '$repo/second/.zig-cache/h/456.txt'; grep -qx checked '$repo'/warm/*/h/456.txt"
expect "nothing is left half copied" 0 "0" sh -c "ls '$repo/second/.zig-cache' | grep -c warm || true"
expect "with the configurations Zig kept" 0 "kept" cat "$repo/second/.zig-cache/c/789"
expect "a cache named by hand" 0 "library: jolt" in_tree third env ZIG_LOCAL_CACHE_DIR="$repo/elsewhere" tools/zig build zigame
expect "a release build starts from nothing" 0 "library: none" in_tree third tools/zig build zigame -Doptimize=ReleaseFast
expect "nor does one on GitHub" 0 "library: none" in_tree fourth env CI=true tools/zig build zigame
mkdir -p "$repo/fifth/.zig-cache/"{h,tmp}
expect "a tree that built before keeps its cache" 0 "library: none" in_tree fifth tools/zig build zigame
expect "another command than a build" 1 "" sh -c "cd '$repo/sixth' && tools/zig fmt . >/dev/null; test -e .zig-cache"
tree seventh "newer pins"
expect "after the pins moved the newest store helps" 0 "library: jolt" in_tree seventh tools/zig build zigame
# With zigame-zig installed, which a watch runs with, the store holds what each of the two compiled.
tree eighth "with ours"
own="$stock.zigame.3.0123abcde" ours="$repo/home/.zig/zigame-zig-$stock.zigame.3.0123abcde/zig"
mkdir -p "$(dirname "$ours")"
sed -e "s/$stock/$own/" -e 's/echo "$\*"/echo "ours: $*"/' "$zig" > "$ours"; chmod +x "$ours"
echo "version $own" > "$repo/eighth/tools/zigame_zig.txt"
expect "a store for both compilers" 0 "kept: " in_tree eighth tools/warm.sh
expect "filled by both, never incrementally" 0 "build libraries;ours: build libraries;" sh -c "tail -2 '$repo/filled' | tr '\\n' ';'"
expect "for Windows ours fills it alone" 0 "ours: build libraries -Dtarget=x86_64-windows-gnu;1" sh -c "cd '$repo/eighth' && tools/warm.sh -Dtarget=x86_64-windows-gnu > /dev/null; tail -1 '$repo/filled' | tr '\\n' ';'; tail -2 '$repo/filled' | grep -c windows"
expect "a store for the new pins" 0 "kept: " in_tree seventh tools/warm.sh
# A store that is being filled, or whose filling failed.
tree ninth "slow pins"
(cd "$repo/ninth" && SLOW=1.5 ZIGAME_WARM="$repo/slow" tools/warm.sh > /dev/null 2>&1) &
sleep 0.7
tree tenth "slow pins"; tree eleventh "slow pins"; tree twelfth "slow pins"
expect "a store is not used before it is whole" 0 "library: none" in_tree tenth env ZIGAME_WARM="$repo/slow" tools/zig build zigame
expect "one fills it at a time" 1 "another tools/warm.sh fills the store" in_tree tenth env ZIGAME_WARM="$repo/slow" tools/warm.sh
wait
expect "then it is" 0 "library: jolt" in_tree eleventh env ZIGAME_WARM="$repo/slow" tools/zig build zigame
expect "filling it again can fail" 1 "" in_tree ninth env BROKEN=1 ZIGAME_WARM="$repo/slow" tools/warm.sh
expect "and leaves it as it was" 0 "library: jolt" in_tree twelfth env ZIGAME_WARM="$repo/slow" tools/zig build zigame
expect "with nothing beside it" 0 "1" sh -c "ls -A '$repo/slow' | wc -l"
mkdir "$repo/slow/.filling"; touch -d '2 hours ago' "$repo/slow/.filling" 2>/dev/null || touch -t 200001010000 "$repo/slow/.filling"
expect "what a killed one left is no hindrance" 0 "kept: " in_tree ninth env ZIGAME_WARM="$repo/slow" tools/warm.sh
for pins in more "still more"; do tree "$pins" "$pins"; in_tree "$pins" tools/warm.sh > /dev/null 2>&1; sleep 0.02; done
expect "the two newest stay" 0 "2" sh -c "ls '$repo/warm' | wc -l"

echo "warm.sh: $passed passed, $failed failed"
[ "$failed" = 0 ]
