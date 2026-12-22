#!/usr/bin/env bash
# Tests for tools/ci/caches.sh, which says whether main lacks the cache pull requests use. A fake
# `gh` answers here. CI runs it before it trusts the script; run it locally after you change it:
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
keys() { # <pins hash>: every key a night with these pins saves
    local os
    for os in Linux Windows macOS; do printf '%s\n' "zig-pkg-$os-$1" "zig-cache-$os-checks-$zig-$1-0123abc"; done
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
check "it is there: not saved" "fill_linux=false"
if grep -qF 'ref=refs/heads/main&key=zig-' "$scratch/args"; then passed=$((passed + 1)); else echo "FAIL it asks for main's caches"; failed=$((failed + 1)); fi

run 0 "$zig" "$pins" <<< "$(keys "$old")"
check "new packages: saved" "fill_linux=true" "no cache on main for these packages: packages, checks"
run 0 "$zig" "$pins" <<< "$(keys "$pins" | grep -v "Linux-checks")"
check "pushed out by others: saved" "fill_linux=true" "no cache on main for these packages: checks"
run 0 "$zig" "$pins" <<< "$(keys "$pins" | grep -v "pkg-Linux"; echo "zig-pkg-Linux-$pins-more")"
check "the packages' key is matched whole" "fill_linux=true" "no cache on main for these packages: packages"
run 0 "$zig" "$pins" <<< "$(keys "$pins" | grep -v "Windows\|macOS")"
check "the ones only the nightly run uses are its own to save" "fill_linux=false"
run 0 "$zig" "$pins" <<< ""
check "no cache at all" "fill_linux=true"
run 1 "$zig" "$pins" <<< "$(keys "$pins")"
check "a failed call saves it" "fill_linux=true" "the call failed"
run 0 "$zig" "" <<< "$(keys "$pins")"
check "an empty hash saves it" "fill_linux=true" "are not two hashes"

echo "tools/ci/caches_test.sh: $passed passed, $failed failed"
[ "$failed" = 0 ]
