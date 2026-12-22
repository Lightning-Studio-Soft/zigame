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
# say is a run of nothing special: no light change, nothing needed, not tested, every cache there.
run() {
    out="$(env EVENT= FORK=false REF=refs/heads/main LIGHT=false TESTED=false GPU_ONLY=false \
        FULL=false CORE=false SRC=false DOCS=false TOOLS=false WEB=false \
        FILL_LINUX=false FILL_WINDOWS=false FILL_MACOS=false "$@" bash tools/ci/modes.sh 2> "$errors")"
    code=$?
}

# want <name> <line ...>: every line is in the output, and it exited 0.
want() {
    local name="$1" line missing=""
    shift
    for line in "$@"; do
        printf '%s\n' "$out" | grep -qxF -- "$line" || missing="$missing $line"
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

src=(SRC=true DOCS=true WEB=true)
full=(FULL=true CORE=true SRC=true DOCS=true TOOLS=true WEB=true)

# A pull request of a branch of this repository: what answers in a few minutes. The merge queue
# runs the tests, once.
run EVENT=pull_request "${src[@]}"
want "a pull request compiles zigame and runs no test tier" linux=none windows=none macos=none \
    checks=true docs=true web=true tools=false binary=true play=false bench=false mac_check=false \
    windows_binary=false macos_binary=false gpu=false affected=none fuzz=none save_linux=false
run EVENT=pull_request DOCS=true TOOLS=true
want "a pull request of a doc builds no zigame" checks=true docs=true tools=true binary=false linux=none
run EVENT=pull_request
want "a pull request nothing reads runs nothing" checks=false linux=none gpu=false

# One from a fork has no merge queue of its own to show its author a failing test: it runs what
# it can affect.
run EVENT=pull_request FORK=true "${src[@]}"
want "a fork's pull request runs the tests its change can affect" linux=changed windows=changed macos=changed \
    checks=true binary=true play=true fuzz=changed fuzz_iterations=1000 bench=false gpu=false affected=none save_linux=false
run EVENT=pull_request FORK=true "${full[@]}"
want "a fork's change to the build runs the whole core tier" linux=all windows=all macos=all fuzz=all
run EVENT=pull_request FORK=true DOCS=true TOOLS=true CORE=true
want "a fork's doc the core tests read runs them on Linux" linux=all windows=none macos=none binary=false fuzz=none

# The merge queue: the whole core tier once on Linux and Windows, and the GPU tests nearest the
# change. What takes long, or needs a Mac, runs on main after the merge.
run EVENT=merge_group "${src[@]}"
want "the queue runs the core tier and the GPU tests nearest the change" linux=all windows=all macos=none \
    checks=true docs=true tools=true web=true binary=true play=true mac_check=true windows_binary=true \
    macos_binary=false gpu=false affected=changed fuzz=changed fuzz_iterations=1000 bench=false \
    build_only=false save_linux=false save_windows=false save_macos=false
run EVENT=merge_group "${full[@]}"
want "a queued change to the build takes the GPU tests that fit" affected=all fuzz=all linux=all
run EVENT=merge_group DOCS=true TOOLS=true CORE=true
want "a queued doc runs no GPU test and no fuzzer" linux=all windows=all affected=none fuzz=none gpu=false
run EVENT=merge_group LIGHT=true TOOLS=true
want "a queued change no test of the engine reads runs what its pull request ran" linux=none windows=none \
    checks=true tools=true binary=false windows_binary=false affected=none gpu=false

# main, after a merge the queue tested: what the queue left out, and no test twice.
run EVENT=push TESTED=true "${src[@]}"
want "main runs the whole GPU tier, the Mac, the benches and the long fuzz" gpu=true macos=all macos_binary=true \
    checks=true binary=true bench=true fuzz=all fuzz_iterations=5000 affected=none
want "main runs nothing the queue ran, when the caches are there" linux=none windows=none windows_binary=false \
    play=false docs=false web=false mac_check=false save_linux=false save_windows=false save_macos=false
run EVENT=push TESTED=true FILL_LINUX=true "${src[@]}"
want "a runner whose caches are missing builds what fills them, and runs no test again" linux=all build_only=true \
    windows=none windows_binary=false docs=true tools=true web=true mac_check=true play=false \
    save_linux=true save_windows=false save_macos=false
run EVENT=push TESTED=true FILL_WINDOWS=true FILL_MACOS=true "${src[@]}"
want "each runner by itself" linux=none windows=all windows_binary=true build_only=true save_windows=true save_macos=true
run EVENT=push TESTED=true LIGHT=true TOOLS=true
want "a merged change no test of the engine reads runs nothing again" gpu=false macos=none checks=false \
    linux=none macos_binary=false fuzz=none
run EVENT=push FILL_LINUX=true "${src[@]}"
want "a push no queue tested runs everything" linux=all windows=all macos=all build_only=false play=true bench=true \
    windows_binary=true macos_binary=true gpu=true fuzz=all fuzz_iterations=5000 save_linux=true save_windows=false
run EVENT=push LIGHT=true TOOLS=true
want "a light push no queue tested runs its own checks" checks=true tools=true gpu=false linux=none

run EVENT=schedule
want "the nightly run runs everything and saves its caches" linux=all windows=all macos=all build_only=false play=true \
    bench=true windows_binary=true macos_binary=true mac_check=true gpu=true fuzz=all fuzz_iterations=5000 \
    docs=true tools=true web=true save_linux=true save_windows=true save_macos=true

# A run by hand is how a branch gets the whole suite before its merge. A branch's caches are read
# by that branch alone and would push main's out.
run EVENT=workflow_dispatch REF=refs/heads/feature
want "a run by hand on a branch runs everything and saves no cache" linux=all windows=all macos=all gpu=true play=true \
    save_linux=false save_windows=false save_macos=false
run EVENT=workflow_dispatch
want "a run by hand on main fills the caches that are missing" gpu=true save_linux=false
run EVENT=workflow_dispatch FILL_LINUX=true
want "and only those" save_linux=true save_windows=false
run EVENT=workflow_dispatch GPU_ONLY=true
want "gpu_only runs the GPU tier alone" gpu=true linux=none windows=none macos=none checks=false fuzz=none \
    windows_binary=false macos_binary=false affected=none save_linux=false

run EVENT=issue_comment
if [ "$code" != 0 ] && [ -z "$out" ]; then passed=$((passed + 1)); else echo "FAIL an unknown event is refused"; failed=$((failed + 1)); fi

echo "tools/ci/modes_test.sh: $passed passed, $failed failed"
[ "$failed" = 0 ]
