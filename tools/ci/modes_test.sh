#!/usr/bin/env bash
# Tests for tools/ci/modes.sh, which says what each kind of CI run does with a change. CI runs it
# before it trusts the script; run it locally after you change the script:
#
#   bash tools/ci/modes_test.sh
set -uo pipefail
cd "$(dirname "$0")/../.." || exit 2

passed=0
failed=0
errors="$(mktemp)"
trap 'rm -f "$errors"' EXIT

# run <NAME=value ...>: modes.sh's output in $out, its exit code in $code. What a test does not
# say is a run of nothing special: nothing needed, every cache there.
run() {
    out="$(env EVENT= REF=refs/heads/main GPU_ONLY=false FULL=false NEAR=false BINARY=false DOCS=false \
        TOOLS=false REST=false WEB=false FILL_LINUX=false "$@" bash tools/ci/modes.sh 2> "$errors")"
    code=$?
}

# want <name> <line ...>: every line is in the output, and it exited 0.
want() {
    local name="$1" line missing=""
    shift
    for line in "$@"; do
        grep -qxF -- "$line" <<< "$out" || missing="$missing $line"
    done
    if [ -z "$missing" ] && [ "$code" = 0 ]; then
        passed=$((passed + 1))
    else
        echo "FAIL $name (exit $code), missing:$missing"
        printf '%s\n' "$out" | paste -sd' ' | cut -c1-600
        head -3 "$errors"
        failed=$((failed + 1))
    fi
}

src=(NEAR=true BINARY=true DOCS=true WEB=true)
full=(FULL=true NEAR=true BINARY=true DOCS=true TOOLS=true REST=true WEB=true)
nothing_big=(everything=false gpu=false save_linux=false save_windows=false save_macos=false)

# A pull request, whoever sends it: what its own files ask for, and the tests nearest them, on Linux.
run EVENT=pull_request REF=refs/pull/7/merge "${src[@]}"
want "a pull request runs the tests near its change and the checks its files need" near=changed checks=true \
    binary=true docs=true web=true tools=false rest=false "${nothing_big[@]}"
run EVENT=pull_request DOCS=true TOOLS=true NEAR=true
want "a doc builds no zigame" near=changed checks=true docs=true tools=true binary=false web=false "${nothing_big[@]}"
run EVENT=pull_request TOOLS=true
want "a tool runs no test of the engine" near=none checks=true tools=true binary=false "${nothing_big[@]}"
run EVENT=pull_request NEAR=true
want "a licence runs the tests that read it and no check" near=changed checks=false "${nothing_big[@]}"
run EVENT=pull_request
want "a pull request nothing reads runs nothing" near=none checks=false "${nothing_big[@]}"
run EVENT=pull_request "${full[@]}"
want "one that can reach any test runs as many as fit, and no more" near=all checks=true binary=true docs=true \
    tools=true rest=true web=true "${nothing_big[@]}"

# After its merge: the same, on what main has become.
run EVENT=push "${src[@]}"
want "a push to main runs what a pull request runs" near=changed checks=true binary=true docs=true web=true \
    tools=false "${nothing_big[@]}"
run EVENT=push DOCS=true TOOLS=true FILL_LINUX=true
want "one that finds the Linux cache missing builds all that belongs in it, and saves it" near=none checks=true \
    binary=true docs=true tools=true rest=true web=true save_linux=true save_windows=false save_macos=false everything=false
run EVENT=pull_request FILL_LINUX=true REF=refs/pull/7/merge "${src[@]}"
want "a pull request saves no cache" save_linux=false tools=false

# Every night, and by hand: everything.
run EVENT=schedule
want "the nightly run runs everything and saves every cache" everything=true gpu=true near=none checks=true \
    binary=true docs=true rest=true web=true save_linux=true save_windows=true save_macos=true
want "the tools' tests are a part of \`rest\`, and run once" tools=false rest=true
run EVENT=workflow_dispatch REF=refs/heads/feature FILL_LINUX=true
want "a run by hand on a branch runs everything and saves no cache" everything=true gpu=true checks=true \
    save_linux=false save_windows=false save_macos=false
run EVENT=workflow_dispatch FILL_LINUX=true
want "one on main saves the cache that is missing" everything=true save_linux=true save_windows=false
run EVENT=workflow_dispatch GPU_ONLY=true FILL_LINUX=true
want "gpu_only runs the GPU tier alone" gpu=true everything=false near=none checks=false save_linux=false

run EVENT=issue_comment
if [ "$code" != 0 ] && [ -z "$out" ]; then passed=$((passed + 1)); else echo "FAIL an unknown event is refused"; failed=$((failed + 1)); fi

echo "tools/ci/modes_test.sh: $passed passed, $failed failed"
[ "$failed" = 0 ]
