#!/usr/bin/env bash
# Tests for how tools/zig picks between stock Zig and zigame-zig, and for `tools/zig_bump.sh own`, with
# stand-ins for both compilers: which command goes to which, and what is said when zigame-zig is missing.
#
#   bash tools/ci/zig_own_test.sh
set -uo pipefail
cd "$(dirname "$0")/../.." || exit 2

repo="$(mktemp -d)"
trap 'rm -rf "$repo"' EXIT
mkdir -p "$repo/tools" "$repo/home" "$repo/system" "$repo/pack/zigame-zig"
cp tools/zig tools/zig_bump.sh "$repo/tools/"
cd "$repo" || exit 2
stock="0.99.0-dev.7+abc"
own="$stock.zigame.3.0123abcde"
echo "$stock" > .zigversion
compiler() { # <path> <version>: says its version, or who was asked to do what
    mkdir -p "$(dirname "$1")"
    printf '#!/bin/sh\n[ "$1" = version ] && { echo "%s"; exit; }\necho "%s: $*"\n' "$2" "$2" > "$1"
    chmod +x "$1"
}
compiler "home/.zig/zig-$stock/zig-x86_64-linux-$stock/zig" "$stock"
# A machine that is Linux, or Windows with Git Bash, whatever this one is.
printf '#!/bin/sh\ncase "${1:-}" in -m) echo x86_64 ;; *) echo "${SYSTEM:-Linux}" ;; esac\n' > system/uname
chmod +x system/uname

passed=0
failed=0
expect() { # <name> <exit code> <words its output holds> <command...>
    local name="$1" want="$2" words="$3" out code
    shift 3
    out="$(env -u ZIG_PINNED -u ZIGAME_OWN_ZIG HOME="$repo/home" ZIG_INSTALL_ROOT="$repo/home/.zig" PATH="$repo/system:$PATH" "$@" 2>&1)"
    code=$?
    if [ "$code" = "$want" ] && [[ "$out" == *"$words"* ]] && [[ -z "${WITHOUT:-}" || "$out" != *"$WITHOUT"* ]]; then
        passed=$((passed + 1))
    else
        echo "FAIL $name: exit $code (want $want), wanted \"$words\"${WITHOUT:+ and no \"$WITHOUT\"}:"
        sed 's/^/  | /' <<< "$out" | tail -5
        failed=$((failed + 1))
    fi
}

compiler "pack/zigame-zig/zig" "$own"
tar -cJf "zigame.tar.xz" -C pack zigame-zig
# Before a first archive is listed there is nothing to install, and nothing to say about it either.
WITHOUT="zigame-zig" expect "no list yet: Windows from Linux" 0 "$stock: build -Dtarget=x86_64-windows-gnu" tools/zig build -Dtarget=x86_64-windows-gnu
WITHOUT="awk" expect "no list yet: installing" 1 "there is no zigame-zig for x86_64-linux" tools/zig_bump.sh own

sum="$( (sha256sum zigame.tar.xz 2>/dev/null || shasum -a 256 zigame.tar.xz) | cut -d' ' -f1)"
printf '# the pin\nversion %s\n%s  zigame-zig-x86_64-linux-%s.tar.xz\n' "$own" "$sum" "$own" > tools/zigame_zig.txt

# Not installed: stock Zig builds everything, and says so where that costs something.
WITHOUT="zigame-zig" expect "a plain build says nothing" 0 "$stock: build test" tools/zig build test
expect "Windows from Linux" 0 "LLVM compiles this Windows build" tools/zig build -Dtarget=x86_64-windows-gnu
expect "Windows from Linux is still built" 0 "$stock: build -Dtarget=x86_64-windows-gnu" tools/zig build -Dtarget=x86_64-windows-gnu
expect "an incremental build" 0 "start this watch again" tools/zig build test:core -fincremental --watch

# Installing it.
echo spoiled > spoiled.tar.xz
expect "an archive that is not the pinned one" 1 "fetch it again" tools/zig_bump.sh own spoiled.tar.xz
expect "nothing of it stays" 1 "" test -e "home/.zig/zigame-zig-$own"
expect "the pinned archive" 0 "installed: " tools/zig_bump.sh own zigame.tar.xz
expect "a second time" 0 "already installed" tools/zig_bump.sh own zigame.tar.xz
printf 'not a program' > "home/.zig/zigame-zig-$own/zig"
expect "a broken one says how to mend it" 0 "tools/zig_bump.sh own" tools/zig build -Dtarget=x86_64-windows-gnu
expect "and that mends it" 0 "a new one takes its place" tools/zig_bump.sh own zigame.tar.xz
expect "now it runs" 0 "already installed" tools/zig_bump.sh own zigame.tar.xz
printf '#!/bin/sh\nn="$(cat "%s/held" 2>/dev/null || echo 0)"\n[ "$n" = 0 ] || { echo $((n - 1)) > "%s/held"; echo "mv: Permission denied" >&2; exit 1; }\nexec "%s" "$@"\n' "$repo" "$repo" "$(command -v mv)" > system/mv
chmod +x system/mv
rm -r "home/.zig/zigame-zig-$own"
echo 2 > held
expect "a new folder a virus scanner still holds" 0 "trying again" tools/zig_bump.sh own zigame.tar.xz
expect "and it is there after that" 0 "already installed" tools/zig_bump.sh own zigame.tar.xz
expect "a system without one" 1 "no zigame-zig for" env SYSTEM=Darwin tools/zig_bump.sh own
expect "the pin does not move" 0 "$stock" cat .zigversion
if [ ! -e /d ]; then # a computer without that drive, where nobody can make one: here some could
    printf '#!/bin/sh\nfor a; do case "$a" in /d | /d/*) echo "no such drive: $a" >&2; exit 1 ;; esac; done\nexec "%s" "$@"\n' "$(command -v mkdir)" > system/mkdir
    chmod +x system/mkdir
    printf '%s  zigame-zig-x86_64-windows-%s.tar.xz\n' "$sum" "$own" >> tools/zigame_zig.txt
    expect "Windows without a D: drive" 0 "installed: $repo/other-home/.zig/" env -u ZIG_INSTALL_ROOT HOME="$repo/other-home" SYSTEM=MINGW64_NT-10.0 tools/zig_bump.sh own zigame.tar.xz
fi

# Installed: the two builds that need it get it, and nothing else does.
expect "Windows from Linux with it" 0 "$own: build -Dtarget=x86_64-windows-gnu" tools/zig build -Dtarget=x86_64-windows-gnu
expect "an incremental build with it" 0 "$own: build test:core -fincremental" tools/zig build test:core -fincremental --watch
expect "on Windows" 0 "$own: build test:all" env SYSTEM=MINGW64_NT-10.0 tools/zig build test:all
expect "said to be Debug" 0 "$own: build -Doptimize=Debug" env SYSTEM=MINGW64_NT-10.0 tools/zig build -Doptimize=Debug
for system in Linux MINGW64_NT-10.0; do
    for words in "build -Doptimize=ReleaseFast -Dtarget=x86_64-windows-gnu" "build -Doptimize=fast -Dtarget=x86_64-windows-gnu" \
        "build -Drelease=true -Dtarget=x86_64-windows-gnu" "build --release=fast -Dtarget=x86_64-windows-gnu" \
        "build -fincremental -Doptimize=ReleaseFast" "build -Dtarget=x86_64-linux-gnu" "build -Dtarget=aarch64-macos" \
        "build -Dzig-backend=llvm" "fmt --check src/" "build-exe a.zig -target x86_64-windows-gnu"; do
        # shellcheck disable=SC2086 # the words of a command
        WITHOUT="$own" expect "stock Zig's on $system: $words" 0 "$stock: $words" env SYSTEM="$system" tools/zig $words
    done
done
WITHOUT="$own" expect "a Linux build" 0 "$stock: build test:all" tools/zig build test:all
WITHOUT="$own" expect "turned off" 0 "$stock: build -Dtarget" env ZIGAME_OWN_ZIG=0 tools/zig build -Dtarget=x86_64-windows-gnu
for step in web web-check web-test; do WITHOUT="$own" expect "the browser's build is stock Zig's: $step" 0 "$stock: build $step" env SYSTEM=MINGW64_NT-10.0 tools/zig build $step; done
WITHOUT="$own" expect "which Zig" 0 "zig-x86_64-linux-$stock/zig" tools/zig --where
WITHOUT="$own" expect "which Zig, on Windows" 0 "zig-x86_64-linux-$stock/zig" env SYSTEM=MINGW64_NT-10.0 tools/zig --where
expect "which Zig for a watch" 0 "zigame-zig-$own/zig" tools/zig --where -fincremental
expect "named by hand" 0 "$own: build test" env ZIG_PINNED="$repo/home/.zig/zigame-zig-$own/zig" tools/zig build test
compiler other/zig "0.98.0"
WITHOUT="0.98.0" expect "another version named by hand" 0 "$stock: build test" env ZIG_PINNED="$repo/other/zig" tools/zig build test

# The pin moved and the list did not: the compiler made for the old one is left alone.
echo "0.99.0-dev.8+def" > .zigversion
compiler "home/.zig/zig-0.99.0-dev.8+def/zig-x86_64-linux-0.99.0-dev.8+def/zig" "0.99.0-dev.8+def"
WITHOUT="zigame-zig" expect "a list for another pin" 0 "0.99.0-dev.8+def: build -Dtarget" tools/zig build -Dtarget=x86_64-windows-gnu
expect "a list for another pin: installing" 1 "there is no zigame-zig for" tools/zig_bump.sh own

echo "zig_own: $passed passed, $failed failed"
[ "$failed" = 0 ]
