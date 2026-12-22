#!/usr/bin/env bash
# Tests for tools/ci/release_mac.sh, which attaches the Mac's files and writes what runtimes.json and
# the update list go by. GitHub is a fake gh over a folder of releases (tools/ci/release_fake_gh.sh).
#
#   bash tools/ci/release_mac_test.sh
set -uo pipefail
cd "$(dirname "$0")/../.." || exit 2

command -v jq > /dev/null || { echo "tools/ci/release_mac_test.sh: skipped, no jq on PATH"; exit 0; }

scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
export GH="$PWD/tools/ci/release_fake_gh.sh"
if command -v sha256sum > /dev/null; then
    digest() { sha256sum < "$1" | cut -d' ' -f1; }
else
    digest() { shasum -a 256 < "$1" | cut -d' ' -f1; }
fi

passed=0
failed=0
check() { # <name> <condition...>
    local name="$1"
    shift
    if "$@"; then passed=$((passed + 1)); else
        echo "FAIL $scene: $name"
        sed 's/^/  | /' "$log" | tail -6
        failed=$((failed + 1))
    fi
}

number=0
a_job() { # <name>: a release on GitHub, the unsigned runtime, and what sign_release.sh left
    scene="$1"
    number=$((number + 1))
    at="$scratch/job$number"
    log="$at/log"
    export RELEASES="$at/releases"
    release="$RELEASES/v1.1.0"
    mkdir -p "$at/temp" "$at/mac" "$release"
    : > "$at/output"
    echo "an unsigned runtime" > "$at/zigame"
    echo "a signed runtime" > "$at/mac/zigame-macos-aarch64"
    echo "a signed dmg" > "$at/mac/zigame-macos-aarch64.dmg"
    echo "a signed app" > "$at/mac/zigame-macos-aarch64.app.tar.gz"
    echo "what sign_release.sh also leaves" > "$at/mac/SHA256SUMS"
}
attach() { # <signed|unsigned> <path> [<env assignments...>]
    local kind="$1" path="$2"
    shift 2
    status=0
    env GH_TOKEN=not-a-token RUNNER_TEMP="$at/temp" GITHUB_REPOSITORY=o/r GITHUB_OUTPUT="$at/output" "$@" \
        bash tools/ci/release_mac.sh v1.1.0 "$kind" "$path" > "$log" 2>&1 || status=$?
}
pinned() { cat "$at/temp/pin/macos-aarch64.json" 2> /dev/null; }
entry_of() { echo "{\"target\":\"macos-aarch64\",\"asset\":\"zigame-macos-aarch64\",\"size\":$(wc -c < "$1" | tr -d '[:space:]'),\"sha256\":\"$(digest "$1")\"}"; }
# Nothing for the pin, the list or a next job to go by.
nothing_named() {
    check "the step fails" [ "$status" = 1 ]
    check "no pin entry" [ ! -e "$at/temp/pin/macos-aarch64.json" ]
    check "no digests for the update list" [ ! -e "$at/temp/sums/sums-macos-aarch64.txt" ]
    check "it says neither signed nor unsigned" [ ! -s "$at/output" ]
}

a_job "signed files"
attach signed "$at/mac"
check "the step passes" [ "$status" = 0 ]
check "the release has the three files" [ "$(cd "$release" && echo *)" = "zigame-macos-aarch64 zigame-macos-aarch64.app.tar.gz zigame-macos-aarch64.dmg" ]
check "the pin names the signed runtime" [ "$(pinned)" = "$(entry_of "$at/mac/zigame-macos-aarch64")" ]
check "which is what the release has" [ "$(jq -r .sha256 <<< "$(pinned)")" = "$(digest "$release/zigame-macos-aarch64")" ]
check "each file's digest is written down" [ "$(cat "$at/temp/sums/sums-macos-aarch64.txt")" = \
    "$(for name in zigame-macos-aarch64 zigame-macos-aarch64.dmg zigame-macos-aarch64.app.tar.gz; do echo "$(digest "$at/mac/$name")  $name"; done)" ]
check "it says signed=true" [ "$(cat "$at/output")" = "signed=true" ]

a_job "no certificate"
attach unsigned "$at/zigame"
check "the step passes" [ "$status" = 0 ]
check "the release has the runtime alone" [ "$(cd "$release" && echo *)" = "zigame-macos-aarch64" ]
check "the unsigned one" cmp -s "$at/zigame" "$release/zigame-macos-aarch64"
check "the pin names it" [ "$(pinned)" = "$(entry_of "$at/zigame")" ]
check "it says signed=false" [ "$(cat "$at/output")" = "signed=false" ]

for name in zigame-macos-aarch64.dmg zigame-macos-aarch64.app.tar.gz; do
    a_job "no certificate, and $name is on the release"
    cp "$at/mac/zigame-macos-aarch64" "$at/mac/$name" "$release/"
    attach unsigned "$at/zigame"
    nothing_named
    check "the signed runtime stays" cmp -s "$at/mac/zigame-macos-aarch64" "$release/zigame-macos-aarch64"
    check "it says why" grep -qF "v1.1.0 has its signed $name, and this run has no certificate" "$log"
done

for name in zigame-macos-aarch64 zigame-macos-aarch64.dmg zigame-macos-aarch64.app.tar.gz; do
    a_job "signing left no $name"
    rm "$at/mac/$name"
    attach signed "$at/mac"
    nothing_named
    check "nothing is attached" [ -z "$(ls -A "$release")" ]
    check "it names the file" grep -qF "there is no $name in" "$log"
done

# A job is run again with the failed ones it comes after, though it passed the first time.
a_job "signed a second time"
echo '{"targets":{"macos-aarch64":{"sha256":"of the first time"}}}' > "$release/runtimes.json"
echo "signed the first time" > "$release/zigame-macos-aarch64"
attach signed "$at/mac"
check "the step passes" [ "$status" = 0 ]
check "the pin of the first time is gone, as its file is" [ ! -e "$release/runtimes.json" ]
check "and it went first" [ "$(grep -oE 'release (delete-asset|upload)' "$RELEASES/calls.log" | paste -sd,)" = "release delete-asset,release upload" ]
check "the release has the new runtime" cmp -s "$at/mac/zigame-macos-aarch64" "$release/zigame-macos-aarch64"

for kind in signed unsigned; do
    a_job "a finished release, $kind"
    echo "a signed list" > "$release/zigame-update.json"
    echo "the runtime the list's release has" > "$release/zigame-macos-aarch64"
    if [ "$kind" = signed ]; then attach signed "$at/mac"; else attach unsigned "$at/zigame"; fi
    nothing_named
    check "it is left as it is" grep -qxF "the runtime the list's release has" "$release/zigame-macos-aarch64"
    check "it says why" grep -qF "v1.1.0 already has its signed update list: this release is finished" "$log"
done

a_job "GitHub does not take them"
mkdir -p "$at/temp/pin" "$at/temp/sums"
echo "an entry of an earlier try" > "$at/temp/pin/macos-aarch64.json"
echo "a digest of an earlier try" > "$at/temp/sums/sums-macos-aarch64.txt"
attach signed "$at/mac" GH_FAILS=upload
nothing_named

a_job "a wrong call"
attach notarized "$at/mac"
check "is refused" [ "$status" = 2 ]

echo "tools/ci/release_mac_test.sh: $passed passed, $failed failed"
[ "$failed" = 0 ]
