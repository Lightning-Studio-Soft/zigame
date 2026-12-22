#!/usr/bin/env bash
# Tests for tools/ci/release_flags.sh: no release a tag makes is the latest by itself, and a pre-release
# tag (v1.1.0-rc.1) makes a GitHub pre-release, so every `releases/latest/download/<asset>` link (the
# install lines, the updater, the version check) keeps naming a full release with all its files
# (docs/PACKAGING.md -> "The engine's release").
#
#   bash tools/ci/release_flags_test.sh
set -uo pipefail
cd "$(dirname "$0")/../.." || exit 2

passed=0
failed=0

# expect <name> <exit code> <output> <args...>
expect() {
    local name="$1" want_code="$2" want_out="$3" out code
    shift 3
    out="$(bash tools/ci/release_flags.sh "$@" 2>/dev/null)"
    code=$?
    if [ "$code" = "$want_code" ] && [ "$out" = "$want_out" ]; then
        passed=$((passed + 1))
    else
        echo "FAIL $name: exit $code, printed \"$out\"; want exit $want_code, \"$want_out\""
        failed=$((failed + 1))
    fi
}

pre="--prerelease --latest=false"
whole="--latest=false"
expect "a release is not the latest until a person says it is whole" 0 "$whole" v1.0.0
expect "a release of many digits is the same" 0 "$whole" v12.30.400
expect "a release candidate is a pre-release, not the latest" 0 "$pre" v1.1.0-rc.1
expect "a beta is a pre-release" 0 "$pre" v2.0.0-beta
expect "a dotted pre-release is a pre-release" 0 "$pre" v2.0.0-alpha.1.x-y
expect "a tag without its v is refused" 2 "" 1.1.0
expect "a tag of two numbers is refused" 2 "" v1.1
expect "a tag with build metadata is refused" 2 "" v1.1.0+build.5
expect "an empty pre-release is refused" 2 "" v1.1.0-
expect "a tag that is not a version is refused" 2 "" vnext
expect "no tag is a usage error" 2 ""

# The workflow must use it where it makes the release: otherwise the script is right and the
# release is still the latest.
workflow=.github/workflows/release.yml
if grep -q 'tools/ci/release_flags.sh "$TAG"' "$workflow" \
    && grep -q '"${FLAGS\[@\]}"' <<< "$(grep -A3 'gh release create "$TAG"' "$workflow")"; then
    passed=$((passed + 1))
else
    echo "FAIL $workflow makes the release with the flags tools/ci/release_flags.sh gives"
    failed=$((failed + 1))
fi

echo "tools/ci/release_flags_test.sh: $passed passed, $failed failed"
[ "$failed" = 0 ]
