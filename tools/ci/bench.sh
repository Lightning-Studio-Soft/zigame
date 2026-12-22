#!/usr/bin/env bash
# CI's benches (docs/TESTING.md -> "CI"): gate the COUNTS, print the CLOCK. They make the projects
# they measure, in ci-projects/bench/, so they need no step before them but the zigame build.
#
#   bash tools/ci/bench.sh zig-out/bin/zigame [target flags for `zig build fixtures`]
#
# Two things these are honest about, both learned the hard way:
#
#   1. A baseline recorded in this job, from this commit, cannot detect a regression against any
#      other commit: it only ever compares a run with itself. Its value is that the whole bench
#      door works end to end and that the deterministic numbers hold still.
#   2. Wall-clock time here is not evidence. One run recorded 6.459 ms/frame and measured 8.068
#      ms/frame moments later on IDENTICAL code, 25 %, and failed the build on a 13 microsecond
#      move in physics. So `--compare` only fails on counts when `CI` is set (docs/TESTING.md ->
#      "Performance"), and the three runs below print this runner's own spread into the log.
#
# A real cross-commit perf gate needs a baseline that outlives the job on a machine that is not
# shared. That is not this script, and pretending otherwise is what made it flake.
set -uo pipefail
cd "$(dirname "$0")/../.." || exit 2
ZIGAME="${1:?usage: tools/ci/bench.sh <zigame binary> [target flags]}"
shift

echo "::group::the platformer"
rm -rf ci-projects/bench && mkdir -p ci-projects/bench
"$ZIGAME" new ci-projects/bench/platformer --template platformer > bench-new.out 2>&1 || { cat bench-new.out; exit 1; }
bench_run() { # <label> [extra flags...]
    local label="$1"; shift
    if ! "$ZIGAME" bench ci-projects/bench/platformer --frames 300 --json "$@" \
        > "bench-$label.json" 2> "bench-$label.err"; then
        echo "::error::zigame bench ($label) failed"
        echo "--- stderr ---"; cat "bench-$label.err"
        echo "--- stdout ---"; cat "bench-$label.json"
        return 1
    fi
}
# Three samples of the same work, so the spread is on the record.
bench_run sample1 || exit 1
bench_run sample2 || exit 1
bench_run sample3 || exit 1
frame_ms() { grep -oE '"ms_per_frame": [0-9.]+' "bench-$1.json" | head -1 | awk '{print $2}'; }
a=$(frame_ms sample1); b=$(frame_ms sample2); c=$(frame_ms sample3)
echo "this runner, three runs of identical code: $a / $b / $c ms per frame"
awk -v a="$a" -v b="$b" -v c="$c" 'BEGIN {
    lo = a; hi = a
    if (b < lo) lo = b; if (b > hi) hi = b
    if (c < lo) lo = c; if (c > hi) hi = c
    if (lo > 0) printf "spread: %.1f%% between the fastest and slowest run\n", (hi/lo - 1) * 100
}'
# The gate itself: record, then compare. With CI set this fails only when a COUNT moved
# (allocations per frame, draw calls): numbers the simulation produces, identical on every
# machine and every run.
bench_run baseline --write-baseline || exit 1
bench_run compare --compare || exit 1
# And the shape of the report, which is deterministic too: the run we asked for, a scene that
# is really there, every system present.
grep -q '"frames": 300' bench-compare.json || { echo "::error::bench did not run 300 frames"; cat bench-compare.json; exit 1; }
grep -q '"entities": 25' bench-compare.json || { echo "::error::the platformer scene is not the 25 entities the baseline knows"; cat bench-compare.json; exit 1; }
grep -q '"allocations_per_frame"' bench-compare.json || { echo "::error::bench reported no allocation count"; cat bench-compare.json; exit 1; }
for system in physics scripts animation particles audio render ui; do
    grep -q "\"$system\":" bench-compare.json || { echo "::error::bench is missing the $system row"; cat bench-compare.json; exit 1; }
done
echo "counts stable, report shape intact"
echo "::endgroup::"

# Phase 18's scale scene (docs/TESTING.md -> "Targets"): 10,000 static entities and 500
# scripted ones, written by the fixtures tool. The same rule: the COUNTS gate (the entity count,
# and `--compare`'s allocations per frame against a baseline recorded by a separate process,
# within its half an allocation a frame: a Debug build's two runs of this scene differ by about
# 0.2), the clock is printed. No --render: a runner has no GPU to measure.
echo "::group::the scale scene"
"$ZIGAME" new ci-projects/bench/scale --template empty > scale-new.out 2>&1 || { cat scale-new.out; exit 1; }
zig build fixtures "$@" -- --scale ci-projects/bench/scale || exit 1
scale_run() { # <label> [extra flags...]
    local label="$1"; shift
    if ! "$ZIGAME" bench ci-projects/bench/scale --scene scenes/scale.json --frames 120 --json "$@" \
        > "scale-$label.json" 2> "scale-$label.err"; then
        echo "::error::zigame bench of the scale scene ($label) failed"
        echo "--- stderr ---"; cat "scale-$label.err"
        echo "--- stdout ---"; cat "scale-$label.json"
        return 1
    fi
}
scale_run baseline --write-baseline || exit 1
scale_run compare --compare || exit 1
grep -q '"entities": 10502' scale-compare.json || { echo "::error::the scale scene is not 10,502 entities"; cat scale-compare.json; exit 1; }
grep -q '"frames": 120' scale-compare.json || { echo "::error::bench did not run 120 frames"; cat scale-compare.json; exit 1; }
grep -q '"regressed": false' scale-compare.json || { echo "::error::a count of the scale scene regressed against its baseline"; cat scale-compare.json; exit 1; }
a=$(grep -oE '"allocations_per_frame": [0-9.]+' scale-baseline.json | awk '{print $2}')
b=$(grep -oE '"allocations_per_frame": [0-9.]+' scale-compare.json | awk '{print $2}')
grep -oE '"(ms_per_frame|open_ms|load_ms)": [0-9.]+' scale-compare.json | sed 's/^/this runner: /'
echo "scale scene: 10,502 entities, $a then $b allocations per frame"
echo "::endgroup::"
