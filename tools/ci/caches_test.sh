#!/usr/bin/env bash
# Tests for tools/ci/caches.sh, which says whose caches main is missing. A fake `gh` answers here.
# CI runs it before it trusts the script; run it locally after you change the script:
#
#   bash tools/ci/caches_test.sh
set -uo pipefail
cd "$(dirname "$0")/../.." || exit 2

passed=0
failed=0
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
cat > "$scratch/gh" << 'GH'
#!/usr/bin/env bash
here="$(dirname "$0")"
printf '%s\n' "$*" > "$here/args"
cat "$here/keys"
exit "$(cat "$here/code")"
GH
chmod +x "$scratch/gh"

zig="$(printf 'a%.0s' {1..64})"
pins="$(printf 'b%.0s' {1..64})"
old="$(printf 'c%.0s' {1..64})"
keys() { # <pins hash>: every key a push with these pins saves
    local os kind
    for os in Linux Windows macOS; do
        echo "zig-pkg-$os-$1"
        for kind in core rest checks; do echo "zig-cache-$os-$kind-$zig-$1-0123abc"; done
    done
    echo "zig-cache-Linux-fuzz-$zig-$1-0123abc"
}
run() { # <exit code> <args ...>, the keys on stdin
    cat > "$scratch/keys"
    echo "$1" > "$scratch/code"
    shift
    out="$(GITHUB_REPOSITORY="${REPO-example/zigame}" ZIGAME_CI_GH="$scratch/gh" bash tools/ci/caches.sh "$@" 2> "$scratch/stderr" | paste -sd' ')"
}
check() { # <name> <wanted output> [words stderr has]
    if [ "$out" = "$2" ] && { [ -z "${3:-}" ] || grep -qF -- "$3" "$scratch/stderr"; }; then
        passed=$((passed + 1))
    else
        echo "FAIL $1"
        echo "  out:    $out"
        echo "  wanted: $2"
        echo "  stderr: $(head -4 "$scratch/stderr")"
        failed=$((failed + 1))
    fi
}

run 0 "$zig" "$pins" <<< "$(keys "$pins")"
check "every cache there: none is saved" "fill_linux=false fill_windows=false fill_macos=false"
if grep -qF 'ref=refs/heads/main&key=zig-' "$scratch/args"; then passed=$((passed + 1)); else echo "FAIL it asks for main's caches"; failed=$((failed + 1)); fi

run 0 "$zig" "$pins" <<< "$(keys "$old")"
check "new packages: every runner's are saved" "fill_linux=true fill_windows=true fill_macos=true"
run 0 "$zig" "$pins" <<< "$(keys "$pins" | grep -v "Linux-fuzz")"
check "one kind pushed out: that runner's are saved" "fill_linux=true fill_windows=false fill_macos=false" "Linux: no cache on main for these packages: fuzz"
run 0 "$zig" "$pins" <<< "$(keys "$pins" | grep -v "pkg-macOS"; echo "zig-pkg-macOS-$pins-more")"
check "the packages' key is matched whole" "fill_linux=false fill_windows=false fill_macos=true" "macOS: no cache on main for these packages: packages"
run 0 "$zig" "$pins" <<< ""
check "no cache at all" "fill_linux=true fill_windows=true fill_macos=true"
run 1 "$zig" "$pins" <<< "$(keys "$pins")"
check "a failed call saves them all" "fill_linux=true fill_windows=true fill_macos=true" "the call failed"
run 0 "$zig" "" <<< "$(keys "$pins")"
check "an empty hash saves them all" "fill_linux=true fill_windows=true fill_macos=true" "are not two hashes"

echo "tools/ci/caches_test.sh: $passed passed, $failed failed"
[ "$failed" = 0 ]
