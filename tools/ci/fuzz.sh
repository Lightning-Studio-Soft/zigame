#!/usr/bin/env bash
# CI's fuzzing (docs/TESTING.md -> "Fuzzing"), as ci.yml's environment asks:
#
#   TARGETS     `all`, or target names (`.name` in src/fuzz/targets/*.zig), space-separated
#   ITERATIONS  variants of each target's corpus to run
#   GUIDED      `true`: then Zig's coverage-guided fuzzer, --fuzz=50K (Linux only), failing when it
#               has not finished in GUIDED_MINUTES (50)
#
# The seed is the run number, printed with the command that reproduces a finding. Nothing is
# discarded: a failing run's output is printed, with the last input it ran (a crash cannot
# report its own input; ZIGAME_FUZZ_CURRENT keeps it on disk).
set -uo pipefail
cd "$(dirname "$0")/../.." || exit 2
targets="${TARGETS:?TARGETS: all, or target names}"
iterations="${ITERATIONS:?ITERATIONS: variants per target}"
seed="${GITHUB_RUN_NUMBER:-1}"

corpus() { # [target]
    local only=(${1:+"ZIGAME_FUZZ_ONLY=$1"})
    echo "fuzz ${1:-every target}, seed $seed -- reproduce with: ${only[*]:+${only[*]} }ZIGAME_FUZZ_SEED=$seed ZIGAME_FUZZ_ITERATIONS=$iterations zig build fuzz"
    if ! env "${only[@]}" ZIGAME_FUZZ_SEED="$seed" ZIGAME_FUZZ_ITERATIONS="$iterations" \
        ZIGAME_FUZZ_CURRENT=fuzz-current.bin zig build fuzz --summary line > fuzz-corpus.out 2>&1; then
        echo "::error::corpus-mode fuzzing found something (${1:-every target}, seed $seed)"
        cat fuzz-corpus.out
        echo "--- the last input run (a crash leaves it here) ---"
        od -A d -c fuzz-current.bin | head -60
        return 1
    fi
    grep "cases (" fuzz-corpus.out || true
}

failed=0
if [ "$targets" = all ]; then
    corpus || failed=1
else
    for target in $targets; do
        corpus "$target" || failed=1
    done
fi
[ "$failed" = 0 ] || exit 1

if [ "${GUIDED:-false}" = true ]; then
    minutes="${GUIDED_MINUTES:-50}"
    timeout "$((minutes * 60))" zig build fuzz --fuzz=50K --summary line > fuzz-guided.out 2>&1
    code=$?
    if [ "$code" = 124 ]; then
        echo "::error::the coverage-guided fuzzer did not finish --fuzz=50K in $minutes minutes (it prints nothing until it ends)"
        cat fuzz-guided.out
        exit 1
    elif [ "$code" != 0 ]; then
        echo "::error::the coverage-guided fuzzer found something (exit $code)"
        cat fuzz-guided.out
        exit 1
    fi
    tail -25 fuzz-guided.out
fi
