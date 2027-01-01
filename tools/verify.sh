#!/bin/sh
# tools/verify.sh [--core] [--logs DIR]
#
# The local verification a merge or a finished stream runs, since CI cannot (CLAUDE.md -> Rules).
# Every step's full log goes to DIR/<step>.log (default .zig-cache/verify/); the terminal gets ONE
# line per step, and on a failure the failing test names and the build summary — read the log for
# the rest. Exit 0 only when every step passed.
#
#   (default)  fmt, web-check, web-test, mac-check, test, test:all, on a Mac at-rest   (~40 min on a test machine)
#   --core     fmt, web-check, test                                    (core tier only, ~10 min)
#
# Run it in the background and wait for it; never poll it.
set -u
cd "$(dirname "$0")/.." || exit 2

core_only=0
log_dir=".zig-cache/verify"
while [ $# -gt 0 ]; do
    case "$1" in
        --core) core_only=1 ;;
        --logs) shift; log_dir="$1" ;;
        *) echo "usage: tools/verify.sh [--core] [--logs DIR]" >&2; exit 2 ;;
    esac
    shift
done
mkdir -p "$log_dir"

failed=0
step() {
    name="$1"; shift
    log="$log_dir/$name.log"
    start=$(date +%s)
    if "$@" > "$log" 2>&1; then
        echo "PASS $name ($(( $(date +%s) - start )) s)"
    else
        failed=1
        echo "FAIL $name ($(( $(date +%s) - start )) s) — $log"
        grep -a "error: '.*' failed\|^error: \|: error: \|Build Summary\|[0-9]* failed\." "$log" | grep -v "(warn)" | head -12 | sed 's/^/    /'
    fi
}

step fmt tools/zig fmt --check build.zig src/ game/ tools/
step web-check tools/zig build web-check
if [ "$core_only" -eq 0 ]; then
    step web-test tools/zig build web-test
    step mac-check tools/zig build mac-check
    # The Mac release-signing scripts, every Apple tool stubbed (needs jq; skipped where there is none).
    if command -v jq >/dev/null 2>&1; then
        step mac-sign bash tools/mac/sign_release_test.sh
        step mac-keychain bash tools/mac/ci_keychain_test.sh
    else
        echo "SKIP mac-sign (no jq on PATH)"
    fi
fi
step test tools/zig build test
if [ "$core_only" -eq 0 ]; then
    step test-all tools/zig build test:all
    # Beside other tests that draw, a Mac can miss the number its card loses (src/gpu/light_night_tests.zig): so that one runs alone too.
    if [ "$(uname -s)" = Darwin ]; then
        step at-rest tools/zig build test:engine -Dtest-filter=at_rest -Dtest-jobs=1
    fi
fi

if [ "$failed" -eq 0 ]; then echo "verify: all passed (logs in $log_dir)"; else echo "verify: FAILED (logs in $log_dir)"; fi
exit "$failed"
