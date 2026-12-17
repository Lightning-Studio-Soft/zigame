#!/usr/bin/env bash
# Tests for tools/ci/test_times.sh, which reads the files `-Dtest-times` writes. CI runs it before
# it trusts the script; run it locally after you change the script:
#
#   bash tools/ci/test_times_test.sh
set -uo pipefail
cd "$(dirname "$0")/../.." || exit 2

passed=0
failed=0
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT

# expect <name> <line that must be in the output>, of a run over $scratch/times
expect() {
    if grep -qxF -- "$2" "$scratch/out"; then
        passed=$((passed + 1))
    else
        echo "FAIL $1: no line \"$2\" in"
        sed 's/^/  | /' "$scratch/out"
        failed=$((failed + 1))
    fi
}
refuse() {
    if grep -qF -- "$2" "$scratch/out"; then
        echo "FAIL $1: a line has \"$2\""
        sed 's/^/  | /' "$scratch/out"
        failed=$((failed + 1))
    else
        passed=$((passed + 1))
    fi
}

mkdir -p "$scratch/times"
tab=$'\t'
# Shard 1 ran three tests and ended. Shard 2 crashed in its second test, the build runner
# restarted it at the next one, and a time-out stopped it in its fourth.
cat > "$scratch/times/all-1-of-2.tsv" <<EOF
# started a.quick
1500000${tab}a.quick
# started a.slow picture
95000000000${tab}a.slow picture
# started a.skips
2000${tab}a.skips
EOF
cat > "$scratch/times/all-2-of-2.tsv" <<EOF
# started b.first
3000000000${tab}b.first
# started b.crashes
# started b.after the crash
61000000000${tab}b.after the crash
# started b.never ends
EOF

bash tools/ci/test_times.sh "$scratch/times" > "$scratch/out" 2>&1
code=$?
if [ "$code" = 0 ]; then passed=$((passed + 1)); else echo "FAIL a summary exits 0, not $code"; failed=$((failed + 1)); fi
expect "a shard cut short names the test it was in" "all-2-of-2: stopped in b.never ends (2 tests before it)"
expect "a test that a restart followed is named as one that ended its process" "all-2-of-2: ended its process: b.crashes"
expect "a shard that finished says how many tests it ran" "all-1-of-2: finished, 3 tests"
expect "the slowest come first, in seconds" "  95.0 s  a.slow picture"
expect "the second slowest after it" "  61.0 s  b.after the crash"
refuse "a test that ended is never named as cut short" "stopped in a."

# No folder (the step never got to the tests): it says so and fails nothing.
bash tools/ci/test_times.sh "$scratch/none" > "$scratch/out" 2>&1
code=$?
if [ "$code" = 0 ]; then passed=$((passed + 1)); else echo "FAIL a missing folder exits 0, not $code"; failed=$((failed + 1)); fi
expect "a missing folder is named" "no test times in $scratch/none: no test ran"

echo "tools/ci/test_times_test.sh: $passed passed, $failed failed"
[ "$failed" = 0 ]
